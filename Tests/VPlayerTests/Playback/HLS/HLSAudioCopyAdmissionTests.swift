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

final class HLSAudioCopyAdmissionTests: XCTestCase, AudioRenderPipelineTestSupport, @unchecked Sendable {
    func testStreamingDecoderReleasesCompletedTokensAcrossLongProgram() throws {
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = Array(repeating: [.stereo(frames: 2)], count: 128)
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac,
            extradata: Data([0x12, 0x10]),
            api: native,
            hlsCopyOwnership: HLSAudioCopyOwnership(
                maximumCompressedBytes: 128,
                maximumPCMBytes: 128,
                capacity: 2,
                applicationLedger: HLSDeliveryApplicationChargeLedger()))

        for id in 1...128 {
            try decoder.pushStreamingForHLS(makeSample(id: UInt64(id))) { _ in }
        }

        XCTAssertEqual(native.pushedTokens.count, 128)
    }
    func testAudioCopyAdmissionKeepsPCMBlockChargeUntilLastSampleAliasReleases() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSAudioCopyOwnership(
            maximumCompressedBytes: 128 * 1_024,
            maximumPCMBytes: 128 * 1_024,
            capacity: 8,
            applicationLedger: ledger
        )
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[.stereo(frames: 2)]]
        var output: CMSampleBuffer? = try FFmpegPCMAudioDecoder(
            codec: .aac,
            extradata: Data([0x12, 0x10]),
            api: native,
            hlsCopyOwnership: ownership
        ).push(makeSample(id: 1)).first

        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        XCTAssertEqual(ownership.copyEvents.map(\.phase), [.compressedInput, .pcmData, .cmBlock])
        XCTAssertTrue(ownership.copyEvents.allSatisfy(\.wasChargedBeforeCopy))
        XCTAssertNotNil(output)
        output = nil
        XCTAssertEqual(ledger.chargedBytes, 0, "最终 CMBlock/sample alias 释放前不得退费")
    }
    func testADTSCarryAndRawAACAliasKeepFramingChargeUntilLastReceiverAlias() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSAudioCopyOwnership(
            maximumCompressedBytes: 64 * 1_024,
            maximumPCMBytes: 64 * 1_024,
            capacity: 8,
            applicationLedger: ledger
        )
        var adtsFrames: [FramedCompressedAudioFrame] = []
        let adts = ADTSAudioFramingStrategy(sampleRate: 48_000, hlsCopyOwnership: ownership) {
            adtsFrames.append($0)
        }
        // 13 bytes: 7-byte ADTS header + 6-byte payload. Split at the boundary
        // so carry.append and frame extraction are both exercised by production code.
        let complete = Data([0xFF, 0xF1, 0x4C, 0x80, 0x01, 0xBF, 0xFC, 1, 2, 3, 4, 5, 6])
        try adts.push(.init(data: complete.prefix(5), presentationTimeStamp: .zero,
                            pts: 0, dts: nil, duration: nil, containerMarkedCorrupt: false))
        try adts.push(.init(data: complete.dropFirst(5), presentationTimeStamp: .zero,
                            pts: 0, dts: nil, duration: nil, containerMarkedCorrupt: false))
        XCTAssertEqual(adtsFrames.count, 1)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        adtsFrames.removeAll()

        var rawAlias: FramedCompressedAudioFrame? = nil
        let raw = RawAACFramingStrategy(hlsCopyOwnership: ownership) { rawAlias = $0 }
        try raw.push(.init(data: Data([1, 2, 3]), presentationTimeStamp: .zero,
                           pts: 0, dts: nil, duration: nil, containerMarkedCorrupt: false))
        XCTAssertEqual(rawAlias?.payload, Data([1, 2, 3]), "receiver 必须实际持有 raw AAC alias")
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        rawAlias = nil
        raw.destroy()
        adts.destroy()
        XCTAssertEqual(ledger.chargedBytes, 0)
    }
    func testCancelWakesBlockedAudioAdmissionBeforeNativeDestroyAndLeavesSiblingUsable() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let blockedOwnership = HLSAudioCopyOwnership(
            maximumCompressedBytes: 64,
            maximumPCMBytes: 64,
            capacity: 1,
            applicationLedger: ledger
        )
        let siblingOwnership = HLSAudioCopyOwnership(
            maximumCompressedBytes: 64,
            maximumPCMBytes: 64,
            capacity: 1,
            applicationLedger: ledger
        )
        let native = FakeFFmpegAudioDecoderAPI()
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac, extradata: Data([0x12, 0x10]), api: native,
            hlsCopyOwnership: blockedOwnership
        )
        // fake 的同步 callback 在 PCM Data 拷贝前等待；必须预占同一真实域，
        // 不能错误预占 compressed input。
        let first = try XCTUnwrap(blockedOwnership.pcmTemporary.acquire(bytes: 16))
        let enteredWait = expectation(description: "callback admission starts waiting")
        native.outputScripts = [[.stereo(frames: 2)]]
        native.onBeforeSynchronousCallback = { enteredWait.fulfill() }
        let push = DispatchQueue(label: "org.vplayer.tests.audio.cancel").asyncResult {
            try decoder.push(self.makeSample(id: 1))
        }
        wait(for: [enteredWait], timeout: 1)
        decoder.cancelHLSAdmission()
        XCTAssertTrue(push.wait(timeout: .now() + 1))
        XCTAssertEqual(native.destroyCount, 1)
        XCTAssertTrue(native.destroyOccurredAfterCallbackReturned)
        first.release()
        XCTAssertNotNil(siblingOwnership.compressedInput.acquire(bytes: 32),
                        "取消一个音频局部域不得毒化同账本 sibling")
    }
    func testThreePCMCallbacksUnderOneFrameHeadroomStreamWithoutReplayOrDeadlock() throws {
        let ownership = HLSAudioCopyOwnership(
            maximumCompressedBytes: 64, maximumPCMBytes: 16, capacity: 1,
            applicationLedger: HLSDeliveryApplicationChargeLedger()
        )
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[.stereo(frames: 2), .stereo(frames: 2), .stereo(frames: 2)]]
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]),
                                                api: native, hlsCopyOwnership: ownership)
        // 该受控 streaming API 必须在每个 callback 内完成可释放的最终交付，
        // 而不是把三个带 pcm lease 的 frame 堆在 push 返回后的 collector 中。
        var sampleCounts: [Int] = []
        var timestamps: [CMTime] = []
        try decoder.pushStreamingForHLS(makeSample(id: 22)) { sample in
            sampleCounts.append(CMSampleBufferGetNumSamples(sample))
            timestamps.append(CMSampleBufferGetPresentationTimeStamp(sample))
            // 真实下游在 callback 内消费而非把三帧反压回同一 native push。
        }
        XCTAssertEqual(sampleCounts, [2, 2, 2])
        XCTAssertEqual(Set(timestamps).count, 3)
    }
    func testPCMStreamingConsumerFailurePreservesOriginalSystemDiagnostic() throws {
        let ownership = HLSAudioCopyOwnership(
            maximumCompressedBytes: 64, maximumPCMBytes: 16, capacity: 1,
            applicationLedger: HLSDeliveryApplicationChargeLedger()
        )
        let native = FakeFFmpegAudioDecoderAPI()
        native.outputScripts = [[.stereo(frames: 2)]]
        let decoder = try FFmpegPCMAudioDecoder(
            codec: .aac, extradata: Data([0x12, 0x10]),
            api: native, hlsCopyOwnership: ownership
        )
        let original = NSError(
            domain: "PCMConsumer.UnitTest", code: -818,
            userInfo: [NSLocalizedDescriptionKey: "PCM consumer 原始失败原因"]
        )

        XCTAssertThrowsError(try decoder.pushStreamingForHLS(makeSample(id: 23)) { _ in
            throw original
        }) { error in
            let shown = String(reflecting: error)
            XCTAssertTrue(shown.contains("PCMConsumer.UnitTest(-818)"), shown)
            XCTAssertTrue(shown.contains("PCM consumer 原始失败原因"), shown)
            XCTAssertTrue(shown.contains("NSError"), shown)
            XCTAssertTrue(shown.contains("audio.pcm-output"), shown)
            guard let core = error as? PlaybackCoreError else { return XCTFail("PCM 回调应返回内部具体错误") }
            XCTAssertEqual(PlaybackController.failure(for: core).retryDisposition, .chooseAnotherChannel)
        }
    }
    func testADTSMultiFrameAndRemainingCarryKeepIndependentLastHolderCharges() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSAudioCopyOwnership(maximumCompressedBytes: 64 * 1_024,
                                              maximumPCMBytes: 64 * 1_024, capacity: 8,
                                              applicationLedger: ledger)
        var frames: [FramedCompressedAudioFrame] = []
        let strategy = ADTSAudioFramingStrategy(sampleRate: 48_000, hlsCopyOwnership: ownership) { frames.append($0) }
        let frame = Data([0xFF, 0xF1, 0x4C, 0x80, 0x01, 0xBF, 0xFC, 1, 2, 3, 4, 5, 6])
        var burst = Data()
        burst.append(frame)
        burst.append(frame)
        burst.append(frame.prefix(5))
        try strategy.push(.init(data: burst, presentationTimeStamp: .zero,
                                pts: 0, dts: nil, duration: nil, containerMarkedCorrupt: false))
        XCTAssertEqual(frames.count, 2)
        frames.removeFirst()
        XCTAssertGreaterThan(ledger.chargedBytes, 0, "第二帧与残余 carry 仍须各自保留费用")
        frames.removeAll()
        XCTAssertGreaterThan(ledger.chargedBytes, 0, "仅残余 carry 仍是最后 holder")
        strategy.destroy()
        XCTAssertEqual(ledger.chargedBytes, 0)
    }
    func testADTSRejectsOver96SegmentsBeforeCopyOrAdmission() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSAudioCopyOwnership(maximumCompressedBytes: 64 * 1_024,
                                              maximumPCMBytes: 64 * 1_024, capacity: 128,
                                              applicationLedger: ledger)
        var received = 0
        let strategy = ADTSAudioFramingStrategy(sampleRate: 48_000, hlsCopyOwnership: ownership) { _ in received += 1 }
        let minimumFrame = Data([0xFF, 0xF1, 0x4C, 0x80, 0x01, 0xBF, 0xFC, 1, 2, 3, 4, 5, 6])
        var burst = Data()
        for _ in 0...96 { burst.append(minimumFrame) }
        XCTAssertThrowsError(try strategy.push(.init(data: burst, presentationTimeStamp: .zero,
                                                      pts: 0, dts: nil, duration: nil,
                                                      containerMarkedCorrupt: false)))
        XCTAssertEqual(received, 0)
        #if DEBUG
        XCTAssertTrue(ownership.copyEvents.isEmpty,
                      "超过 96 段必须在构造/admit 临时数组前拒绝")
        #endif
        XCTAssertEqual(ledger.chargedBytes, 0)
    }
    func testDrainAdmissionCancelWaitsForDrainReturnBeforeDestroy() throws {
        let ownership = HLSAudioCopyOwnership(maximumCompressedBytes: 64, maximumPCMBytes: 16,
                                              capacity: 1, applicationLedger: HLSDeliveryApplicationChargeLedger())
        let native = FakeFFmpegAudioDecoderAPI()
        let decoder = try FFmpegPCMAudioDecoder(codec: .aac, extradata: Data([0x12, 0x10]),
                                                api: native, hlsCopyOwnership: ownership)
        // fake 的 drain token 来自上一成功 push；先建立一个真实的 silent pending token，
        // 避免 token=0 在 callback validation 前被拒绝而绕过 pcm admission。
        native.outputScripts = [[]]
        XCTAssertEqual(try decoder.push(makeSample(id: 71)), [])
        native.drainOutputScripts = [[.stereo(frames: 2)]]
        let held = try XCTUnwrap(ownership.pcmTemporary.acquire(bytes: 16))
        let observation = decoder.debugDrainCancelOrderingProbe()
        let drain = DispatchQueue(label: "org.vplayer.tests.audio.drain").asyncResult {
            try decoder.drainForNaturalEOF()
        }
        XCTAssertTrue(observation.waitUntilPCMAdmissionBlocked(timeout: 1))
        decoder.cancelHLSAdmission()
        XCTAssertTrue(drain.wait(timeout: .now() + 1))
        guard let outcome = drain.outcome else {
            return XCTFail("drain 必须返回受控 cancellation 结果")
        }
        switch outcome {
        case .success:
            XCTFail("取消唤醒 budget wait 后，drain 不得静默报告成功")
        case let .failure(error):
            XCTAssertEqual(error as? PlaybackCoreError,
                           .audioFallbackDecode(FFmpegPCMAudioDecoder.overflowErrorCode))
        }
        XCTAssertTrue(observation.destroyOccurredAfterDrainReturned)
        held.release()
    }
    func testComponentInjectionCreatesLiveDecoderAndAssemblerFramerWithOneOwnership() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSAudioCopyOwnership(maximumCompressedBytes: 4_096,
                                              maximumPCMBytes: 4_096, capacity: 8,
                                              applicationLedger: ledger)
        let factory = LivePCMAudioDecoderFactory(hlsCopyOwnership: ownership)
        let tracks = try AssemblerTestFixtures.audioTracks(extradata: Data([0x11, 0x90]))
        var assemblerEvents: [AudioAssemblerEvent] = []
        do {
            let assembler = try CompressedAudioAssembler(
                trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) },
                eventSink: { assemblerEvents.append($0) },
                formatState: AssemblyFormatState(trackSet: tracks),
                hlsCopyOwnership: ownership
            )
            try assembler.push(AssemblerTestFixtures.audioPacket(data: Data([0x21, 0x22]), codec: .aac))
            do {
                let decoder = try factory.makeDecoder(codec: .aac, extradata: Data([0x12, 0x10]))
                withExtendedLifetime(decoder) {
                    XCTAssertFalse(assemblerEvents.isEmpty, "assembler 必须实际创建并使用 injected framer")
                }
            }
            #if DEBUG
            let events = ownership.copyEvents
            XCTAssertFalse(events.isEmpty, "DEBUG 组件接缝必须看到真实 admission")
            XCTAssertTrue(events.allSatisfy(\.wasChargedBeforeCopy))
            #else
            XCTFail("该组件注入接缝证据必须在 DEBUG admission 观测下执行")
            #endif
        }
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
            "Emitted frame aliases retain their real paid backing after assembler destruction")
        assemblerEvents.removeAll()
        XCTAssertEqual(ledger.chargedBytes, 0)
    }
}
