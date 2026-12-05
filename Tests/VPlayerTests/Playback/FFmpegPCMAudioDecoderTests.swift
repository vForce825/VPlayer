// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class FFmpegPCMAudioDecoderTests: XCTestCase, AudioRenderPipelineTestSupport, @unchecked Sendable {
    func testPCMAdapterDeepCopiesBorrowedMemoryAndPreservesExactTokenPTSAndLayout() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac,
            extradata: Data([0x12, 0x10]),
            api: native
        )
        let originalPTS = CMTime(value: 1001, timescale: 30000)
        native.outputScripts = [[
            .init(samples: [0.25, -0.5, 0.75, -1], frames: 2, rate: 48_000, channels: 2,
                  channelOrder: VPFF_CHANNEL_ORDER_NATIVE, mask: 3),
            .init(samples: [1, 0, 0, 1], frames: 2, rate: 48_000, channels: 2,
                  channelOrder: VPFF_CHANNEL_ORDER_NATIVE, mask: 3),
        ]]
        let outputs = try decoder.push(makeSample(id: 1, pts: originalPTS))
        native.mutateLastBorrowedMemory()

        XCTAssertEqual(native.pushedTokens.count, 1)
        XCTAssertGreaterThan(native.pushedTokens[0], 0)
        XCTAssertEqual(outputs.count, 2)
        XCTAssertEqual(outputs.map(CMSampleBufferGetPresentationTimeStamp), [
            originalPTS,
            CMTimeAdd(originalPTS, CMTime(value: 2, timescale: 48_000)),
        ])
        XCTAssertEqual(outputs.map(CMSampleBufferGetNumSamples), [2, 2])
        XCTAssertTrue(outputs.allSatisfy(CMSampleBufferDataIsReady))
        let firstBytes = try copiedData(outputs[0])
        XCTAssertEqual(firstBytes.count, 16)
        XCTAssertEqual(firstBytes.withUnsafeBytes { $0.load(as: Float.self) }, 0.25)
        let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(outputs[0]))
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        XCTAssertEqual(asbd.mFormatID, kAudioFormatLinearPCM)
        XCTAssertEqual(asbd.mSampleRate, 48_000)
        XCTAssertEqual(asbd.mChannelsPerFrame, 2)
        XCTAssertEqual(asbd.mBytesPerFrame, 8)
        XCTAssertEqual(asbd.mFramesPerPacket, 1)
        XCTAssertEqual(asbd.mBitsPerChannel, 32)
        let layout = try copiedLayout(description)
        XCTAssertEqual(layout.mChannelLayoutTag, kAudioChannelLayoutTag_Stereo)
        XCTAssertEqual(layout.mChannelBitmap.rawValue, 0)
    }
    func testLivePCMDecoderCreateWithEmptyExtradataUsesNullZeroABIAndDestroys() throws {
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .ac3,
            extradata: Data()
        )
        decoder.destroy()
        decoder.destroy()
    }
    func testPCMAdapterRejectsUnknownMalformedFutureAndOverflowingCallbacks() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac,
            extradata: Data([0x12, 0x10]),
            api: native
        )
        native.overrideToken = 999
        native.outputScripts = [[.stereo(frames: 1)]]
        assertCoreError(.audioFallbackDecode(FFmpegPCMAudioDecoder.invalidCallbackErrorCode)) {
            _ = try decoder.push(makeSample(id: 1))
        }
        decoder.flush()
        XCTAssertEqual(native.flushCount, 1)
        decoder.destroy()
        decoder.destroy()
        XCTAssertEqual(native.destroyCount, 1)
    }
    func testPCMAdapterRejectsShortOrWrongVersionABIAndAcceptsFutureTail() throws {
        do {
            let native = FakeFFmpegAudioDecoderAPI()
            native.overrideStructSize = 40
            native.outputScripts = [[.stereo(frames: 1)]]
            let decoder = try FFmpegPCMAudioDecoder(
                codec: .aac,
                extradata: Data([0x12, 0x10]),
                api: native
            )
            assertCoreError(.audioFallbackDecode(FFmpegPCMAudioDecoder.invalidCallbackErrorCode)) {
                _ = try decoder.push(makeSample(id: 1))
            }
        }
        do {
            let native = FakeFFmpegAudioDecoderAPI()
            native.overrideABIVersion = 2
            native.outputScripts = [[.stereo(frames: 1)]]
            let decoder = try FFmpegPCMAudioDecoder(
                codec: .aac,
                extradata: Data([0x12, 0x10]),
                api: native
            )
            assertCoreError(.audioFallbackDecode(FFmpegPCMAudioDecoder.invalidCallbackErrorCode)) {
                _ = try decoder.push(makeSample(id: 1))
            }
        }
        do {
            let native = FakeFFmpegAudioDecoderAPI()
            native.overrideStructSize = 72
            native.outputScripts = [[.stereo(frames: 1)]]
            let decoder = try FFmpegPCMAudioDecoder(
                codec: .aac,
                extradata: Data([0x12, 0x10]),
                api: native
            )
            XCTAssertEqual(try decoder.push(makeSample(id: 1)).count, 1)
        }
    }
    func testFFmpegPCMDecoderPrunesStaleZeroOutputTokensAcrossLongStream() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        // 150 packets: every 5th packet emits 1 PCM frame, the other 4 emit 0 frames.
        // Without pruning stale 0-output tokens < maxEmittedToken, pending would hit 96 and fail.
        for index in 0..<150 {
            native.outputScripts.append(index.isMultiple(of: 5) ? [.stereo(frames: 1_024)] : [])
        }
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac,
            extradata: Data([0x12, 0x10]),
            api: native
        )
        var emittedCount = 0
        for index in 0..<150 {
            let outputs = try decoder.push(makeSample(
                id: UInt64(index + 1),
                pts: CMTime(value: Int64(index * 1_024), timescale: 48_000)
            ))
            emittedCount += outputs.count
        }
        XCTAssertEqual(emittedCount, 30)
        decoder.destroy()
    }
    func testFFmpegPCMDecoderDrainForNaturalEOFAcceptsLastEmittedTokenTailCallback() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[.stereo(frames: 1_024)]]
        native.drainOutputScripts = [[.stereo(frames: 512)]]
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac,
            extradata: Data([0x12, 0x10]),
            api: native
        )
        let pushed = try decoder.push(makeSample(
            id: 1,
            pts: CMTime(value: 0, timescale: 48_000)
        ))
        XCTAssertEqual(pushed.count, 1)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(pushed[0]), CMTime(value: 0, timescale: 48_000))

        // Token 1 already emitted in push(); drainForNaturalEOF() replays tail samples
        // under owned->last_token and must advance PTS continuously by emittedDuration.
        let drained = try decoder.drainForNaturalEOF()
        XCTAssertEqual(drained.count, 1)
        XCTAssertEqual(
            CMTimeCompare(
                CMSampleBufferGetPresentationTimeStamp(drained[0]),
                CMTime(value: 1_024, timescale: 48_000)
            ),
            0
        )
        decoder.destroy()
    }
    func testFallbackPushFailureEmitsOneExactDecodeError() throws {
        let harness = try makeHarness()
        harness.decoderFactory.pushBody = { _ in
            throw PlaybackCoreError.audioFallbackDecode(-32_109)
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-fallback"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)
        transition.retryRenderer.emit(.failed("duplicate"))
        drain(harness.executor)

        XCTAssertEqual(harness.failures.snapshot.map(\.error), [.audioFallbackDecode(-32_109)])
    }
    func testPCMEnqueueDecodeFailureEmitsOnceWithoutThrowingOrRepeatingWork() throws {
        let harness = try makeHarness()
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-fallback"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.first)
        XCTAssertEqual(decoder.pushedIDSnapshot, [1])
        performWithoutThrow(on: harness.executor) {
            harness.pipeline.flush(to: MediaGeneration(rawValue: 2))
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 2)
            )
        }
        decoder.configurePushError(.audioFallbackDecode(-32_110))

        XCTAssertNoThrow(try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                generation: MediaGeneration(rawValue: 2)
            ))
        })
        XCTAssertNoThrow(try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 3,
                generation: MediaGeneration(rawValue: 2)
            ))
        })

        XCTAssertEqual(harness.failures.snapshot, [
            AudioFailureRecord(
                error: .audioFallbackDecode(-32_110),
                generation: MediaGeneration(rawValue: 2)
            ),
        ])
        XCTAssertEqual(decoder.pushedIDSnapshot, [1, 2])
    }
    func testPCMPendingCapacityDrainsThenContinuesDecodingWithoutAnotherReadyCallback() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.pcm-cap")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let decoderFactory = FakePCMAudioDecoderFactory { sample in
            [
                try self.makePCMBuffer(pts: sample.presentationTimeStamp),
                try self.makePCMBuffer(pts: CMTimeAdd(sample.presentationTimeStamp, CMTime(value: 2, timescale: 48_000))),
            ]
        }
        let routeMonitor = FakeAudioRouteMonitor()
        let support = FakeAudioFormatSupportChecker()
        let failures = LockedAudioFailures(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { error, generation in failures.append(error, generation: generation) },
            rendererFactory: renderers,
            decoderFactory: decoderFactory,
            routeMonitor: routeMonitor,
            decodeCapabilityChecker: support,
            pcmOutputValidator: support
        )
        try perform(on: executor) {
            try pipeline.configure(
                format: try self.makeFormat(codec: .aac), codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                fingerprint: self.fingerprint(1)
            )
            pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
            for id in 1...96 { try pipeline.enqueue(try self.makeSample(id: UInt64(id))) }
        }
        let compressed = try XCTUnwrap(renderers.snapshot.first)
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            renderers: renderers,
            synchronizer: synchronizer,
            executor: executor,
            reason: "force-fallback"
        )
        synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(executor)
        let pcm = try XCTUnwrap(renderers.snapshot.last)
        pcm.configureReadiness(ready: true)
        pcm.fireReady()
        drain(executor)

        XCTAssertEqual(pcm.snapshot.enqueuedPTS.count, 192)
        XCTAssertTrue(failures.snapshot.isEmpty)
    }
    func testNativeCABIValidationLifecycleCapsAndInvalidPacketError() throws {
        XCTAssertEqual(VPFF_AUDIO_DECODER_ABI_VERSION, 1)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.interleaved), 0)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.frame_count), 8)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.sample_rate), 16)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.channels), 20)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.pts), 24)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.abi_version), 32)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.struct_size), 36)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.channel_order), 40)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.has_channel_layout_mask), 44)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.offset(of: \.channel_layout_mask), 48)
        XCTAssertEqual(MemoryLayout<VPFFPCMFrame>.stride, 56)

        for codec in [
            VPFF_CODEC_AAC,
            VPFF_CODEC_AC3,
            VPFF_CODEC_EAC3,
            VPFF_CODEC_MP1,
            VPFF_CODEC_MP2,
            VPFF_CODEC_MP3,
        ] {
            var decoder: OpaquePointer?
            XCTAssertEqual(vp_ffmpeg_audio_decoder_create(codec, nil, 0, { _, frame in
                guard let frame else { return }
                XCTAssertEqual(frame.pointee.abi_version, 1)
                XCTAssertEqual(frame.pointee.struct_size, UInt32(MemoryLayout<VPFFPCMFrame>.stride))
                XCTAssertEqual(frame.pointee.reserved.0, 0)
                XCTAssertEqual(frame.pointee.reserved.1, 0)
                XCTAssertEqual(frame.pointee.reserved.2, 0)
            }, nil, nil, &decoder), 0)
            let handle = try XCTUnwrap(decoder)
            var invalid: UInt8 = 0
            XCTAssertEqual(
                vp_ffmpeg_audio_decoder_push(handle, &invalid, 1, 7),
                FFmpegPCMAudioDecoder.invalidPacketErrorCode
            )
            vp_ffmpeg_audio_decoder_flush(handle)
            vp_ffmpeg_audio_decoder_flush(handle)
            vp_ffmpeg_audio_decoder_destroy(handle)
        }

        var decoder: OpaquePointer?
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_create(VPFF_CODEC_H264, nil, 0, { _, _ in }, nil, nil, &decoder), 0)
        XCTAssertNil(decoder)
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_create(VPFF_CODEC_AAC, nil, 1, { _, _ in }, nil, nil, &decoder), 0)
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_create(VPFF_CODEC_AAC, nil, 0, nil, nil, nil, &decoder), 0)
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_create(VPFF_CODEC_AAC, nil, 0, { _, _ in }, nil, nil, nil), 0)
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_push(nil, nil, 0, 1), 0)
        var byte: UInt8 = 0
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_create(
            VPFF_CODEC_AAC, &byte, 64 * 1_024 * 1_024 + 1,
            { _, _ in }, nil, nil, &decoder
        ), 0)
        XCTAssertEqual(vp_ffmpeg_audio_decoder_create(
            VPFF_CODEC_AAC, nil, 0, { _, _ in }, nil, nil, &decoder
        ), 0)
        let capped = try XCTUnwrap(decoder)
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_push(
            capped, &byte, 64 * 1_024 * 1_024 + 1, 1
        ), 0)
        XCTAssertLessThan(vp_ffmpeg_audio_decoder_push(capped, &byte, 1, 0), 0)
        vp_ffmpeg_audio_decoder_destroy(capped)
        vp_ffmpeg_audio_decoder_flush(nil)
        vp_ffmpeg_audio_decoder_destroy(nil)
    }
    func testSwiftNaturalDrainKeepsSilentPushTokenForThreeTailCallbacks() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac,
            extradata: Data([0x12, 0x10]),
            api: native
        )
        let start = CMTime(value: 90_000, timescale: 90_000)
        native.outputScripts = [[]]
        native.drainOutputScripts = [[
            .stereo(frames: 2),
            .stereo(frames: 2),
            .stereo(frames: 2),
        ]]

        XCTAssertEqual(try decoder.push(makeSample(id: 1, pts: start)), [])
        let tail = try decoder.drainForNaturalEOF()

        XCTAssertEqual(native.drainCount, 1)
        XCTAssertEqual(tail.count, 3)
        XCTAssertEqual(tail.map(CMSampleBufferGetPresentationTimeStamp), [
            start,
            CMTimeAdd(start, CMTime(value: 2, timescale: 48_000)),
            CMTimeAdd(start, CMTime(value: 4, timescale: 48_000)),
        ])
        XCTAssertEqual(try decoder.drainForNaturalEOF(), [])
        XCTAssertEqual(native.drainCount, 1, "重复 drain 不得重发 native EOF 或发布尾帧")
    }
    func testSixApprovedCodecsUseLiveFFmpegCreateNotACodecFake() throws {
        let api = LiveFFmpegAudioDecoderAPI()
        for codec: VPlayerPlayback.AudioCodec in [.aac, .mp1, .mp2, .mp3, .ac3, .eac3] {
            let handle = try api.create(codec: codec, extradata: Data()) { _ in }
            handle.destroy()
        }
    }
    func testNativeCAllocationAdmissionReservesBeforeCopiesAndReleasesAtFreePoints() throws {
        let probe = AudioCAllocationProbe()
        var admission = VPFFAudioAllocationAdmission()
        admission.context = Unmanaged.passUnretained(probe).toOpaque()
        admission.reserve = { context, bytes, role in
            guard let context, bytes > 0 else { return nil }
            let probe = Unmanaged<AudioCAllocationProbe>.fromOpaque(context).takeUnretainedValue()
            return probe.reserve(bytes: Int(bytes), role: role)
        }
        admission.release = { context, token in
            guard let context, let token else { return }
            let probe = Unmanaged<AudioCAllocationProbe>.fromOpaque(context).takeUnretainedValue()
            probe.release(token)
        }
        var decoder: OpaquePointer?
        var extradata = [UInt8]([0x12, 0x10])
        guard let rawFixtureBaseURL = ProcessInfo.processInfo.environment["VPLAYER_FIXTURE_BASE_URL"],
              let fixtureBaseURL = URL(string: rawFixtureBaseURL),
              fixtureBaseURL.scheme == "http",
              fixtureBaseURL.host == "127.0.0.1",
              fixtureBaseURL.port != nil else {
            throw XCTSkip("需由 fixture HTTP runner 注入")
        }
        let fixtureURL = fixtureBaseURL.appending(path: "progressive-h264-aac.ts")
        let recorder = DemuxEventRecorder()
        let demuxer = FFmpegDemuxer()
        try demuxer.start(url: fixtureURL, sink: recorder.record)
        let events = recorder.waitForTerminal(timeout: 5)
        let tracks = try XCTUnwrap(events.compactMap { event -> DemuxTrackSet? in
            if case let .tracks(value) = event { return value }; return nil
        }.first)
        let audio = try XCTUnwrap(tracks.audio)
        let packet = try XCTUnwrap(events.compactMap { event -> DemuxPacket? in
            if case let .packet(value) = event, value.streamIndex == audio.streamIndex { return value }
            return nil
        }.first)
        XCTAssertEqual(audio.codec, .aac)
        XCTAssertEqual(vp_ffmpeg_audio_decoder_create(
            VPFF_CODEC_AAC, &extradata, extradata.count, { context, frame in
                guard let context, let frame, frame.pointee.frame_count > 0 else { return }
                Unmanaged<AudioCAllocationProbe>.fromOpaque(context).takeUnretainedValue().recordPCM()
            }, Unmanaged.passUnretained(probe).toOpaque(), &admission, &decoder
        ), 0)
        let native = try XCTUnwrap(decoder)
        let pushResult = packet.data.withUnsafeBytes { bytes in
            vp_ffmpeg_audio_decoder_push(native, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, 1)
        }
        XCTAssertGreaterThanOrEqual(pushResult, 0)
        XCTAssertEqual(vp_ffmpeg_audio_decoder_drain(native), -541_478_725,
                       "natural drain 必须以 FFmpeg 的真实 AVERROR_EOF 终止")
        XCTAssertGreaterThan(probe.pcmCallbackCount, 0)
        XCTAssertEqual(vp_ffmpeg_audio_decoder_drain(native), -541_478_725,
                       "重复 drain 只重申 EOF，不得重新发送或发布")
        vp_ffmpeg_audio_decoder_destroy(native)

        XCTAssertTrue(probe.events.contains { $0.role == VPFF_AUDIO_ALLOCATION_EXTRADATA })
        XCTAssertTrue(probe.events.contains { $0.role == VPFF_AUDIO_ALLOCATION_PACKET })
        XCTAssertTrue(probe.events.contains { $0.role == VPFF_AUDIO_ALLOCATION_TOKEN })
        XCTAssertTrue(probe.events.contains { $0.role == VPFF_AUDIO_ALLOCATION_RESAMPLER })
        XCTAssertEqual(probe.liveTokenCount, 0)
        XCTAssertEqual(probe.releaseCount, probe.reserveCount)
    }
    func testNativeLaneSerializesConcurrentPushAndFlush() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[], []]
        let entered = DispatchSemaphore(value: 0)
        let releasePush = DispatchSemaphore(value: 0)
        native.nativeEntrySignal = entered
        native.nextPushNativeBlocker = releasePush
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]), api: native)
        let push = DispatchQueue(label: "org.vplayer.tests.audio.push-flush.push").asyncResult {
            try decoder.push(self.makeSample(id: 81))
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        let flushed = expectation(description: "flush 返回")
        DispatchQueue(label: "org.vplayer.tests.audio.push-flush.flush").async {
            decoder.flush(); flushed.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 0.2), .timedOut,
                       "flush 不得在 push 尚占用 native lane 时进入 handle")
        releasePush.signal()
        XCTAssertTrue(push.wait(timeout: .now() + 1))
        wait(for: [flushed], timeout: 1)
        XCTAssertEqual(native.maxConcurrentNativeCalls, 1)
        XCTAssertEqual(native.pushedTokens, [1])
    }
    func testNativeLaneSerializesConcurrentPushAndDrain() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[], []]
        native.drainOutputScripts = [[]]
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]), api: native)
        XCTAssertEqual(try decoder.push(makeSample(id: 82)), [])
        let entered = DispatchSemaphore(value: 0)
        let releasePush = DispatchSemaphore(value: 0)
        native.nativeEntrySignal = entered
        native.nextPushNativeBlocker = releasePush
        let push = DispatchQueue(label: "org.vplayer.tests.audio.push-drain.push").asyncResult {
            try decoder.push(self.makeSample(id: 83))
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        let drain = DispatchQueue(label: "org.vplayer.tests.audio.push-drain.drain").asyncResult {
            try decoder.drainForNaturalEOF()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 0.2), .timedOut,
                       "drain 不得与 push 并发进入同一 native handle")
        releasePush.signal()
        XCTAssertTrue(push.wait(timeout: .now() + 1))
        XCTAssertTrue(drain.wait(timeout: .now() + 1))
        XCTAssertEqual(native.maxConcurrentNativeCalls, 1)
        XCTAssertEqual(native.pushedTokens, [1, 2])
    }
    func testNativeLaneDoesNotMixStreamingCollectorWithOrdinaryPush() throws {
        let ownership = HLSAudioCopyOwnership(maximumCompressedBytes: 128, maximumPCMBytes: 128,
                                              capacity: 8, applicationLedger: HLSDeliveryApplicationChargeLedger())
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[.stereo(frames: 2)], [.stereo(frames: 2)]]
        let entered = DispatchSemaphore(value: 0)
        let releaseStreaming = DispatchSemaphore(value: 0)
        native.nativeEntrySignal = entered
        native.nextPushNativeBlocker = releaseStreaming
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]),
                                                api: native, hlsCopyOwnership: ownership)
        let streamed = AudioPTSRecorder()
        let streamingInputPTS = CMTime(value: 84_000, timescale: 48_000)
        let ordinaryInputPTS = CMTime(value: 88_000, timescale: 48_000)
        let streaming = DispatchQueue(label: "org.vplayer.tests.audio.stream-normal.stream").asyncResult {
            try decoder.pushStreamingForHLS(self.makeSample(id: 84, pts: streamingInputPTS)) { sample in
                streamed.append(CMSampleBufferGetPresentationTimeStamp(sample))
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        let ordinary = DispatchQueue(label: "org.vplayer.tests.audio.stream-normal.ordinary").asyncResult {
            try decoder.push(self.makeSample(id: 85, pts: ordinaryInputPTS))
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 0.2), .timedOut,
                       "普通 push 不得在 streaming collector mode 存活时进入 native handle")
        releaseStreaming.signal()
        XCTAssertTrue(streaming.wait(timeout: .now() + 1))
        XCTAssertTrue(ordinary.wait(timeout: .now() + 1))
        guard let streamingOutcome = streaming.outcome,
              case .success = streamingOutcome,
              let ordinaryOutcome = ordinary.outcome,
              case let .success(ordinarySamples) = ordinaryOutcome else {
            return XCTFail("两个 receipt 都必须完整返回，不能由 collector mode 串线")
        }
        XCTAssertEqual(native.maxConcurrentNativeCalls, 1)
        XCTAssertEqual(native.pushedTokens, [1, 2])
        let streamedPTS = streamed.snapshot
        XCTAssertEqual(streamedPTS.count, 1)
        XCTAssertEqual(ordinarySamples.count, 1)
        guard let streamedSamplePTS = streamedPTS.first, let ordinarySample = ordinarySamples.first else {
            return XCTFail("失败诊断必须保留 receipt 计数，不能以数组索引终止进程")
        }
        let ordinarySamplePTS = CMSampleBufferGetPresentationTimeStamp(ordinarySample)
        XCTAssertEqual(streamedSamplePTS, streamingInputPTS,
                       "streaming receipt 必须保留其输入 PTS，不能接收 ordinary collector 的结果")
        XCTAssertEqual(ordinarySamplePTS, ordinaryInputPTS,
                       "ordinary receipt 必须保留其输入 PTS，不能接收 streaming collector 的结果")
        XCTAssertNotEqual(streamingInputPTS, ordinaryInputPTS)
    }
    func testNativeLaneCancelRejectsQueuedWaiterWithoutEnteringHandle() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[], []]
        let entered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        native.nativeEntrySignal = entered
        native.nextPushNativeBlocker = releaseFirst
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]), api: native)
        let first = DispatchQueue(label: "org.vplayer.tests.audio.cancel-waiter.first").asyncResult {
            try decoder.push(self.makeSample(id: 86))
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        let waiter = DispatchQueue(label: "org.vplayer.tests.audio.cancel-waiter.waiter").asyncResult {
            try decoder.push(self.makeSample(id: 87))
        }
        let cancelled = expectation(description: "cancel 返回")
        DispatchQueue(label: "org.vplayer.tests.audio.cancel-waiter.cancel").async {
            decoder.cancelHLSAdmission(); cancelled.fulfill()
        }
        releaseFirst.signal()
        XCTAssertTrue(first.wait(timeout: .now() + 1))
        XCTAssertTrue(waiter.wait(timeout: .now() + 1))
        wait(for: [cancelled], timeout: 1)
        guard let waiterOutcome = waiter.outcome, case let .failure(error) = waiterOutcome else {
            return XCTFail("cancel 后 queued native waiter 必须受控失败")
        }
        XCTAssertEqual(error as? PlaybackCoreError,
                       .audioFallbackDecode(FFmpegPCMAudioDecoder.destroyedErrorCode))
        XCTAssertEqual(native.maxConcurrentNativeCalls, 1)
        XCTAssertEqual(native.pushedTokens, [1])
    }
    func testConcurrentCloseWaitsForNativeDestroyCompletion() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        let destroyEntered = DispatchSemaphore(value: 0)
        let releaseDestroy = DispatchSemaphore(value: 0)
        native.destroyEntrySignal = destroyEntered
        native.nextDestroyNativeBlocker = releaseDestroy
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]), api: native)

        let firstClose = DispatchQueue(label: "org.vplayer.tests.audio.destroy.first").asyncResult {
            decoder.destroy()
        }
        XCTAssertEqual(destroyEntered.wait(timeout: .now() + 1), .success,
                       "第一个 close 必须已实际进入 native destroy")
        let secondClose = DispatchQueue(label: "org.vplayer.tests.audio.destroy.second").asyncResult {
            decoder.cancelHLSAdmission()
        }
        XCTAssertFalse(secondClose.wait(timeout: .now() + 0.2),
                       "native destroy 仍阻塞时，第二个 close 不得抢先报告 teardown 完成")

        releaseDestroy.signal()
        XCTAssertTrue(firstClose.wait(timeout: .now() + 1))
        XCTAssertTrue(secondClose.wait(timeout: .now() + 1))
        XCTAssertEqual(native.destroyCount, 1)
    }
    func testNativeLaneRejectsSameThreadCallbackReentry() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[.stereo(frames: 2)]]
        let box = AudioDecoderReentryBox()
        let recorder = AudioCoreErrorRecorder()
        native.onBeforeSynchronousCallback = {
            if let error = box.pushFromCallback() { recorder.append(error) }
        }
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]), api: native)
        box.install(decoder, sample: try makeSample(id: 89))
        _ = try decoder.push(makeSample(id: 88))
        XCTAssertEqual(native.maxConcurrentNativeCalls, 1)
        XCTAssertEqual(native.pushedTokens, [1])
        XCTAssertEqual(recorder.snapshot,
                       [.audioFallbackDecode(FFmpegPCMAudioDecoder.destroyedErrorCode)])
    }
    func testNativeCAllocationFailureAndFailedPushCannotMasqueradeAsEOFTail() throws {
        guard let rawFixtureBaseURL = ProcessInfo.processInfo.environment["VPLAYER_FIXTURE_BASE_URL"],
              let fixtureBaseURL = URL(string: rawFixtureBaseURL),
              fixtureBaseURL.scheme == "http", fixtureBaseURL.host == "127.0.0.1",
              fixtureBaseURL.port != nil else {
            throw XCTSkip("需由 fixture HTTP runner 注入")
        }
        let recorder = DemuxEventRecorder()
        let demuxer = FFmpegDemuxer()
        try demuxer.start(url: fixtureBaseURL.appending(path: "progressive-h264-aac.ts"), sink: recorder.record)
        let events = recorder.waitForTerminal(timeout: 5)
        let tracks = try XCTUnwrap(events.compactMap { event -> DemuxTrackSet? in
            if case let .tracks(value) = event { return value }
            return nil
        }.first)
        let audio = try XCTUnwrap(tracks.audio)
        let packet = try XCTUnwrap(events.compactMap { event -> DemuxPacket? in
            if case let .packet(value) = event, value.streamIndex == audio.streamIndex { return value }
            return nil
        }.first)
        let probe = AudioCAllocationProbe()
        var admission = VPFFAudioAllocationAdmission()
        admission.context = Unmanaged.passUnretained(probe).toOpaque()
        admission.reserve = { context, bytes, role in
            guard let context, bytes > 0 else { return nil }
            return Unmanaged<AudioCAllocationProbe>.fromOpaque(context).takeUnretainedValue()
                .reserve(bytes: Int(bytes), role: role)
        }
        admission.release = { context, token in
            guard let context, let token else { return }
            Unmanaged<AudioCAllocationProbe>.fromOpaque(context).takeUnretainedValue().release(token)
        }
        var native: OpaquePointer?
        var extradata = [UInt8]([0x12, 0x10])
        XCTAssertEqual(vp_ffmpeg_audio_decoder_create(VPFF_CODEC_AAC, &extradata, extradata.count,
            { context, frame in
                guard let context, let frame else { return }
                Unmanaged<AudioCAllocationProbe>.fromOpaque(context).takeUnretainedValue().recordPCM(token: frame.pointee.pts)
            }, Unmanaged.passUnretained(probe).toOpaque(), &admission, &native), 0)
        let decoder = try XCTUnwrap(native)
        let firstPush = packet.data.withUnsafeBytes {
            vp_ffmpeg_audio_decoder_push(decoder, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count, 1)
        }
        XCTAssertGreaterThanOrEqual(firstPush, 0, "fixture 的首 AAC packet 必须是真实成功来源")
        probe.rejectFuture(role: VPFF_AUDIO_ALLOCATION_PACKET)
        let failedPush = packet.data.withUnsafeBytes {
            vp_ffmpeg_audio_decoder_push(decoder, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count, 2)
        }
        XCTAssertLessThan(failedPush, 0, "失败必须来自真实 C packet reserve")
        let drainStatus = vp_ffmpeg_audio_decoder_drain(decoder)
        XCTAssertEqual(drainStatus, -541_478_725, "不得用先前失败覆盖真实 drain status")
        XCTAssertTrue(probe.rejectedRoles.contains(VPFF_AUDIO_ALLOCATION_PACKET))
        XCTAssertFalse(probe.pcmTokens.isEmpty, "fixture drain 必须实际交付最后成功 token 的 PCM")
        XCTAssertTrue(probe.pcmTokens.allSatisfy { $0 == 1 }, "tail 只能沿用最后成功 token")
        vp_ffmpeg_audio_decoder_destroy(decoder)
        XCTAssertEqual(probe.liveTokenCount, 0)
        XCTAssertEqual(probe.releaseCount, probe.reserveCount)
    }
}
