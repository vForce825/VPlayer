// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import CryptoKit
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

final class FFmpegVideoDecoderLifecycleTests: XCTestCase, FFmpegVideoDecoderTestSupport {
    func testFFmpegConfigureTransitionReturnsWhileNativeQueueIsBlocked() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.transition")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.transition.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let queueBlocked = expectation(description: "native submission queue blocked")
        let transitionReturned = expectation(description: "transition call returned")
        let releaseQueue = DispatchSemaphore(value: 0)
        defer { releaseQueue.signal() }
        queue.async {
            queueBlocked.fulfill()
            releaseQueue.wait()
        }
        wait(for: [queueBlocked], timeout: 2)

        let token = VideoDecoderTransitionToken()
        let format = try makeFormat(fieldCount: 2)
        let targetGeneration = generation
        executor.submit {
            decoder.transition(.configure(
                token: token,
                format: format,
                generation: targetGeneration
            ))
            transitionReturned.fulfill()
        }
        wait(for: [transitionReturned], timeout: 2)
        XCTAssertTrue(events.events.isEmpty)

        releaseQueue.signal()
        queue.sync {}
        drain(executor)

        XCTAssertEqual(events.events, [
            .transition(token: token, outcome: .completed),
        ])
    }

    func testFFmpegDrainAndInvalidateReturnsWhileQueueBlockedThenFlushesAndDestroys() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.drain")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.drain.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        decoder.transition(.configure(
            token: VideoDecoderTransitionToken(),
            format: try makeFormat(fieldCount: 2),
            generation: generation
        ))
        queue.sync {}
        drain(executor)

        let queueBlocked = expectation(description: "native submission queue blocked")
        let transitionReturned = expectation(description: "drain transition returned")
        let releaseQueue = DispatchSemaphore(value: 0)
        defer { releaseQueue.signal() }
        queue.async {
            queueBlocked.fulfill()
            releaseQueue.wait()
        }
        wait(for: [queueBlocked], timeout: 2)

        let token = VideoDecoderTransitionToken()
        executor.submit {
            decoder.transition(.drainAndInvalidate(token: token))
            transitionReturned.fulfill()
        }
        wait(for: [transitionReturned], timeout: 2)
        XCTAssertEqual(handle.tokens, [])
        XCTAssertEqual(handle.destroyCount, 0)

        releaseQueue.signal()
        queue.sync {}
        drain(executor)

        XCTAssertEqual(handle.tokens, [0])
        XCTAssertEqual(handle.destroyCount, 1)
        XCTAssertEqual(events.events.filter {
            if case let .transition(eventToken, _) = $0 { return eventToken == token }
            return false
        }, [
            .transition(token: token, outcome: .completed),
        ])
    }

    func testFFmpegNaturalDrainDeliversDelayedFrameWithoutDestroyingConfiguredSession() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.natural-drain")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.natural-drain.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let configurationToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: configurationToken,
            format: try makeFormat(fieldCount: 2),
            generation: generation
        ))
        queue.sync {}
        drain(executor)
        try decoder.decode(makeAccessUnit(id: 95), flags: [])
        queue.sync {}
        let delayedToken = try XCTUnwrap(handle.tokens.last)
        handle.handlePush { token in
            if token == 0 {
                deliverTestFrame(
                    token: delayedToken,
                    to: captured.receiver,
                    isInterlaced: false,
                    topFieldFirst: false
                )
            }
            return .success
        }

        let drainToken = VideoDecoderTransitionToken()
        decoder.transition(.drain(token: drainToken))
        queue.sync {}
        drain(executor)

        let identity = VideoDecoderEventIdentity(
            generation: generation,
            transitionToken: configurationToken
        )
        XCTAssertEqual(events.events, [
            .transition(token: configurationToken, outcome: .completed),
            // FFmpeg 已复制 compressed AU 后即可释放输入 admission；空包
            // drain 的重排序尾帧仍必须以该 AU 的原 identity 交付，二者
            // 不能绑成“等 frame 才完成”，否则连续无输出输入会堵住 HLS。
            .completed(accessUnitID: 95, identity: identity, disposition: .acceptedPending),
            .frame(accessUnitID: 95, identity: identity),
            .transition(token: drainToken, outcome: .completed),
        ])
        XCTAssertEqual(handle.tokens.suffix(1), [0])
        XCTAssertEqual(handle.destroyCount, 0)
    }

    func testFFmpegRetirementAfterNaturalDrainDestroysWithoutSendingSecondEOF() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(
            label: "org.vplayer.tests.ffmpeg.natural-drain-retirement")
        let queue = DispatchQueue(
            label: "org.vplayer.tests.ffmpeg.natural-drain-retirement.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue)
        let configurationToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: configurationToken,
            format: try makeFormat(fieldCount: 2),
            generation: generation))
        queue.sync {}
        drain(executor)

        let drainToken = VideoDecoderTransitionToken()
        decoder.transition(.drain(token: drainToken))
        queue.sync {}
        drain(executor)

        let retirementToken = VideoDecoderTransitionToken()
        decoder.transition(.drainAndInvalidate(token: retirementToken))
        queue.sync {}
        drain(executor)

        XCTAssertEqual(handle.tokens, [0],
                       "自然 EOF 已发送过空包，退休只能销毁 native handle，不能重复发送 EOF")
        XCTAssertEqual(handle.destroyCount, 1)
        XCTAssertEqual(events.events.suffix(2), [
            .transition(token: drainToken, outcome: .completed),
            .transition(token: retirementToken, outcome: .completed),
        ])
    }

    func testFFmpegCompletionIsProducedOnlyWhenPushEntersAUsableFrame() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.disposition")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.disposition.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let configurationToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: configurationToken,
            format: try makeFormat(fieldCount: 2),
            generation: generation
        ))
        queue.sync {}
        drain(executor)

        handle.handlePush { token in
            if handle.tokens.count == 1 {
                deliverTestFrame(token: token, to: captured.receiver)
            }
            return .success
        }
        try decoder.decode(makeAccessUnit(id: 17), flags: [])
        try decoder.decode(makeAccessUnit(id: 18), flags: [])
        queue.sync {}
        drain(executor)

        let identity = VideoDecoderEventIdentity(
            generation: generation,
            transitionToken: configurationToken
        )
        XCTAssertEqual(events.events, [
            .transition(token: configurationToken, outcome: .completed),
            .frame(accessUnitID: 17, identity: identity),
            .completed(accessUnitID: 17, identity: identity, disposition: .produced),
            .completed(accessUnitID: 18, identity: identity, disposition: .noFrame),
        ])
    }

    func testFFmpegPushFailureCompletesNoFrameEvenAfterSynchronousOutput() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.failure-disposition")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.failure-disposition.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let configurationToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: configurationToken,
            format: try makeFormat(fieldCount: 2),
            generation: generation
        ))
        queue.sync {}
        drain(executor)
        handle.handlePush { token in
            deliverTestFrame(token: token, to: captured.receiver)
            return FFmpegVideoPushResult(status: -123, failureToken: token)
        }

        try decoder.decode(makeAccessUnit(id: 19), flags: [])
        queue.sync {}
        drain(executor)

        let identity = VideoDecoderEventIdentity(
            generation: generation,
            transitionToken: configurationToken
        )
        XCTAssertEqual(events.events, [
            .transition(token: configurationToken, outcome: .completed),
            .frame(accessUnitID: 19, identity: identity),
            .submissionFailure(.badData(-123), identity: identity),
            .completed(accessUnitID: 19, identity: identity, disposition: .noFrame),
        ])
    }

    func testFFmpegPushFailureAfterConcurrentTransitionCompletesCancelledExactlyOnce() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.failure-transition")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.failure-transition.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let configurationToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: configurationToken,
            format: try makeFormat(fieldCount: 2),
            generation: generation
        ))
        queue.sync {}
        drain(executor)

        handle.pushResult = FFmpegVideoPushResult(status: -123, failureToken: nil)
        handle.arrangeBlockedPush()
        try decoder.decode(makeAccessUnit(id: 20), flags: [])
        XCTAssertTrue(handle.waitUntilPushStarts(timeout: 2))

        let invalidationToken = VideoDecoderTransitionToken()
        decoder.transition(.invalidate(token: invalidationToken))
        handle.releaseBlockedPush()
        queue.sync {}
        drain(executor)

        let identity = VideoDecoderEventIdentity(
            generation: generation,
            transitionToken: configurationToken
        )
        XCTAssertEqual(events.events, [
            .transition(token: configurationToken, outcome: .completed),
            .completed(accessUnitID: 20, identity: identity, disposition: .cancelled),
            .transition(token: invalidationToken, outcome: .completed),
        ])
    }

    func testFFmpegReorderedOldAUFrameMakesTheCurrentPushProduced() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.reordered")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.reordered.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let configurationToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: configurationToken,
            format: try makeFormat(fieldCount: 2),
            generation: generation
        ))
        queue.sync {}
        drain(executor)
        handle.handlePush { _ in
            let tokens = handle.tokens
            if tokens.count == 2 {
                deliverTestFrame(token: tokens[0], to: captured.receiver)
            }
            return .success
        }

        try decoder.decode(makeAccessUnit(id: 21), flags: [])
        try decoder.decode(makeAccessUnit(id: 22), flags: [])
        queue.sync {}
        drain(executor)

        let identity = VideoDecoderEventIdentity(
            generation: generation,
            transitionToken: configurationToken
        )
        XCTAssertEqual(events.events, [
            .transition(token: configurationToken, outcome: .completed),
            .completed(accessUnitID: 21, identity: identity, disposition: .acceptedPending),
            .frame(accessUnitID: 21, identity: identity),
            .completed(accessUnitID: 22, identity: identity, disposition: .produced),
        ])
    }

    func testLegalYUV420PFixtureIsDeterministicAndDeliveredByLiveBridge() throws {
        let bytes = try fixture(named: "h264-yuv420p-one-frame.h264")
        XCTAssertEqual(bytes.count, 56)
        XCTAssertEqual(
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            "0a8085c35f8aff2549edcfc89ffb692519928ab70f8bb45895e736347f342367"
        )

        let recorder = NativeVideoFFmpegFrameRecorder()
        let decoder = try makeNativeDecoder(threadCount: 1, recorder: recorder)
        defer { vp_ffmpeg_video_decoder_destroy(decoder) }

        var failureToken: Int64 = 99
        var hasFailureToken: UInt8 = 99
        let pushStatus = bytes.withUnsafeBytes { raw in
            vp_ffmpeg_video_decoder_push(
                decoder,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                raw.count,
                100,
                &failureToken,
                &hasFailureToken
            )
        }
        XCTAssertEqual(pushStatus, 0)
        XCTAssertEqual(failureToken, 0)
        XCTAssertEqual(hasFailureToken, 0)

        failureToken = 99
        hasFailureToken = 99
        let drainStatus = vp_ffmpeg_video_decoder_push(
            decoder, nil, 0, 0, &failureToken, &hasFailureToken
        )
        XCTAssertEqual(drainStatus, 0)
        XCTAssertEqual(failureToken, 0)
        XCTAssertEqual(hasFailureToken, 0)
        XCTAssertEqual(recorder.frames.count, 1)
        let frame = try XCTUnwrap(recorder.frames.first)
        XCTAssertEqual(frame.token, 100)
        XCTAssertEqual(frame.abiVersion, VPFF_VIDEO_DECODER_ABI_VERSION)
        XCTAssertEqual(frame.structSize, UInt32(MemoryLayout<VPFFVideoFrame>.size))
        XCTAssertEqual(frame.width, 16)
        XCTAssertEqual(frame.height, 16)
        XCTAssertTrue(frame.hasLuma)
        XCTAssertTrue(frame.hasChromaB)
        XCTAssertTrue(frame.hasChromaR)
        XCTAssertGreaterThanOrEqual(frame.lumaStride, 16)
        XCTAssertGreaterThanOrEqual(frame.chromaBStride, 8)
        XCTAssertGreaterThanOrEqual(frame.chromaRStride, 8)
        XCTAssertEqual(frame.firstLuma, 81)
        XCTAssertEqual(frame.firstChromaB, 90)
        XCTAssertEqual(frame.firstChromaR, 240)
    }

    func testThreadedDrainDeliversLegalFrameBeforeReportingLaterHigh10Token() throws {
        let legal = try fixture(named: "h264-yuv420p-one-frame.h264")
        let high10 = try fixture(named: "h264-high10-one-frame.h264")
        let recorder = NativeVideoFFmpegFrameRecorder()
        let decoder = try makeNativeDecoder(threadCount: 3, recorder: recorder)
        defer { vp_ffmpeg_video_decoder_destroy(decoder) }

        var failureToken: Int64 = 0
        var hasFailureToken: UInt8 = 0
        let legalStatus = legal.withUnsafeBytes { raw in
            vp_ffmpeg_video_decoder_push(
                decoder,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                raw.count,
                100,
                &failureToken,
                &hasFailureToken
            )
        }
        XCTAssertEqual(legalStatus, 0)
        XCTAssertEqual(failureToken, 0)
        XCTAssertEqual(hasFailureToken, 0)

        let high10Status = high10.withUnsafeBytes { raw in
            vp_ffmpeg_video_decoder_push(
                decoder,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                raw.count,
                200,
                &failureToken,
                &hasFailureToken
            )
        }
        XCTAssertEqual(high10Status, 0)
        XCTAssertEqual(failureToken, 0)
        XCTAssertEqual(hasFailureToken, 0)

        let drainStatus = vp_ffmpeg_video_decoder_push(
            decoder, nil, 0, 0, &failureToken, &hasFailureToken
        )
        XCTAssertEqual(drainStatus, Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT))
        XCTAssertEqual(failureToken, 200)
        XCTAssertEqual(hasFailureToken, 1)
        XCTAssertEqual(recorder.frames.map(\.token), [100])
    }

    func testRawHigh10FailureTokensRequireAPositivePTS() throws {
        let high10 = try fixture(named: "h264-high10-one-frame.h264")
        for (token, expectedToken) in [
            (Int64(41), Int64(41)),
            (Int64(0), nil),
            (Int64(-7), nil),
            (Int64.min, nil),
        ] {
            let recorder = NativeVideoFFmpegFrameRecorder()
            let decoder = try makeNativeDecoder(threadCount: 1, recorder: recorder)
            defer { vp_ffmpeg_video_decoder_destroy(decoder) }

            var failureToken: Int64 = 99
            var hasFailureToken: UInt8 = 99
            var status = high10.withUnsafeBytes { raw in
                vp_ffmpeg_video_decoder_push(
                    decoder,
                    raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    raw.count,
                    token,
                    &failureToken,
                    &hasFailureToken
                )
            }
            if status == 0 {
                status = vp_ffmpeg_video_decoder_push(
                    decoder, nil, 0, 0, &failureToken, &hasFailureToken
                )
            }

            XCTAssertEqual(
                status,
                Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                "token \(token)"
            )
            XCTAssertEqual(hasFailureToken, expectedToken == nil ? 0 : 1, "token \(token)")
            XCTAssertEqual(failureToken, expectedToken ?? 0, "token \(token)")
            XCTAssertTrue(recorder.frames.isEmpty, "token \(token)")
        }
    }

    func testLiveSwiftAdapterRetainsOnlyPositiveNativeFailureTokens() throws {
        let high10 = try fixture(named: "h264-high10-one-frame.h264")
        for (token, expectedToken) in [
            (Int64(41), Int64(41)),
            (Int64(0), nil),
            (Int64.min, nil),
        ] {
            let handle = try LiveFFmpegVideoDecoderAPI().create(
                extradata: Data(),
                threadCount: 1,
                receiver: { _ in XCTFail("High10 must not reach the Swift callback") }
            )
            defer { handle.destroy() }

            var result = high10.withUnsafeBytes { handle.push($0, token: token) }
            if result.status == 0 {
                result = Data().withUnsafeBytes { handle.push($0, token: 0) }
            }
            XCTAssertEqual(
                result,
                FFmpegVideoPushResult(
                    status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                    failureToken: expectedToken
                ),
                "token \(token)"
            )
        }
    }

    func testLiveSwiftAdapterNormalizesNativeFailureTokenSentinels() {
        for (token, hasFailureToken, expectedToken) in [
            (Int64(41), UInt8(1), Int64(41)),
            (Int64(0), UInt8(1), nil),
            (Int64.min, UInt8(1), nil),
            (Int64(41), UInt8(0), nil),
        ] as [(Int64, UInt8, Int64?)] {
            XCTAssertEqual(
                FFmpegVideoPushResult.liveBridge(
                    status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                    failureToken: token,
                    hasFailureToken: hasFailureToken
                ),
                FFmpegVideoPushResult(
                    status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                    failureToken: expectedToken
                )
            )
        }
    }

    func testNilFailureTokenOutputIsRejectedWithoutConsumingInput() throws {
        let bytes = try fixture(named: "h264-yuv420p-one-frame.h264")
        let recorder = NativeVideoFFmpegFrameRecorder()
        let decoder = try makeNativeDecoder(threadCount: 1, recorder: recorder)
        defer { vp_ffmpeg_video_decoder_destroy(decoder) }
        var hasFailureToken: UInt8 = 99

        let invalidStatus = bytes.withUnsafeBytes { raw in
            vp_ffmpeg_video_decoder_push(
                decoder,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                raw.count,
                301,
                nil,
                &hasFailureToken
            )
        }
        XCTAssertEqual(invalidStatus, -22)
        XCTAssertEqual(hasFailureToken, 0)
        XCTAssertTrue(recorder.frames.isEmpty)

        try assertLegalFixtureIsStillConsumed(
            bytes, decoder: decoder, recorder: recorder, token: 302
        )
    }

    func testNilHasFailureTokenOutputIsRejectedWithoutConsumingInput() throws {
        let bytes = try fixture(named: "h264-yuv420p-one-frame.h264")
        let recorder = NativeVideoFFmpegFrameRecorder()
        let decoder = try makeNativeDecoder(threadCount: 1, recorder: recorder)
        defer { vp_ffmpeg_video_decoder_destroy(decoder) }
        var failureToken: Int64 = 99

        let invalidStatus = bytes.withUnsafeBytes { raw in
            vp_ffmpeg_video_decoder_push(
                decoder,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                raw.count,
                303,
                &failureToken,
                nil
            )
        }
        XCTAssertEqual(invalidStatus, -22)
        XCTAssertEqual(failureToken, 0)
        XCTAssertTrue(recorder.frames.isEmpty)

        try assertLegalFixtureIsStillConsumed(
            bytes, decoder: decoder, recorder: recorder, token: 304
        )
    }

    func testNilDecoderZerosBothFailureOutputsBeforeReturningInvalidArgument() {
        var failureToken: Int64 = 99
        var hasFailureToken: UInt8 = 99

        XCTAssertEqual(
            vp_ffmpeg_video_decoder_push(
                nil, nil, 0, 0, &failureToken, &hasFailureToken
            ),
            -22
        )
        XCTAssertEqual(failureToken, 0)
        XCTAssertEqual(hasFailureToken, 0)
    }

    func testLiveBridgeReportsHigh10AsUnsupportedWithDecodedToken() throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "h264-high10-one-frame.h264",
            withExtension: nil,
            subdirectory: "Video"
        ))
        let bytes = try Data(contentsOf: fixture)
        var decoder: OpaquePointer?
        let status = vp_ffmpeg_video_decoder_create(nil, 0, 1, { _, _ in
            XCTFail("High10 must not be delivered as YUV420P")
        }, nil, &decoder)
        XCTAssertEqual(status, 0)
        let owned = try XCTUnwrap(decoder)
        defer { vp_ffmpeg_video_decoder_destroy(owned) }

        var failureToken: Int64 = 0
        var hasFailureToken: UInt8 = 0
        var pushStatus = bytes.withUnsafeBytes { raw in
            vp_ffmpeg_video_decoder_push(
                owned,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                raw.count,
                41,
                &failureToken,
                &hasFailureToken
            )
        }
        if pushStatus == 0 {
            pushStatus = vp_ffmpeg_video_decoder_push(
                owned, nil, 0, 0, &failureToken, &hasFailureToken
            )
        }

        XCTAssertEqual(pushStatus, Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT))
        XCTAssertEqual(hasFailureToken, 1)
        XCTAssertEqual(failureToken, 41)

        XCTAssertEqual(
            vp_ffmpeg_video_decoder_push(owned, nil, 0, 0, nil, &hasFailureToken),
            -22
        )
    }

    // Field-coded H.264 is the one case with no hardware path, and the only one
    // worth paying software decoding for.
    func testOnlyFieldCodedH264PrefersFFmpeg() throws {
        XCTAssertTrue(RoutingVideoDecoder.prefersFFmpeg(for: try makeFormat(fieldCount: 2)))
        XCTAssertFalse(RoutingVideoDecoder.prefersFFmpeg(for: try makeFormat(fieldCount: 1)))
        XCTAssertFalse(RoutingVideoDecoder.prefersFFmpeg(for: try makeFormat(fieldCount: nil)))
    }

    func testSuccessfulPushCompletesSubmissionBeforeAnyFrameIsRequired() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.completion")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.completion.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        try decoder.decode(makeAccessUnit(id: 17), flags: [])
        queue.sync {}
        drain(executor)

        XCTAssertEqual(handle.tokens.count, 1)
        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 17, generation: generation),
        ])
    }

    func testFailedPushReportsFailureThenCompletesExactlyOnce() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        handle.pushResult = FFmpegVideoPushResult(status: -123, failureToken: nil)
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.failure")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.failure.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        try decoder.decode(makeAccessUnit(id: 19), flags: [])
        queue.sync {}
        drain(executor)

        XCTAssertEqual(events.events, [
            .submissionFailure(.badData(-123), generation: generation),
            .completed(accessUnitID: 19, generation: generation),
        ])
    }

    func testUnsupportedPushRetiresSessionBeforeQueuedUnitAndCompletesInOrder() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.unsupported")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.unsupported.submit")
        let events = FFmpegEventRecorder()
        let trace = FFmpegLockedStringTrace()
        handle.handleDestroy { trace.record("destroy") }
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { event in
                events.record(event)
                switch event {
                case .submissionFailure:
                    trace.record("failure")
                case let .submissionCompleted(accessUnitID, _, _):
                    trace.record("complete.\(accessUnitID)")
                case .frame, .recoverableFailure, .fatalFailure, .transitionCompleted:
                    break
                }
            },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue,
            submissionStartSink: { trace.record("begin.\($0)") }
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        handle.arrangeBlockedPush()
        try decoder.decode(makeAccessUnit(id: 101), flags: [])
        XCTAssertTrue(handle.waitUntilPushStarts(timeout: 2))
        let firstToken = try XCTUnwrap(handle.tokens.first)
        handle.pushResult = FFmpegVideoPushResult(
            status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
            failureToken: firstToken
        )
        try decoder.decode(makeAccessUnit(id: 102), flags: [])
        handle.releaseBlockedPush()
        queue.sync {}
        drain(executor)

        XCTAssertEqual(handle.tokens, [firstToken])
        XCTAssertEqual(handle.destroyCount, 1)
        XCTAssertEqual(events.events, [
            .submissionFailure(
                .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                generation: generation
            ),
            .completed(accessUnitID: 101, generation: generation),
            .completed(accessUnitID: 102, generation: generation),
        ])
        let traceValues = trace.values
        XCTAssertLessThan(
            try XCTUnwrap(traceValues.firstIndex(of: "destroy")),
            try XCTUnwrap(traceValues.firstIndex(of: "begin.102"))
        )
        XCTAssertEqual(traceValues.filter { !$0.hasPrefix("begin.") }, [
            "destroy",
            "failure",
            "complete.101",
            "complete.102",
        ])
    }

    func testFailureWithoutTokenRetiresEpochAndDropsLaterCallback() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        handle.pushResult = FFmpegVideoPushResult(
            status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
            failureToken: nil
        )
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.tokenless")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.tokenless.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        try decoder.decode(makeAccessUnit(id: 111), flags: [])
        queue.sync {}
        let failedToken = try XCTUnwrap(handle.tokens.first)
        deliverTestFrame(token: failedToken, to: captured.receiver)
        try decoder.decode(makeAccessUnit(id: 112), flags: [])
        queue.sync {}
        drain(executor)

        XCTAssertEqual(handle.tokens, [failedToken])
        XCTAssertEqual(handle.destroyCount, 1)
        XCTAssertEqual(events.events, [
            .submissionFailure(
                .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                generation: generation
            ),
            .completed(accessUnitID: 111, generation: generation),
            .completed(accessUnitID: 112, generation: generation),
        ])
    }

    func testSynchronousFrameBeforeUnsupportedResultKeepsExactTokenOwnership() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.sync-frame")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.sync-frame.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit { releaseExecutor.wait() }
        let releaseQueue = DispatchSemaphore(value: 0)
        queue.async { releaseQueue.wait() }
        handle.handlePush { token in
            let tokens = handle.tokens
            guard tokens.count == 2, token == tokens[1] else { return .success }
            deliverTestFrame(token: tokens[0], to: captured.receiver)
            return FFmpegVideoPushResult(
                status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                failureToken: tokens[1]
            )
        }
        try decoder.decode(makeAccessUnit(id: 121), flags: [])
        try decoder.decode(makeAccessUnit(id: 122), flags: [])
        releaseQueue.signal()
        queue.sync {}
        releaseExecutor.signal()
        drain(executor)

        let tokens = handle.tokens
        XCTAssertEqual(tokens.count, 2)
        XCTAssertEqual(Set(tokens).count, 2)
        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 121, generation: generation),
            .frame(accessUnitID: 121),
            .submissionFailure(
                .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                generation: generation
            ),
            .completed(accessUnitID: 122, generation: generation),
        ])

        deliverTestFrame(token: tokens[0], to: captured.receiver)
        deliverTestFrame(token: tokens[1], to: captured.receiver)
        drain(executor)
        XCTAssertEqual(events.events.filter {
            if case .frame = $0 { return true }
            return false
        }, [.frame(accessUnitID: 121)])
    }

    func testFailureWithoutTokenDoesNotPermitAlreadyClaimedFrame() throws {
        XCTAssertEqual(
            try eventsAfterOrdinaryFailure { _ in nil },
            ordinaryFailureEventsWithoutFrame
        )
    }

    func testFailureWithUnknownTokenDoesNotPermitAlreadyClaimedFrame() throws {
        XCTAssertEqual(
            try eventsAfterOrdinaryFailure { _ in 999_999 },
            ordinaryFailureEventsWithoutFrame
        )
    }

    func testFailureNamingAlreadyClaimedTokenPermitsOnlyItsExactFrame() throws {
        XCTAssertEqual(
            try eventsAfterOrdinaryFailure { $0[0] },
            [
                .completed(accessUnitID: 201, generation: generation),
                .frame(accessUnitID: 201),
                .submissionFailure(
                    .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                    generation: generation
                ),
                .completed(accessUnitID: 202, generation: generation),
            ]
        )
    }

    func testFailureNamingOldEpochTokenDoesNotPermitCurrentClaimedFrame() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.old-token")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.old-token.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let format = try makeFormat(fieldCount: 2)
        try configure(decoder, format: format, queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 160), flags: [])
        queue.sync {}
        drain(executor)
        let oldToken = try XCTUnwrap(handle.tokens.first)

        try configure(decoder, format: format, queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 161), flags: [])
        queue.sync {}
        drain(executor)

        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit { releaseExecutor.wait() }
        handle.handlePush { token in
            let tokens = handle.tokens
            guard tokens.count == 3, token == tokens[2] else { return .success }
            deliverTestFrame(token: tokens[1], to: captured.receiver)
            return FFmpegVideoPushResult(
                status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                failureToken: oldToken
            )
        }
        try decoder.decode(makeAccessUnit(id: 162), flags: [])
        queue.sync {}
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 160, generation: generation),
            .completed(accessUnitID: 161, generation: generation),
            .submissionFailure(
                .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                generation: generation
            ),
            .completed(accessUnitID: 162, generation: generation),
        ])
    }

    func testDrainFailureWithMatchingOldTokenFencesClaimedFrameAtTransition() throws {
        try assertDrainFailureFencesClaimedFrame { $0[1] }
    }

    func testDrainFailureWithoutTokenFencesClaimedFrameAtTransition() throws {
        try assertDrainFailureFencesClaimedFrame { _ in nil }
    }

    func testClaimedFrameIsCancelledBySameGenerationReconfigure() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.claim.configure")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.claim.configure.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let format = try makeFormat(fieldCount: 2)
        try configure(decoder, format: format, queue: queue, executor: executor)
        let oldReceiver = try XCTUnwrap(captured.receiver)
        try decoder.decode(makeAccessUnit(id: 141), flags: [])
        queue.sync {}
        drain(executor)

        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit { releaseExecutor.wait() }
        deliverTestFrame(token: try XCTUnwrap(handle.tokens.first), to: oldReceiver)
        enqueueConfigure(decoder, format: format, queue: queue)
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 141, generation: generation),
        ])
    }

    func testClaimedFrameIsCancelledByInvalidate() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.claim.invalidate")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.claim.invalidate.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)
        let oldReceiver = try XCTUnwrap(captured.receiver)
        try decoder.decode(makeAccessUnit(id: 142), flags: [])
        queue.sync {}
        drain(executor)

        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit { releaseExecutor.wait() }
        deliverTestFrame(token: try XCTUnwrap(handle.tokens.first), to: oldReceiver)
        enqueueInvalidate(decoder, queue: queue)
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 142, generation: generation),
        ])
    }

    func testReconfigureAfterNativeFailureCancelsPermittedClaimedFrame() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.permit.configure")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.permit.configure.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        let format = try makeFormat(fieldCount: 2)
        try configure(decoder, format: format, queue: queue, executor: executor)

        try decoder.decode(makeAccessUnit(id: 150), flags: [])
        queue.sync {}
        drain(executor)

        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit { releaseExecutor.wait() }
        handle.handlePush { token in
            let tokens = handle.tokens
            guard tokens.count == 2, token == tokens[1] else { return .success }
            deliverTestFrame(token: tokens[0], to: captured.receiver)
            return FFmpegVideoPushResult(
                status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                failureToken: tokens[1]
            )
        }
        try decoder.decode(makeAccessUnit(id: 151), flags: [])
        queue.sync {}
        enqueueConfigure(decoder, format: format, queue: queue)
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 150, generation: generation),
            .submissionFailure(
                .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                generation: generation
            ),
            .completed(accessUnitID: 151, generation: generation),
        ])
    }

    func testInvalidateAfterNativeFailureCancelsPermittedClaimedFrame() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.permit.invalidate")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.permit.invalidate.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        try decoder.decode(makeAccessUnit(id: 151), flags: [])
        queue.sync {}
        drain(executor)

        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit { releaseExecutor.wait() }
        handle.handlePush { token in
            let tokens = handle.tokens
            guard tokens.count == 2, token == tokens[1] else { return .success }
            deliverTestFrame(token: tokens[0], to: captured.receiver)
            return FFmpegVideoPushResult(
                status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                failureToken: tokens[1]
            )
        }
        try decoder.decode(makeAccessUnit(id: 152), flags: [])
        queue.sync {}
        enqueueInvalidate(decoder, queue: queue)
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 151, generation: generation),
            .submissionFailure(
                .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                generation: generation
            ),
            .completed(accessUnitID: 152, generation: generation),
        ])
    }

    func testPlanarChromaIsInterleavedIntoOneBiPlanarSurfaceAtHalfGeometry() throws {
        // Wide enough that the interleave runs its vector body and still leaves
        // a scalar tail: twenty chroma columns is one sixteen-wide block plus four.
        let width = 40
        let height = 8
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.submit")
        let frames = FFmpegFrameRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { frames.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )

        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)
        try decoder.decode(
            makeAccessUnit(id: 7),
            flags: VTDecodeFrameFlags()
        )
        queue.sync {}
        XCTAssertEqual(handle.tokens.count, 1)

        // Distinct ramps per plane, so an interleave that swapped or dropped one
        // cannot pass by accident. Strides deliberately exceed the width.
        let lumaStride = width + 5
        let chromaStride = width / 2 + 3
        var luma = [UInt8](repeating: 0, count: lumaStride * height)
        var chromaB = [UInt8](repeating: 0, count: chromaStride * (height / 2))
        var chromaR = [UInt8](repeating: 0, count: chromaStride * (height / 2))
        for row in 0..<height {
            for column in 0..<width {
                luma[row * lumaStride + column] = UInt8((row * width + column) % 251)
            }
        }
        for row in 0..<(height / 2) {
            for column in 0..<(width / 2) {
                chromaB[row * chromaStride + column] = UInt8(10 + row * 8 + column)
                chromaR[row * chromaStride + column] = UInt8(120 + row * 8 + column)
            }
        }

        let token = try XCTUnwrap(handle.tokens.first)
        luma.withUnsafeBufferPointer { lumaBuffer in
            chromaB.withUnsafeBufferPointer { chromaBBuffer in
                chromaR.withUnsafeBufferPointer { chromaRBuffer in
                    captured.receiver?(BorrowedFFmpegVideoFrame(
                        luma: lumaBuffer.baseAddress,
                        chromaB: chromaBBuffer.baseAddress,
                        chromaR: chromaRBuffer.baseAddress,
                        lumaStride: lumaStride,
                        chromaBStride: chromaStride,
                        chromaRStride: chromaStride,
                        width: width,
                        height: height,
                        token: token,
                        isInterlaced: true,
                        topFieldFirst: true,
                        range: .video,
                        abiVersion: VPFF_VIDEO_DECODER_ABI_VERSION,
                        structSize: UInt32(MemoryLayout<VPFFVideoFrame>.size)
                    ))
                }
            }
        }

        let decoded = try XCTUnwrap(frames.wait(timeout: 2))
        XCTAssertEqual(decoded.accessUnitID, 7)
        XCTAssertEqual(decoded.generation, generation)
        XCTAssertEqual(decoded.parserMetadata.isInterlaced, true)

        let output = decoded.pixelBuffer
        XCTAssertEqual(CVPixelBufferGetWidth(output), width)
        XCTAssertEqual(CVPixelBufferGetHeight(output), height)
        XCTAssertEqual(
            CVPixelBufferGetPixelFormatType(output),
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
        XCTAssertEqual(CVPixelBufferGetPlaneCount(output), 2)

        XCTAssertEqual(CVPixelBufferLockBaseAddress(output, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        let lumaOut = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(output, 0))
            .assumingMemoryBound(to: UInt8.self)
        let lumaOutStride = CVPixelBufferGetBytesPerRowOfPlane(output, 0)
        for row in 0..<height {
            for column in 0..<width {
                XCTAssertEqual(
                    lumaOut[row * lumaOutStride + column],
                    luma[row * lumaStride + column],
                    "luma \(row),\(column)"
                )
            }
        }

        let chromaOut = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(output, 1))
            .assumingMemoryBound(to: UInt8.self)
        let chromaOutStride = CVPixelBufferGetBytesPerRowOfPlane(output, 1)
        for row in 0..<(height / 2) {
            for column in 0..<(width / 2) {
                XCTAssertEqual(
                    chromaOut[row * chromaOutStride + column * 2],
                    chromaB[row * chromaStride + column],
                    "Cb \(row),\(column)"
                )
                XCTAssertEqual(
                    chromaOut[row * chromaOutStride + column * 2 + 1],
                    chromaR[row * chromaStride + column],
                    "Cr \(row),\(column)"
                )
            }
        }
    }

    // A frame whose token has no pending unit belongs to a torn-down session and
    // must not be published against whatever unit happens to be queued next.
    func testFrameForAnUnknownTokenIsDropped() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.stale")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.stale.submit")
        let frames = FFmpegFrameRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { frames.record($0) },
            api: FakeFFmpegVideoDecoderAPI(
                captured: captured,
                handle: FakeFFmpegVideoDecoderHandle()
            ),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        var pixels = [UInt8](repeating: 0, count: 16 * 8 * 2)
        pixels.withUnsafeMutableBufferPointer { buffer in
            captured.receiver?(BorrowedFFmpegVideoFrame(
                luma: UnsafePointer(buffer.baseAddress),
                chromaB: UnsafePointer(buffer.baseAddress),
                chromaR: UnsafePointer(buffer.baseAddress),
                lumaStride: 16,
                chromaBStride: 8,
                chromaRStride: 8,
                width: 16,
                height: 8,
                token: 999,
                isInterlaced: false,
                topFieldFirst: false,
                range: .video,
                abiVersion: VPFF_VIDEO_DECODER_ABI_VERSION,
                structSize: UInt32(MemoryLayout<VPFFVideoFrame>.size)
            ))
        }

        XCTAssertNil(frames.wait(timeout: 0.3))
    }
}
