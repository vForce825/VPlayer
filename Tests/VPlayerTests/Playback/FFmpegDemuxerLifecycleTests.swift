// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Darwin
import Dispatch
import Foundation
import XCTest
@testable import VPlayerPlayback

final class FFmpegDemuxerLifecycleTests: XCTestCase, FFmpegDemuxerTestSupport {
    func testRecorderRecognizesEveryTerminalBeforeWaiting() {
        let terminals: [DemuxEvent] = [.endOfStream, .cancelled, .failure(.demuxRead(-74))]
        for terminal in terminals {
            let recorder = DemuxEventRecorder()
            recorder.record(terminal)
            XCTAssertEqual(recorder.waitForTerminal(timeout: 0), [terminal])
            XCTAssertEqual(recorder.waitForTerminal(timeout: 0), [terminal],
                "A second reader must retain the original terminal observation")
        }
    }

    func testRecorderRetainsNonterminalBurstAndExactFailedTerminal() {
        let recorder = DemuxEventRecorder()
        let packet = DemuxEvent.packet(DemuxPacket(streamIndex: 0, codec: .video(.h264),
            data: Data([0]), presentationTimeStamp: .zero, decodeTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 25), isKey: true, isCorrupt: false))
        for _ in 0..<128 { recorder.record(packet) }
        XCTAssertEqual(recorder.waitForCount(128, timeout: 0), Array(repeating: packet, count: 128))
        let terminal = DemuxEvent.failure(.demuxRead(-75))
        DispatchQueue.global().async {
            for _ in 128..<65_000 { recorder.record(packet) }
            recorder.record(terminal)
        }
        let events = recorder.waitForTerminal(timeout: 5)
        XCTAssertEqual(events.count, 65_001)
        XCTAssertEqual(events.last, terminal)
        XCTAssertTrue(events.dropLast().allSatisfy { $0 == packet })
    }

#if DEBUG
    func testBootstrapPacketLimitAccepts64AndRejects65WithoutLeaking() {
        let accepted = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_PACKET_LIMIT_EXACT)
        XCTAssertEqual(accepted.status, 0)
        XCTAssertEqual(accepted.details.peak_packet_count, 64)
        XCTAssertEqual(accepted.details.live_resource_count, 0)

        let rejected = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_PACKET_LIMIT_OVERFLOW)
        XCTAssertLessThan(rejected.status, 0)
        XCTAssertEqual(rejected.details.peak_packet_count, 64)
        XCTAssertEqual(rejected.details.live_resource_count, 0)
    }
#endif

#if DEBUG
    func testBootstrapByteLimitAcceptsExactBoundAndRejectsOneByteOverWithoutLeaking() {
        let accepted = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_BYTE_LIMIT_EXACT)
        XCTAssertEqual(accepted.status, 0)
        XCTAssertEqual(accepted.details.peak_accounted_bytes, 16 * 1_024 * 1_024)
        XCTAssertEqual(accepted.details.live_resource_count, 0)

        let rejected = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_BYTE_LIMIT_OVERFLOW)
        XCTAssertLessThan(rejected.status, 0)
        XCTAssertLessThan(rejected.details.peak_accounted_bytes, 16 * 1_024 * 1_024)
        XCTAssertEqual(rejected.details.live_resource_count, 0)
    }
#endif

#if DEBUG
    func testBootstrapRejectsEOFAndBothParserZeroProgressFormsWithoutLeaking() {
        let eof = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_EOF_BEFORE_DIMENSIONS)
        XCTAssertLessThan(eof.status, 0)
        XCTAssertEqual(eof.details.live_resource_count, 0)

        let noOutput = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_ZERO_CONSUMED_NO_OUTPUT)
        XCTAssertLessThan(noOutput.status, 0)
        XCTAssertEqual(noOutput.details.parser_call_count, 1)
        XCTAssertEqual(noOutput.details.live_resource_count, 0)

        let retry = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_ZERO_CONSUMED_WITH_OUTPUT)
        XCTAssertEqual(retry.status, 0)
        XCTAssertEqual(retry.details.parser_call_count, 2)
        XCTAssertEqual(retry.details.retried_same_input, 1)
        XCTAssertEqual(retry.details.live_resource_count, 0)

        let repeated = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_REPEATED_ZERO_CONSUMED)
        XCTAssertLessThan(repeated.status, 0)
        XCTAssertEqual(repeated.details.parser_call_count, 2)
        XCTAssertEqual(repeated.details.retried_same_input, 1)
        XCTAssertEqual(repeated.details.live_resource_count, 0)
    }
#endif

#if DEBUG
    func testBootstrapRestoresInitialAndPacketLocalStreamStateInReplayOrder() {
        let result = runBootstrapDebugScenario(VPFF_BOOTSTRAP_DEBUG_SNAPSHOT_REPLAY)

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.details.initial_width, 1_280)
        XCTAssertEqual(result.details.initial_height, 720)
        XCTAssertEqual(result.details.replayed_packet_count, 3)
        XCTAssertEqual(result.details.first_replay_width, 1_280)
        XCTAssertEqual(result.details.first_replay_time_base_num, 1)
        XCTAssertEqual(result.details.first_replay_time_base_den, 90_000)
        XCTAssertEqual(result.details.second_replay_sample_rate, 48_000)
        XCTAssertEqual(result.details.second_replay_time_base_num, 1)
        XCTAssertEqual(result.details.second_replay_time_base_den, 48_000)
        XCTAssertEqual(result.details.third_replay_width, 1_920)
        XCTAssertEqual(result.details.third_replay_height, 1_080)
        XCTAssertEqual(result.details.third_replay_time_base_num, 1)
        XCTAssertEqual(result.details.third_replay_time_base_den, 45_000)
        XCTAssertEqual(result.details.live_resource_count, 0)
    }
#endif

    func testAcceptsHTTPAndHTTPSAndPreservesExactUTF8BytesAndLength() throws {
        for rawURL in ["http://example.invalid/live.ts", "https://example.invalid/频道.m3u8"] {
            let bridge = FakeFFmpegDemuxBridge()
            let recorder = DemuxEventRecorder()
            let subject = FFmpegDemuxer(bridge: bridge)
            let url = try XCTUnwrap(URL(string: rawURL))

            try subject.start(url: url, sink: recorder.record)

            XCTAssertEqual(recorder.waitForTerminal().last, .endOfStream)
            XCTAssertEqual(bridge.createCount, 1)
            XCTAssertEqual(bridge.urlBytes, Data(url.absoluteString.utf8))
            XCTAssertEqual(bridge.timeoutUS, 30_000_000)
        }
    }

    func testRejectsEveryNonHTTPTopLevelSchemeBeforeCreatingBridge() throws {
        for rawURL in [
            "udp://239.1.1.1:1234",
            "rtp://239.1.1.1:1234",
            "file:///tmp/video.ts",
            "tcp://example.invalid:80",
            "data:text/plain,hello",
            "crypto+http://example.invalid/live.ts",
            "relative/path",
        ] {
            let bridge = FakeFFmpegDemuxBridge()
            let subject = FFmpegDemuxer(bridge: bridge)
            let url = try XCTUnwrap(URL(string: rawURL))
            let expectedScheme = url.scheme?.lowercased() ?? ""

            XCTAssertThrowsError(try subject.start(url: url, sink: { _ in })) { error in
                XCTAssertEqual(error as? PlaybackCoreError, .unsupportedProtocol(expectedScheme))
            }
            XCTAssertEqual(bridge.createCount, 0)
        }
    }

    func testCErrorKindsMapOnlyToInternalPlaybackCoreErrors() throws {
        let cases: [(VPFFDemuxErrorKind, Int32, PlaybackCoreError)] = [
            (VPFF_DEMUX_ERROR_OPEN, -10, .ffmpegFailure(kind: .open, stage: .read, status: -10)),
            (VPFF_DEMUX_ERROR_READ, -11, .ffmpegFailure(kind: .read, stage: .read, status: -11)),
            (VPFF_DEMUX_ERROR_TIMEOUT, -12, .ffmpegFailure(kind: .timeout, stage: .read, status: -12)),
            (VPFF_DEMUX_ERROR_UNSUPPORTED_VIDEO, -13, .ffmpegFailure(kind: .unsupportedVideo, stage: .read, status: -13)),
            (VPFF_DEMUX_ERROR_UNSUPPORTED_AUDIO, -14, .ffmpegFailure(kind: .unsupportedAudio, stage: .read, status: -14)),
        ]
        for entry in cases {
            let bridge = FakeFFmpegDemuxBridge { handle in
                handle.emitTerminal(VPFF_EVENT_ERROR, errorKind: entry.0, ffmpegError: entry.1)
                return entry.1
            }
            XCTAssertEqual(try run(bridge: bridge).last, .failure(entry.2))
        }
    }

    func testFFmpegFailuresExposeTheirActualStageAndReturnCode() throws {
        let cases: [(VPFFDemuxErrorKind, VPFFDemuxErrorStage, String, Int32)] = [
            (VPFF_DEMUX_ERROR_OPEN, VPFF_DEMUX_STAGE_OPEN, "打开", -401),
            (VPFF_DEMUX_ERROR_OPEN, VPFF_DEMUX_STAGE_STREAM_INFO, "流信息", -402),
            (VPFF_DEMUX_ERROR_READ, VPFF_DEMUX_STAGE_BSF_RECEIVE, "接收", -403),
            (VPFF_DEMUX_ERROR_TIMEOUT, VPFF_DEMUX_STAGE_READ, "读取", -404),
        ]
        var messages: [String] = []
        for (kind, stage, name, code) in cases {
            let bridge = FakeFFmpegDemuxBridge { handle in
                handle.emitTerminal(VPFF_EVENT_ERROR, errorKind: kind, ffmpegError: code, errorStage: stage)
                return code
            }
            guard case let .failure(error)? = try run(bridge: bridge).last else {
                return XCTFail("FFmpeg 错误必须保留到播放终态")
            }
            let failure = PlaybackController.failure(for: error)
            XCTAssertTrue(failure.userMessage.contains(name), failure.userMessage)
            XCTAssertTrue(failure.userMessage.contains(String(code)), failure.userMessage)
            messages.append(failure.userMessage)
        }
        XCTAssertEqual(Set(messages).count, 4)
    }

    func testUnsupportedCodecFailuresKeepSelectionVersusRuntimeStageAndStatus() throws {
        for kind in [VPFF_DEMUX_ERROR_UNSUPPORTED_VIDEO, VPFF_DEMUX_ERROR_UNSUPPORTED_AUDIO] {
            var messages: [String] = []
            for stage in [VPFF_DEMUX_STAGE_SELECTION, VPFF_DEMUX_STAGE_READ] {
                let bridge = FakeFFmpegDemuxBridge { handle in
                    handle.emitTerminal(VPFF_EVENT_ERROR, errorKind: kind, ffmpegError: -405, errorStage: stage)
                    return -405
                }
                guard case .failure(let failure) = try XCTUnwrap(try run(bridge: bridge).last) else {
                    return XCTFail("不支持的编码必须形成具体错误")
                }
                let mapped = PlaybackController.failure(for: failure)
                XCTAssertTrue(mapped.userMessage.contains("-405"), mapped.userMessage)
                XCTAssertEqual(mapped.retryDisposition, .chooseAnotherChannel)
                messages.append(mapped.userMessage)
            }
            XCTAssertNotEqual(messages[0], messages[1], "轨道选择与运行中变更必须能区分")
        }
    }

    func testMalformedEnumPointerSizeAndTimeBaseAreRejectedWithoutDereference() throws {
        let invalidTimeBase = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1]), timeBaseDen: 0))
            return 0
        }
        XCTAssertEqual(
            try run(bridge: invalidTimeBase).last,
            .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode))
        )

        let invalidEnum = FakeFFmpegDemuxBridge { handle in
            handle.emitTerminal(VPFFDemuxEventKind(rawValue: 99))
            return 0
        }
        XCTAssertEqual(
            try run(bridge: invalidEnum).last,
            .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode))
        )

        let invalidSize = FakeFFmpegDemuxBridge { handle in
            handle.emitMalformedPacketPointerSize()
            return 0
        }
        XCTAssertEqual(
            try run(bridge: invalidSize).last,
            .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode))
        )
    }

    func testRejectsUnknownCodecStageAndFlagValuesAndCancelsNativeRun() throws {
        let unknownCodec = VPFFCodec(rawValue: 99)
        let unknownChannelOrder = VPFFChannelOrder(rawValue: 99)
        let unknownStage = VPFFDemuxErrorStage(rawValue: 99)
        let unknownError = VPFFDemuxErrorKind(rawValue: 99)
        let scripts: [(String, FakeFFmpegDemuxBridge.RunScript)] = [
            ("unknown video codec", { handle in
                var track = RawTrackSpec.h264()
                track.codec = unknownCodec
                handle.emitTracks(video: track)
                return 0
            }),
            ("unknown audio codec", { handle in
                var track = RawTrackSpec.aac()
                track.codec = unknownCodec
                handle.emitTracks(audio: track)
                return 0
            }),
            ("unknown packet codec", { handle in
                handle.emitPacket(.init(codec: unknownCodec, data: Data([1])))
                return 0
            }),
            ("unknown channel order", { handle in
                var track = RawTrackSpec.aac()
                track.channelOrder = unknownChannelOrder
                handle.emitTracks(audio: track)
                return 0
            }),
            ("unknown video field order", { handle in
                var track = RawTrackSpec.h264()
                track.fieldOrder = 99
                handle.emitTracks(video: track)
                return 0
            }),
            ("unknown error stage", { handle in
                handle.emitTerminal(
                    VPFF_EVENT_ERROR,
                    errorKind: VPFF_DEMUX_ERROR_READ,
                    ffmpegError: -1,
                    errorStage: unknownStage
                )
                return 0
            }),
            ("missing error stage", { handle in
                handle.emitTerminal(
                    VPFF_EVENT_ERROR,
                    errorKind: VPFF_DEMUX_ERROR_READ,
                    ffmpegError: -1,
                    errorStage: VPFF_DEMUX_STAGE_NONE
                )
                return 0
            }),
            ("stage on non-error", { handle in
                handle.emitTerminal(VPFF_EVENT_END, errorStage: VPFF_DEMUX_STAGE_READ)
                return 0
            }),
            ("unknown error kind", { handle in
                handle.emitTerminal(
                    VPFF_EVENT_ERROR,
                    errorKind: unknownError,
                    ffmpegError: -1,
                    errorStage: VPFF_DEMUX_STAGE_READ
                )
                return 0
            }),
            ("non-boolean program presence", { handle in
                handle.emitRawEvent { event in
                    event.kind = VPFF_EVENT_END
                    event.has_program_id = 2
                }
                return 0
            }),
            ("non-boolean track presence", { handle in
                handle.emitRawEvent { event in
                    event.kind = VPFF_EVENT_TRACKS
                    event.video.present = 2
                }
                return 0
            }),
            ("non-boolean channel-mask presence", { handle in
                handle.emitRawEvent { event in
                    event.kind = VPFF_EVENT_TRACKS
                    event.audio.present = 1
                    event.audio.has_channel_layout_mask = 2
                }
                return 0
            }),
            ("non-boolean packet flag", { handle in
                handle.emitRawEvent { event in
                    event.kind = VPFF_EVENT_PACKET
                    event.packet.stream_index = 0
                    event.packet.codec = VPFF_CODEC_H264
                    event.packet.time_base_num = 1
                    event.packet.time_base_den = 90_000
                    event.packet.is_key = 2
                }
                return 0
            }),
        ]

        for (label, script) in scripts {
            let bridge = FakeFFmpegDemuxBridge(runScript: script)
            XCTAssertEqual(
                try run(bridge: bridge).last,
                .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode)),
                label
            )
            XCTAssertEqual(waitForDestroy(bridge.handle), 1, label)
            XCTAssertEqual(bridge.handle?.cancelCount, 1, label)
        }
    }

    func testRejectsInvalidRequiredFieldsAndOversizedBorrowedBuffersBeforeCopying() throws {
        let scripts: [(String, FakeFFmpegDemuxBridge.RunScript)] = [
            ("no present tracks", { handle in
                handle.emitTracks()
                return 0
            }),
            ("negative track index", { handle in
                var track = RawTrackSpec.h264()
                track.streamIndex = -1
                handle.emitTracks(video: track)
                return 0
            }),
            ("zero video width", { handle in
                handle.emitTracks(video: .h264(width: 0))
                return 0
            }),
            ("zero video height", { handle in
                var track = RawTrackSpec.h264()
                track.height = 0
                handle.emitTracks(video: track)
                return 0
            }),
            ("negative video delay", { handle in
                var track = RawTrackSpec.h264()
                track.videoDelay = -1
                handle.emitTracks(video: track)
                return 0
            }),
            ("zero sample rate", { handle in
                var track = RawTrackSpec.aac()
                track.sampleRate = 0
                handle.emitTracks(audio: track)
                return 0
            }),
            ("zero channel count", { handle in
                var track = RawTrackSpec.aac()
                track.channelCount = 0
                handle.emitTracks(audio: track)
                return 0
            }),
            ("zero native channel mask", { handle in
                handle.emitTracks(audio: .aac(mask: 0))
                return 0
            }),
            ("native mask channel-count mismatch", { handle in
                handle.emitTracks(audio: .aac(mask: 1))
                return 0
            }),
            ("negative packet index", { handle in
                handle.emitPacket(.init(streamIndex: -1, codec: VPFF_CODEC_H264))
                return 0
            }),
            ("oversized packet", { handle in
                handle.emitOversizedPacketSize()
                return 0
            }),
            ("oversized extradata", { handle in
                handle.emitOversizedTrackExtradata()
                return 0
            }),
        ]

        for (label, script) in scripts {
            let bridge = FakeFFmpegDemuxBridge(runScript: script)
            XCTAssertEqual(
                try run(bridge: bridge).last,
                .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode)),
                label
            )
            XCTAssertEqual(waitForDestroy(bridge.handle), 1, label)
            XCTAssertEqual(bridge.handle?.cancelCount, 1, label)
        }
    }

    func testRejectsOversizedURLBeforeCreatingBridge() throws {
        let bridge = FakeFFmpegDemuxBridge()
        let subject = FFmpegDemuxer(bridge: bridge)
        let rawURL = "https://example.invalid/" + String(repeating: "a", count: 64 * 1_024)
        let url = try XCTUnwrap(URL(string: rawURL))

        XCTAssertThrowsError(try subject.start(url: url, sink: { _ in })) { error in
            XCTAssertEqual(error as? PlaybackCoreError, .demuxOpen(FFmpegDemuxer.oversizedValueErrorCode))
        }
        XCTAssertEqual(bridge.createCount, 0)
    }

    func testIdenticalTimelineDiscontinuityIsDeliveredBeforePacket() throws {
        let first = RawTrackSpec.h264(width: 1_920, extradata: Data([1]))
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(video: first)
            handle.emitTracks(
                video: first,
                kind: VPFF_EVENT_DISCONTINUITY,
                discontinuityReason: VPFF_DISCONTINUITY_TIMELINE_RESET
            )
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([9])))
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }

        let events = try run(bridge: bridge)
        XCTAssertEqual(events.count, 4)
        guard case .tracks = events[0],
              case let .discontinuity(tracks, reason) = events[1],
              case .packet = events[2] else {
            return XCTFail("expected tracks, timeline discontinuity, packet")
        }
        XCTAssertEqual(tracks.video?.width, 1_920)
        XCTAssertEqual(reason, .timelineReset)
        XCTAssertEqual(events[3], .endOfStream)
    }

    func testFormatChangeDiscontinuityCarriesExplicitReason() throws {
        let changed = RawTrackSpec.h264(width: 1_280, extradata: Data([2]))
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(video: RawTrackSpec.h264())
            handle.emitTracks(
                video: changed,
                kind: VPFF_EVENT_DISCONTINUITY,
                discontinuityReason: VPFF_DISCONTINUITY_FORMAT_CHANGE
            )
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }

        let events = try run(bridge: bridge)
        guard case let .discontinuity(tracks, reason) = events.dropFirst().first else {
            return XCTFail("expected a format-change discontinuity")
        }
        XCTAssertEqual(tracks.video?.width, 1_280)
        XCTAssertEqual(reason, .formatChange)
    }

    func testMissingOrUnknownDiscontinuityReasonIsMalformed() throws {
        for (label, reason) in [
            ("missing", VPFF_DISCONTINUITY_NONE),
            ("unknown", VPFFDemuxDiscontinuityReason(rawValue: 99)),
        ] {
            let bridge = FakeFFmpegDemuxBridge { handle in
                handle.emitTracks(
                    video: .h264(),
                    kind: VPFF_EVENT_DISCONTINUITY,
                    discontinuityReason: reason
                )
                return 0
            }

            XCTAssertEqual(
                try run(bridge: bridge).last,
                .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode)),
                label
            )
            XCTAssertEqual(waitForDestroy(bridge.handle), 1, label)
            XCTAssertEqual(bridge.handle?.cancelCount, 1, label)
        }
    }

    func testNonDiscontinuityEventIgnoresUnknownDiscontinuityReason() throws {
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(
                video: .h264(),
                discontinuityReason: VPFFDemuxDiscontinuityReason(rawValue: 99)
            )
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }

        let events = try run(bridge: bridge)
        guard case .tracks = events.first else { return XCTFail("expected tracks") }
        XCTAssertEqual(events.last, .endOfStream)
    }

    func testCancelWhileProducerIsBlockedClearsQueueAndEmitsExactlyOneCancelled() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.demux.cancel-full")
        let unblockDrain = DispatchSemaphore(value: 0)
        executor.submit { unblockDrain.wait() }
        let fifthAttempted = DispatchSemaphore(value: 0)
        let producerReleased = DispatchSemaphore(value: 0)
        let bridge = FakeFFmpegDemuxBridge { handle in
            for index in 0..<4 {
                handle.emitPacket(.init(streamIndex: Int32(index), codec: VPFF_CODEC_H264, data: Data([UInt8(index)])))
            }
            fifthAttempted.signal()
            handle.emitPacket(.init(streamIndex: 4, codec: VPFF_CODEC_H264, data: Data([4])))
            producerReleased.signal()
            handle.emitTerminal(VPFF_EVENT_CANCELLED)
            return 0
        }
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge, executor: executor, capacity: 4)
        try subject.start(url: try httpURL(), sink: recorder.record)
        XCTAssertEqual(fifthAttempted.wait(timeout: .now() + 2), .success)

        subject.cancel()
        XCTAssertEqual(producerReleased.wait(timeout: .now() + 2), .success)
        unblockDrain.signal()
        let events = recorder.waitForTerminal()
        XCTAssertEqual(events, [.cancelled])
        XCTAssertEqual(events.filter(\.isTerminal).count, 1)
    }

    func testCancelBeforeRunRepeatedCancelAndDoubleStartAreSafe() throws {
        let ioQueue = DispatchQueue(label: "org.vplayer.tests.demux.io-gated")
        let ioGate = DispatchSemaphore(value: 0)
        ioQueue.async { ioGate.wait() }
        let bridge = FakeFFmpegDemuxBridge { handle in
            XCTAssertTrue(handle.isCancelled)
            handle.emitTerminal(VPFF_EVENT_CANCELLED)
            return 0
        }
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge, ioQueue: ioQueue)
        try subject.start(url: try httpURL(), sink: recorder.record)

        XCTAssertThrowsError(try subject.start(url: try httpURL(), sink: recorder.record)) { error in
            XCTAssertEqual(error as? PlaybackCoreError, .demuxOpen(FFmpegDemuxer.doubleStartErrorCode))
        }
        subject.cancel()
        subject.cancel()
        ioGate.signal()

        XCTAssertEqual(recorder.waitForTerminal(), [.cancelled])
        XCTAssertGreaterThanOrEqual(bridge.handle?.cancelCount ?? 0, 1)
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
    }

    func testCancelAfterEndHasWonDoesNotCancelLiveNativeHandle() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.demux.end-wins")
        let unblockDrain = DispatchSemaphore(value: 0)
        executor.submit { unblockDrain.wait() }
        let endEmitted = DispatchSemaphore(value: 0)
        let allowRunReturn = DispatchSemaphore(value: 0)
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitTerminal(VPFF_EVENT_END)
            endEmitted.signal()
            allowRunReturn.wait()
            return 0
        }
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge, executor: executor)
        try subject.start(url: try httpURL(), sink: recorder.record)
        XCTAssertEqual(endEmitted.wait(timeout: .now() + 2), .success)

        subject.cancel()

        XCTAssertEqual(bridge.handle?.cancelCount, 0)
        unblockDrain.signal()
        XCTAssertEqual(recorder.waitForTerminal(), [.endOfStream])
        subject.cancel()
        XCTAssertEqual(bridge.handle?.cancelCount, 0)
        allowRunReturn.signal()
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
    }

    func testDuplicateAndPostTerminalCallbacksAreIgnored() throws {
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1])))
            handle.emitTerminal(VPFF_EVENT_END)
            handle.emitTerminal(VPFF_EVENT_CANCELLED)
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([2])))
            handle.emitTerminal(
                VPFF_EVENT_ERROR,
                errorKind: VPFF_DEMUX_ERROR_READ,
                ffmpegError: -1
            )
            return 0
        }

        let events = try run(bridge: bridge)

        XCTAssertEqual(events.compactMap(\.packet).map(\.data), [Data([1])])
        XCTAssertEqual(events.filter(\.isTerminal), [.endOfStream])
        XCTAssertEqual(events.last, .endOfStream)
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
    }

    func testSinkReentrantCancelAndDeinitDoNotDeadlockOrUseFreedHandle() throws {
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1])))
            XCTAssertTrue(handle.waitUntilCancelled())
            handle.emitTerminal(VPFF_EVENT_CANCELLED)
            return 0
        }
        let terminal = expectation(description: "reentrant cancel terminal")
        let events = DemuxLockedEventList()
        var subject: FFmpegDemuxer? = FFmpegDemuxer(bridge: bridge)
        let weakSubject = WeakDemuxerBox(subject)
        try subject?.start(url: try httpURL()) { event in
            events.append(event)
            if case .packet = event { weakSubject.value?.cancel() }
            if event.isTerminal { terminal.fulfill() }
        }
        wait(for: [terminal], timeout: 5)
        XCTAssertEqual(events.snapshot.filter(\.isTerminal).count, 1)
        subject = nil
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)

        let deinitBridge = FakeFFmpegDemuxBridge { handle in
            XCTAssertTrue(handle.waitUntilCancelled())
            handle.emitTerminal(VPFF_EVENT_CANCELLED)
            return 0
        }
        var deinitSubject: FFmpegDemuxer? = FFmpegDemuxer(bridge: deinitBridge)
        try deinitSubject?.start(url: try httpURL(), sink: { _ in })
        deinitSubject = nil
        XCTAssertEqual(waitForDestroy(deinitBridge.handle), 1)
    }

    func testOneThousandDeterministicLifecycleInterleavingsHaveOneTerminalAndOneDestroy() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.demux.race.executor")
        let ioQueue = DispatchQueue(label: "org.vplayer.tests.demux.race.io")
        for iteration in 0..<1_000 {
            let bridge = FakeFFmpegDemuxBridge { handle in
                if handle.isCancelled {
                    handle.emitTerminal(VPFF_EVENT_CANCELLED)
                } else {
                    handle.emitTerminal(VPFF_EVENT_END)
                }
                return 0
            }
            let recorder = DemuxEventRecorder()
            let subject = FFmpegDemuxer(
                bridge: bridge,
                executor: executor,
                capacity: 4,
                ioQueue: ioQueue
            )
            try subject.start(url: try httpURL(), sink: recorder.record)
            if iteration.isMultiple(of: 2) { subject.cancel() }
            if iteration.isMultiple(of: 3) { subject.cancel() }
            let events = recorder.waitForTerminal()
            XCTAssertEqual(events.filter(\.isTerminal).count, 1, "iteration \(iteration)")
            if let terminalIndex = events.firstIndex(where: \.isTerminal) {
                XCTAssertEqual(terminalIndex, events.index(before: events.endIndex))
            }
            XCTAssertEqual(waitForDestroy(bridge.handle), 1, "iteration \(iteration)")
        }
    }

    func testLiveCCreateRejectsEmbeddedNULAndNonHTTPAndCancelBeforeRunAvoidsNetwork() {
        var handle: OpaquePointer?
        let invalidURLs: [[UInt8]] = [
            Array("file:///tmp/a.ts".utf8),
            Array("http://example.invalid/a".utf8) + [0] + Array(".ts".utf8),
        ]
        for bytes in invalidURLs {
            handle = nil
            let result = bytes.withUnsafeBufferPointer { buffer in
                vp_ffmpeg_demuxer_create(
                    buffer.baseAddress,
                    buffer.count,
                    10_000_000,
                    cDemuxSmokeCallback,
                    nil,
                    &handle
                )
            }
            XCTAssertLessThan(result, 0)
            XCTAssertNil(handle)
        }

        let recorder = DemuxCSmokeRecorder()
        let context = Unmanaged.passUnretained(recorder).toOpaque()
        let bytes = Array("http://127.0.0.1:1/never-opened.ts".utf8)
        handle = nil
        let createResult = bytes.withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                10_000_000,
                cDemuxSmokeCallback,
                context,
                &handle
            )
        }
        XCTAssertEqual(createResult, 0)
        guard let lowercaseHandle = handle else { return XCTFail("missing live C handle") }
        vp_ffmpeg_demuxer_cancel(lowercaseHandle)
        XCTAssertEqual(vp_ffmpeg_demuxer_run(lowercaseHandle), 0)
        vp_ffmpeg_demuxer_destroy(lowercaseHandle)
        XCTAssertEqual(recorder.kinds, [Int(VPFF_EVENT_CANCELLED.rawValue)])

        let uppercaseBytes = Array("HTTPS://127.0.0.1:1/never-opened.ts".utf8)
        handle = nil
        let uppercaseResult = uppercaseBytes.withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                10_000_000,
                cDemuxSmokeCallback,
                context,
                &handle
            )
        }
        XCTAssertEqual(uppercaseResult, 0)
        guard let uppercaseHandle = handle else { return XCTFail("missing uppercase live C handle") }
        vp_ffmpeg_demuxer_cancel(uppercaseHandle)
        XCTAssertEqual(vp_ffmpeg_demuxer_run(uppercaseHandle), 0)
        vp_ffmpeg_demuxer_destroy(uppercaseHandle)
        XCTAssertEqual(
            recorder.kinds,
            [Int(VPFF_EVENT_CANCELLED.rawValue), Int(VPFF_EVENT_CANCELLED.rawValue)]
        )
    }

    func testLiveCCreateRejectsNullEmptyInvalidUTF8OversizedAndNonpositiveTimeout() {
        var handle: OpaquePointer?
        let validBytes = Array("https://example.invalid/live.ts".utf8)

        XCTAssertLessThan(
            vp_ffmpeg_demuxer_create(
                nil,
                1,
                10_000_000,
                cDemuxSmokeCallback,
                nil,
                &handle
            ),
            0
        )
        let emptyResult = [UInt8]().withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                0,
                10_000_000,
                cDemuxSmokeCallback,
                nil,
                &handle
            )
        }
        XCTAssertLessThan(emptyResult, 0)
        let invalidUTF8Result = [UInt8(0xC0), UInt8(0xAF)].withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                10_000_000,
                cDemuxSmokeCallback,
                nil,
                &handle
            )
        }
        XCTAssertLessThan(invalidUTF8Result, 0)
        let oversizedBytes = Array("https://".utf8) + Array(repeating: UInt8(ascii: "a"), count: 64 * 1_024)
        let oversizedResult = oversizedBytes.withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                10_000_000,
                cDemuxSmokeCallback,
                nil,
                &handle
            )
        }
        XCTAssertLessThan(oversizedResult, 0)
        let timeoutResult = validBytes.withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                0,
                cDemuxSmokeCallback,
                nil,
                &handle
            )
        }
        XCTAssertLessThan(timeoutResult, 0)
        let nilCallbackResult = validBytes.withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                10_000_000,
                nil,
                nil,
                &handle
            )
        }
        XCTAssertLessThan(nilCallbackResult, 0)
        let nilOutputResult = validBytes.withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                10_000_000,
                cDemuxSmokeCallback,
                nil,
                nil
            )
        }
        XCTAssertLessThan(nilOutputResult, 0)
        XCTAssertNil(handle)
    }

    func testLiveCDemuxerIgnoresHTTPProxyForDirectHTTPSAndHTTPChildHLSSegments() throws {
        // AVERROR_PROTOCOL_NOT_FOUND = -MKTAG(0xF8, 'P', 'R', 'O') = -1330794744
        let protocolNotFound: Int32 = -1_330_794_744

        let savedHTTPProxy = getenv("http_proxy").map { String(cString: $0) }
        let savedNoProxy = getenv("no_proxy").map { String(cString: $0) }
        setenv("http_proxy", "http://127.0.0.1:9", 1)
        unsetenv("no_proxy")
        defer {
            if let savedHTTPProxy {
                setenv("http_proxy", savedHTTPProxy, 1)
            } else {
                unsetenv("http_proxy")
            }
            if let savedNoProxy {
                setenv("no_proxy", savedNoProxy, 1)
            } else {
                unsetenv("no_proxy")
            }
        }

        let tlsProbe = try LoopbackTLSProbeServer()
        defer { tlsProbe.stop() }

        // 1. Direct https:// open must bypass http_proxy and dial the local TLS port directly
        //    instead of failing with AVERROR_PROTOCOL_NOT_FOUND via httpproxy://.
        let directURL = "https://127.0.0.1:\(tlsProbe.port)/live.m3u8"
        let directResult = runLiveCDemuxer(url: directURL, timeoutUS: 5_000_000)
        XCTAssertEqual(directResult.createStatus, 0)
        XCTAssertNotEqual(
            directResult.runStatus,
            protocolNotFound,
            "Direct HTTPS open must not attempt uncompiled httpproxy:// when http_proxy is set"
        )
        XCTAssertNotEqual(directResult.terminalErrorCode, protocolNotFound)
        XCTAssertGreaterThanOrEqual(
            tlsProbe.acceptedCount,
            1,
            "FFmpeg must connect directly to the HTTPS origin rather than routing through http_proxy"
        )
        XCTAssertEqual(
            tlsProbe.firstClientBytes.first,
            0x16,
            "Direct connection must start a TLS ClientHello record (0x16), not an HTTP proxy CONNECT"
        )

        // 2. HTTP HLS playlist referencing an HTTPS segment must also bypass http_proxy on both
        //    the initial HTTP playlist fetch and the child HTTPS segment open via vpff_io_open
        //    (even though FFmpeg's ffio_copy_url_options drops empty-string http_proxy).
        tlsProbe.reset()
        let playlist = """
        #EXTM3U\r
        #EXT-X-VERSION:3\r
        #EXT-X-TARGETDURATION:4\r
        #EXTINF:4.0,\r
        https://127.0.0.1:\(tlsProbe.port)/seg0.ts\r
        #EXT-X-ENDLIST\r
        """
        let httpServer = try LoopbackHTTPPlaylistServer(playlistBody: Data(playlist.utf8))
        defer { httpServer.stop() }

        let hlsURL = "http://127.0.0.1:\(httpServer.port)/live.m3u8"
        let hlsResult = runLiveCDemuxer(url: hlsURL, timeoutUS: 5_000_000)
        XCTAssertEqual(hlsResult.createStatus, 0)
        XCTAssertNotEqual(hlsResult.runStatus, protocolNotFound)
        XCTAssertNotEqual(hlsResult.terminalErrorCode, protocolNotFound)
        XCTAssertGreaterThanOrEqual(
            httpServer.requestCount,
            1,
            "HTTP HLS master/media fetch must bypass http_proxy and hit the local HTTP origin"
        )
        XCTAssertGreaterThanOrEqual(
            tlsProbe.acceptedCount,
            1,
            "HLS child HTTPS segment open via vpff_io_open must bypass http_proxy"
        )
        XCTAssertEqual(
            tlsProbe.firstClientBytes.first,
            0x16,
            "HLS child HTTPS segment open must initiate a direct TLS ClientHello"
        )
    }

    private func runLiveCDemuxer(
        url: String,
        timeoutUS: Int64
    ) -> (createStatus: Int32, runStatus: Int32, terminalErrorCode: Int32?) {
        let recorder = ProxyRegressionEventRecorder()
        let context = Unmanaged.passUnretained(recorder).toOpaque()
        var handle: OpaquePointer?
        let urlBytes = Array(url.utf8)
        let createStatus = urlBytes.withUnsafeBufferPointer { buffer in
            vp_ffmpeg_demuxer_create(
                buffer.baseAddress,
                buffer.count,
                timeoutUS,
                cProxyRegressionDemuxCallback,
                context,
                &handle
            )
        }
        guard createStatus == 0, let handle else {
            return (createStatus, createStatus, nil)
        }
        defer { vp_ffmpeg_demuxer_destroy(handle) }
        let runStatus = vp_ffmpeg_demuxer_run(handle)
        return (createStatus, runStatus, recorder.terminalErrorCode)
    }
}

private final class ProxyRegressionEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedTerminalErrorCode: Int32?

    var terminalErrorCode: Int32? { lock.withLock { storedTerminalErrorCode } }

    func record(_ event: VPFFDemuxEvent) {
        if event.kind == VPFF_EVENT_ERROR {
            lock.withLock { storedTerminalErrorCode = event.ffmpeg_error }
        }
    }
}

private func cProxyRegressionDemuxCallback(
    _ context: UnsafeMutableRawPointer?,
    _ event: UnsafePointer<VPFFDemuxEvent>?
) {
    guard let context, let event else { return }
    Unmanaged<ProxyRegressionEventRecorder>
        .fromOpaque(context)
        .takeUnretainedValue()
        .record(event.pointee)
}

private final class LoopbackTLSProbeServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var storedAcceptedCount = 0
    private var storedFirstClientBytes: [UInt8] = []
    private let finished = DispatchSemaphore(value: 0)

    var acceptedCount: Int { lock.withLock { storedAcceptedCount } }
    var firstClientBytes: [UInt8] { lock.withLock { storedFirstClientBytes } }

    init() throws {
        let (fd, boundPort) = try Self.makeLoopbackListener()
        listenFD = fd
        port = boundPort
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.serveLoop()
            self.finished.signal()
        }
    }

    func reset() {
        lock.withLock {
            storedAcceptedCount = 0
            storedFirstClientBytes = []
        }
    }

    func stop() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldClose else { return }
        _ = finished.wait(timeout: .now() + 2)
        _ = Darwin.close(listenFD)
    }

    private func serveLoop() {
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfd.revents & Int16(POLLNVAL | POLLERR | POLLHUP)) != 0 { break }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            _ = setsockopt(
                clientFD,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
            var buffer = [UInt8](repeating: 0, count: 16)
            let readCount = Darwin.recv(clientFD, &buffer, buffer.count, 0)
            let captured = readCount > 0 ? Array(buffer.prefix(readCount)) : []
            lock.withLock {
                storedAcceptedCount += 1
                if storedFirstClientBytes.isEmpty {
                    storedFirstClientBytes = captured
                }
            }
            _ = Darwin.close(clientFD)
        }
    }

    fileprivate static func makeLoopbackListener() throws -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.bind(fd, sockAddr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            _ = Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        guard Darwin.listen(fd, 8) == 0 else {
            _ = Darwin.close(fd)
            throw POSIXError(.EIO)
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.getsockname(fd, sockAddr, &length)
            }
        }
        guard nameResult == 0 else {
            _ = Darwin.close(fd)
            throw POSIXError(.EIO)
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }
}

private final class LoopbackHTTPPlaylistServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let responseBytes: Data
    private let lock = NSLock()
    private var stopped = false
    private var storedRequestCount = 0
    private let finished = DispatchSemaphore(value: 0)

    var requestCount: Int { lock.withLock { storedRequestCount } }

    init(playlistBody: Data) throws {
        let (fd, boundPort) = try LoopbackTLSProbeServer.makeLoopbackListener()
        listenFD = fd
        port = boundPort
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(playlistBody.count)\r\nConnection: close\r\n\r\n"
        var full = Data(header.utf8)
        full.append(playlistBody)
        responseBytes = full
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.serveLoop()
            self.finished.signal()
        }
    }

    func stop() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldClose else { return }
        _ = finished.wait(timeout: .now() + 2)
        _ = Darwin.close(listenFD)
    }

    private func serveLoop() {
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfd.revents & Int16(POLLNVAL | POLLERR | POLLHUP)) != 0 { break }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            _ = setsockopt(
                clientFD,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
            var buffer = [UInt8](repeating: 0, count: 1_024)
            _ = Darwin.recv(clientFD, &buffer, buffer.count, 0)
            lock.withLock { storedRequestCount += 1 }
            responseBytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.send(clientFD, base.advanced(by: offset), raw.count - offset, 0)
                    if written <= 0 { break }
                    offset += written
                }
            }
            _ = Darwin.close(clientFD)
        }
    }
}
