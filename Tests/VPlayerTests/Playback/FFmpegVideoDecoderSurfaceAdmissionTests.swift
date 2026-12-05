// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import CryptoKit
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

final class FFmpegVideoDecoderSurfaceAdmissionTests: XCTestCase, FFmpegVideoDecoderTestSupport {
    func testDiscardedFramesReleaseTokensBeyondPendingCapacity() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.discard")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.discard.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(executor: executor, eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle), submissionQueue: queue)
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)
        handle.handlePush { token in
            captured.receiver?(BorrowedFFmpegVideoFrame(luma: nil, chromaB: nil, chromaR: nil,
                lumaStride: 0, chromaBStride: 0, chromaRStride: 0, width: 0, height: 0,
                token: token, isInterlaced: false, topFieldFirst: false, range: .unknown,
                abiVersion: VPFF_VIDEO_DECODER_ABI_VERSION,
                structSize: UInt32(MemoryLayout<VPFFVideoFrame>.size), discarded: true))
            return .success
        }
        for index in 1...200 {
            try decoder.decode(makeAccessUnit(id: UInt64(index)), flags: [])
            queue.sync {}
            drain(executor)
        }
        XCTAssertEqual(handle.tokens.count, 200)
        let pendingCount = events.events.filter {
            if case .completed(_, _, .acceptedPending) = $0 { return true }; return false
        }.count
        XCTAssertGreaterThan(pendingCount, 0)
        XCTAssertLessThanOrEqual(pendingCount, 48, "预读宽限必须有界，后续无输出仍交给恢复预算")
        XCTAssertTrue(events.events.contains {
            if case .completed(_, _, .noFrame) = $0 { return true }; return false
        })
        XCTAssertEqual(handle.destroyCount, 0, "跳过坏帧不应积累到 64 个 token 后重建")
        handle.handlePush { token in
            deliverTestFrame(token: token, to: captured.receiver)
            return .success
        }
        try decoder.decode(makeAccessUnit(id: 201), flags: [])
        queue.sync {}
        drain(executor)
        XCTAssertTrue(events.events.contains { if case .frame(accessUnitID: 201, identity: _) = $0 { return true }; return false })
    }

    func testSoftwareDecodeCarriesPixelAspectRatio() throws {
        let ratio = [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 16,
                     kCVImageBufferPixelAspectRatioVerticalSpacingKey: 15] as CFDictionary
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264, width: 720, height: 576,
            extensions: [kCVImageBufferPixelAspectRatioKey: ratio] as CFDictionary,
            formatDescriptionOut: &format), noErr)
        let attachments = FFmpegVideoDecoder.colorAttachments(from: try XCTUnwrap(format))
        let carried = try XCTUnwrap(attachments[kCVImageBufferPixelAspectRatioKey] as? [String: Int])
        XCTAssertEqual(carried[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String], 16)
        XCTAssertEqual(carried[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String], 15)
    }

    func testProgressiveDecoderFrameDoesNotInventBottomFieldOrder() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.progressive")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.progressive.submit")
        let frames = FFmpegFrameRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { frames.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )

        try configure(decoder, format: makeFormat(fieldCount: 1), queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 1), flags: [])
        queue.sync {}
        deliverTestFrame(
            token: try XCTUnwrap(handle.tokens.first),
            to: captured.receiver,
            isInterlaced: false,
            topFieldFirst: false
        )

        let decoded = try XCTUnwrap(frames.wait(timeout: 2))
        XCTAssertEqual(decoded.parserMetadata.isInterlaced, false)
        XCTAssertNil(decoded.parserMetadata.topFieldFirst)
    }

    func testHLSSurfaceProviderAllocatesBeforeFFmpegCopyAndTailReleasesWithLastFrame() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.hls-surface")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.hls-surface.submit")
        let frames = FFmpegFrameRecorder()
        let provider = FFmpegSurfaceAdmissionProbe()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { frames.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue,
            surfaceAdmission: provider
        )
        try configure(decoder, format: makeFormat(fieldCount: 1), queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 91), flags: [])
        queue.sync {}
        deliverTestFrame(token: try XCTUnwrap(handle.tokens.first), to: captured.receiver,
                         isInterlaced: false, topFieldFirst: false)
        var frame: DecodedVideoFrame? = try XCTUnwrap(frames.wait(timeout: 2))
        XCTAssertNotNil(frame?.retentionTail)
        XCTAssertEqual(provider.allocationRequests, 1)
        XCTAssertEqual(provider.releaseCount, 0)
        frame = nil
        XCTAssertEqual(provider.releaseCount, 1)
    }

    func testHLSPermanentSurfaceAdmissionRejectionEmitsFatalForCurrentSession() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.hls-surface-permanent")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.hls-surface-permanent.submit")
        let events = DetailedFFmpegEventRecorder()
        let provider = HLSDecodedSurfaceAdmission(
            admission: HLSDataPlaneAdmission(capacity: 1, maximumBytes: 1)
        )
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue,
            surfaceAdmission: provider
        )
        try configure(decoder, format: makeFormat(fieldCount: 1), queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 92), flags: [])
        queue.sync {}
        deliverTestFrame(token: try XCTUnwrap(handle.tokens.first), to: captured.receiver,
                         isInterlaced: false, topFieldFirst: false)
        drain(executor)

        XCTAssertTrue(events.events.contains { event in
            guard case let .fatalFailure(failure, identity) = event else { return false }
            return failure == .malfunction(kCVReturnError)
                && identity.generation == generation
        })
    }

    func testRetiredHLSScopeLatePermanentFailureDoesNotFailReplacementSession() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.hls-surface-retired")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.hls-surface-retired.submit")
        let events = DetailedFFmpegEventRecorder()
        let provider = DeferredPermanentSurfaceAdmission()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue,
            surfaceAdmission: provider
        )
        try configure(decoder, format: makeFormat(fieldCount: 1), queue: queue, executor: executor)
        // 同 generation 的真实 session replacement 仍生成新 identity；旧 scope 已退休。
        try configure(decoder, format: makeFormat(fieldCount: 1), queue: queue, executor: executor)
        provider.reportLatePermanentFailure(scope: 0)
        drain(executor)

        XCTAssertFalse(events.events.contains { event in
            if case .fatalFailure = event { return true }
            return false
        }, "旧 FFmpeg scope 的迟到永久失败不得击穿后继 identity")
    }

    func testSixtyFifthPendingUnitRetiresSessionWithoutNativePush() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.capacity")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.capacity.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        let releaseQueue = DispatchSemaphore(value: 0)
        queue.async { releaseQueue.wait() }
        for id in UInt64(1)...65 {
            try decoder.decode(makeAccessUnit(id: id), flags: [])
        }
        releaseQueue.signal()
        queue.sync {}
        drain(executor)

        XCTAssertTrue(handle.tokens.isEmpty)
        XCTAssertEqual(handle.destroyCount, 1)
        let failures = events.events.filter {
            if case .submissionFailure = $0 { return true }
            return false
        }
        let capacityFailure = RecordedFFmpegDecoderEvent.submissionFailure(
            .backpressureTimeout,
            generation: generation
        )
        XCTAssertEqual(failures, [capacityFailure])
        let completionIDs = events.events.compactMap { event -> UInt64? in
            guard case let .completed(accessUnitID, _) = event else { return nil }
            return accessUnitID
        }
        XCTAssertEqual(completionIDs.count, 65)
        XCTAssertEqual(Set(completionIDs), Set(UInt64(1)...65))
        XCTAssertLessThan(
            try XCTUnwrap(events.events.firstIndex(of: capacityFailure)),
            try XCTUnwrap(events.events.firstIndex(of: .completed(
                accessUnitID: 65,
                generation: generation
            )))
        )

        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 66), flags: [])
        queue.sync {}
        drain(executor)

        XCTAssertEqual(handle.tokens, [65])
        XCTAssertEqual(events.events.filter {
            $0 == .completed(accessUnitID: 66, generation: generation)
        }, [
            .completed(accessUnitID: 66, generation: generation),
        ])
    }

    func testCapacityRetirementFencesAClaimedFrameFromTheRetiredEpoch() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.capacity-fence")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.capacity-fence.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)

        let claimedID = UInt64(301)
        try decoder.decode(makeAccessUnit(id: claimedID), flags: [])
        queue.sync {}
        drain(executor)
        let claimedToken = try XCTUnwrap(handle.tokens.first)

        let releaseExecutor = DispatchSemaphore(value: 0)
        let releaseQueue = DispatchSemaphore(value: 0)
        defer {
            releaseQueue.signal()
            releaseExecutor.signal()
        }
        executor.submit { releaseExecutor.wait() }
        deliverTestFrame(token: claimedToken, to: captured.receiver)

        queue.async { releaseQueue.wait() }
        let acceptedIDs = Array(UInt64(302)...365)
        for id in acceptedIDs {
            try decoder.decode(makeAccessUnit(id: id), flags: [])
        }
        let triggerID = UInt64(366)
        try decoder.decode(makeAccessUnit(id: triggerID), flags: [])

        releaseQueue.signal()
        queue.sync {}
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(handle.tokens, [claimedToken])
        XCTAssertEqual(handle.destroyCount, 1)
        XCTAssertFalse(events.events.contains(.frame(accessUnitID: claimedID)))

        let capacityFailure = RecordedFFmpegDecoderEvent.submissionFailure(
            .backpressureTimeout,
            generation: generation
        )
        let failures = events.events.filter {
            if case .submissionFailure = $0 { return true }
            return false
        }
        XCTAssertEqual(failures, [capacityFailure])

        let completionIDs = events.events.compactMap { event -> UInt64? in
            guard case let .completed(accessUnitID, _) = event else { return nil }
            return accessUnitID
        }
        let expectedCompletionIDs = [claimedID] + acceptedIDs + [triggerID]
        XCTAssertEqual(completionIDs.count, expectedCompletionIDs.count)
        XCTAssertEqual(Set(completionIDs), Set(expectedCompletionIDs))
        XCTAssertLessThan(
            try XCTUnwrap(events.events.firstIndex(of: capacityFailure)),
            try XCTUnwrap(events.events.firstIndex(of: .completed(
                accessUnitID: triggerID,
                generation: generation
            )))
        )
    }

    func testQueuedUnitFromReplacedSameGenerationSessionOnlyCompletes() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.session-epoch")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.session-epoch.submit")
        let events = FFmpegEventRecorder()
        let transitioned = DispatchSemaphore(value: 0)
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue,
            sessionTransitionSink: { _ in transitioned.signal() }
        )
        let format = try makeFormat(fieldCount: 2)
        try configure(decoder, format: format, queue: queue, executor: executor)
        XCTAssertEqual(transitioned.wait(timeout: .now()), .success)

        let releaseQueue = DispatchSemaphore(value: 0)
        queue.async { releaseQueue.wait() }
        try decoder.decode(makeAccessUnit(id: 23), flags: [])

        // Replacing the decoder without advancing the media generation still
        // starts a new reference chain. The queued old unit must not enter it.
        let replacementToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: replacementToken,
            format: format,
            generation: generation
        ))
        XCTAssertEqual(transitioned.wait(timeout: .now() + 2), .success)
        releaseQueue.signal()
        queue.sync {}
        drain(executor)

        XCTAssertTrue(handle.tokens.isEmpty)
        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 23, generation: generation),
        ])
    }

    func testUnsupportedReconfigureDestroysPreviousSessionAndLeavesNoActiveHandle() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.unsupported-reconfigure")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.unsupported-reconfigure.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(
            decoder,
            format: makeFormat(fieldCount: 2),
            queue: queue,
            executor: executor
        )
        let token = VideoDecoderTransitionToken()

        decoder.transition(.configure(
            token: token,
            format: try makeFormat(
                fieldCount: 2,
                codecType: kCMVideoCodecType_HEVC
            ),
            generation: generation
        ))
        queue.sync {}
        drain(executor)

        XCTAssertEqual(handle.destroyCount, 1)
        XCTAssertTrue(events.events.contains(.transition(
            token: token,
            outcome: .failed(.sessionCreate(kVTVideoDecoderUnsupportedDataFormatErr))
        )))
        XCTAssertThrowsError(try decoder.decode(makeAccessUnit(id: 24), flags: [])) { error in
            XCTAssertEqual(error as? VideoDecoderFailure, .sessionCreate(kVTInvalidSessionErr))
        }

        invalidate(decoder, queue: queue, executor: executor)
        XCTAssertEqual(handle.destroyCount, 1, "failed configure must not leave an active handle")
    }

    func testSessionReplacementSerializesDestroyAfterInProgressPush() throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.serial-teardown")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.serial-teardown.submit")
        let events = FFmpegEventRecorder()
        let transitioned = DispatchSemaphore(value: 0)
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue,
            sessionTransitionSink: { _ in transitioned.signal() }
        )
        let format = try makeFormat(fieldCount: 2)
        try configure(decoder, format: format, queue: queue, executor: executor)
        XCTAssertEqual(transitioned.wait(timeout: .now()), .success)

        handle.arrangeBlockedPush()
        try decoder.decode(makeAccessUnit(id: 31), flags: [])
        XCTAssertTrue(handle.waitUntilPushStarts(timeout: 2))

        decoder.transition(.configure(
            token: VideoDecoderTransitionToken(),
            format: format,
            generation: generation
        ))
        XCTAssertEqual(transitioned.wait(timeout: .now() + 2), .success)

        // The epoch changes immediately, but teardown stays behind the active
        // push on the submission queue.
        XCTAssertFalse(handle.hadConcurrentDestroy)

        handle.releaseBlockedPush()
        queue.sync {}
        drain(executor)

        XCTAssertFalse(handle.hadConcurrentDestroy)
        XCTAssertEqual(events.events, [
            .completed(accessUnitID: 31, generation: generation),
        ])
    }

    func testRoutingDecoderRejectsDecodeWhenNoRouteIsConfigured() throws {
        let decoder = RoutingVideoDecoder(
            videoToolbox: FakeVideoDecoder(),
            ffmpeg: FakeVideoDecoder(),
            eventSink: { _ in }
        )

        XCTAssertThrowsError(try decoder.decode(makeAccessUnit(id: 29), flags: [])) { error in
            XCTAssertEqual(
                error as? VideoDecoderFailure,
                .sessionCreate(kVTInvalidSessionErr)
            )
        }
    }

    func testRoutingInvalidateCancelsOldRealScopeButNewRouteUsesSharedProvider() throws {
        let provider = HLSDecodedSurfaceAdmission(
            admission: HLSDataPlaneAdmission(capacity: 1, maximumBytes: 1_000_000)
        )
        let heldScope = provider.makeSurfaceSessionScope()
        var heldTail: DecodedVideoFrameRetentionTail? = try XCTUnwrap(heldScope.admitSurface(bytes: 1))
        XCTAssertNotNil(heldTail)
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.routing.scope.executor")
        let vtQueue = DispatchQueue(label: "org.vplayer.tests.routing.scope.vt")
        let ffQueue = DispatchQueue(label: "org.vplayer.tests.routing.scope.ff")
        let vtAPI = FakeVideoToolboxAPI()
        let captured = CapturedFFmpegVideoReceiver()
        let ffHandle = FakeFFmpegVideoDecoderHandle()
        let frames = FFmpegFrameRecorder()
        let events = DetailedFFmpegEventRecorder()
        let relay = RoutingVideoDecoderChildRelay()
        let vt = VideoToolboxDecoder(
            executor: executor,
            eventSink: { relay.receive($0, from: .videoToolbox) },
            api: vtAPI,
            maximumInFlightDecodeCount: 8,
            inFlightWaitInterval: 0.25,
            tuning: .default,
            submissionQueue: vtQueue,
            surfaceAdmission: provider
        )
        let ff = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { relay.receive($0, from: .ffmpeg) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: ffHandle),
            submissionQueue: ffQueue,
            surfaceAdmission: provider
        )
        let routing = RoutingVideoDecoder(videoToolbox: vt, ffmpeg: ff, eventSink: {
            frames.record($0)
            events.record($0)
        })
        relay.install(routing)

        let vtToken = VideoDecoderTransitionToken()
        routing.transition(.configure(token: vtToken, format: try makeFormat(fieldCount: 1), generation: generation))
        vtQueue.sync {}; drain(executor)
        try routing.decode(makeAccessUnit(id: 701), flags: [])
        vtQueue.sync {}
        let oldCallbackReturned = expectation(description: "old VT scope cancelled by routing invalidate")
        vtAPI.deliver(index: 0, output: VTDecodeOutput(
            status: noErr, infoFlags: [], imageBuffer: try VideoTestFactories.pixelBuffer(
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ), presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 25)
        ), on: vtQueue)
        XCTAssertTrue(eventually { provider.waitingScopeCount == 1 },
                      "切路前旧 VT callback 必须已在实际 scope admission 等待")

        let ffToken = VideoDecoderTransitionToken()
        routing.transition(.configure(token: ffToken, format: try makeFormat(fieldCount: 2), generation: generation))
        vtQueue.async { oldCallbackReturned.fulfill() }
        wait(for: [oldCallbackReturned], timeout: 2)
        vtQueue.sync {}; ffQueue.sync {}; drain(executor)
        XCTAssertNil(frames.wait(timeout: 0.05), "old route frame must not revive after invalidate")

        heldTail = nil
        try routing.decode(makeAccessUnit(id: 702), flags: [])
        ffQueue.sync {}
        deliverTestFrame(token: try XCTUnwrap(ffHandle.tokens.last), to: captured.receiver,
                         isInterlaced: false, topFieldFirst: false)
        XCTAssertEqual(try XCTUnwrap(frames.wait(timeout: 2)).accessUnitID, 702)

        let ffHeldScope = provider.makeSurfaceSessionScope()
        var ffHeldTail: DecodedVideoFrameRetentionTail? = try XCTUnwrap(ffHeldScope.admitSurface(bytes: 1))
        XCTAssertNotNil(ffHeldTail)
        try routing.decode(makeAccessUnit(id: 703), flags: [])
        ffQueue.sync {}
        let ffCallbackQueue = DispatchQueue(label: "org.vplayer.tests.routing.scope.ff.callback")
        deliverTestFrame(token: try XCTUnwrap(ffHandle.tokens.last), to: { frame in
            ffCallbackQueue.async { captured.receiver?(frame) }
        }, isInterlaced: false, topFieldFirst: false)
        XCTAssertTrue(eventually { provider.waitingScopeCount == 1 },
                      "FFmpeg callback 必须先在当前 route scope admission 等待")
        let invalidateToken = VideoDecoderTransitionToken()
        routing.transition(.invalidate(token: invalidateToken))
        let ffCallbackReturned = expectation(description: "blocked FFmpeg callback cancelled by invalidate")
        ffCallbackQueue.async { ffCallbackReturned.fulfill() }
        wait(for: [ffCallbackReturned], timeout: 2)
        ffQueue.sync {}; drain(executor)
        XCTAssertNil(frames.wait(timeout: 0.05), "已取消 FFmpeg scope 的旧 frame 不得发布")
        XCTAssertFalse(events.events.contains { event in
            if case .fatalFailure = event { return true }
            return false
        }, "VT 与 FFmpeg 的实际取消 callback 都只能取消，不能伪报 fatal")
        ffHeldTail = nil
    }

    func testRoutingChildRelayActivatesSelectedRouteWithoutManualReceive() throws {
        let childRelay = RoutingVideoDecoderChildRelay()
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let events = DetailedFFmpegEventRecorder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            eventSink: { events.record($0) }
        )
        childRelay.install(decoder)
        videoToolbox.setTransitionEventSink(automaticallyCompletes: false) {
            childRelay.receive($0, from: .videoToolbox)
        }
        ffmpeg.setTransitionEventSink(automaticallyCompletes: false) {
            childRelay.receive($0, from: .ffmpeg)
        }

        let token = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: token,
            format: try makeFormat(fieldCount: 1),
            generation: generation
        ))
        videoToolbox.completeTransition(token: token, outcome: .completed)
        try decoder.decode(makeAccessUnit(id: 30), flags: [])

        XCTAssertEqual(videoToolbox.decodedAccessUnitIDs(generation: generation), [30])
        XCTAssertEqual(events.events, [
            .transition(token: token, outcome: .completed),
        ])
    }

    func testRoutingInitialRouteKeepsKnownInterlacedHLSOffVideoToolboxFromFirstFrame()
        throws {
        let childRelay = RoutingVideoDecoderChildRelay()
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            initialRoute: .ffmpeg,
            eventSink: { _ in }
        )
        childRelay.install(decoder)
        ffmpeg.setTransitionEventSink(automaticallyCompletes: false) {
            childRelay.receive($0, from: .ffmpeg)
        }

        let token = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: token,
            // 容器 format 尚未携带 FieldCount 时，HLS probe 的既有结论仍须生效。
            format: try makeFormat(fieldCount: nil),
            generation: generation
        ))
        XCTAssertTrue(videoToolbox.snapshot().isEmpty)
        XCTAssertEqual(ffmpeg.snapshot(), [.transitionConfigure(token, generation)])

        ffmpeg.completeTransition(token: token, outcome: .completed)
        try decoder.decode(makeAccessUnit(id: 31), flags: [])
        XCTAssertEqual(ffmpeg.decodedAccessUnitIDs(generation: generation), [31])
        XCTAssertTrue(videoToolbox.decodedAccessUnitIDs(generation: generation).isEmpty)
    }

    func testRoutingRouteRemainsInactiveUntilMatchingChildTransitionCompletes() throws {
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let events = DetailedFFmpegEventRecorder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            eventSink: { events.record($0) }
        )
        let token = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: token,
            format: try makeFormat(fieldCount: 1),
            generation: generation
        ))

        XCTAssertEqual(videoToolbox.snapshot(), [
            .transitionConfigure(token, generation),
        ])
        XCTAssertThrowsError(try decoder.decode(makeAccessUnit(id: 30), flags: []))
        XCTAssertTrue(events.events.isEmpty)

        decoder.receive(
            .transitionCompleted(token: token, outcome: .completed),
            from: .videoToolbox
        )

        XCTAssertNoThrow(try decoder.decode(makeAccessUnit(id: 30), flags: []))
        XCTAssertEqual(events.events, [
            .transition(token: token, outcome: .completed),
        ])
    }

    func testRoutingNaturalDrainCompletionFromSupersededSessionCannotConfirmReplacement() throws {
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let events = DetailedFFmpegEventRecorder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            eventSink: { events.record($0) }
        )
        let firstToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: firstToken,
            format: try makeFormat(fieldCount: 1),
            generation: generation
        ))
        decoder.receive(
            .transitionCompleted(token: firstToken, outcome: .completed),
            from: .videoToolbox
        )

        let drainToken = VideoDecoderTransitionToken()
        decoder.transition(.drain(token: drainToken))

        let replacementToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: replacementToken,
            format: try makeFormat(fieldCount: 1),
            generation: generation
        ))
        decoder.receive(
            .transitionCompleted(token: replacementToken, outcome: .completed),
            from: .videoToolbox
        )
        decoder.receive(
            .transitionCompleted(token: drainToken, outcome: .completed),
            from: .videoToolbox
        )

        XCTAssertEqual(events.events, [
            .transition(token: firstToken, outcome: .completed),
            .transition(token: replacementToken, outcome: .completed),
        ])
        XCTAssertNoThrow(try decoder.decode(makeAccessUnit(id: 91), flags: []))
    }

    func testRoutingRejectsSecondNaturalDrainWhileFirstStillOwnsTheRoute() throws {
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let events = DetailedFFmpegEventRecorder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            eventSink: { events.record($0) }
        )
        let configurationToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: configurationToken,
            format: try makeFormat(fieldCount: 1),
            generation: generation
        ))
        decoder.receive(
            .transitionCompleted(token: configurationToken, outcome: .completed),
            from: .videoToolbox
        )

        let firstDrainToken = VideoDecoderTransitionToken()
        let secondDrainToken = VideoDecoderTransitionToken()
        decoder.transition(.drain(token: firstDrainToken))
        decoder.transition(.drain(token: secondDrainToken))
        decoder.receive(
            .transitionCompleted(token: firstDrainToken, outcome: .completed),
            from: .videoToolbox
        )

        XCTAssertEqual(videoToolbox.snapshot().filter {
            if case .transitionDrain = $0 { return true }
            return false
        }.count, 1)
        XCTAssertEqual(events.events, [
            .transition(token: configurationToken, outcome: .completed),
            .transition(
                token: secondDrainToken,
                outcome: .failed(.malfunction(kVTInvalidSessionErr))
            ),
            .transition(token: firstDrainToken, outcome: .completed),
        ])
    }

    func testRoutingSameGenerationOldRouteDropsMediaButCancelsAcceptedCompletion() throws {
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let events = DetailedFFmpegEventRecorder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            eventSink: { events.record($0) }
        )
        let videoToolboxToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: videoToolboxToken,
            format: try makeFormat(fieldCount: 1),
            generation: generation
        ))
        decoder.receive(
            .transitionCompleted(token: videoToolboxToken, outcome: .completed),
            from: .videoToolbox
        )

        let ffmpegToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: ffmpegToken,
            format: try makeFormat(fieldCount: 2),
            generation: generation
        ))
        let oldIdentity = VideoDecoderEventIdentity(
            generation: generation,
            transitionToken: videoToolboxToken
        )
        let oldFrame = VideoTestFactories.decodedFrame(
            id: 31,
            pixelBuffer: try VideoTestFactories.pixelBuffer(
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ),
            presentationTimeStamp: CMTime(value: 31, timescale: 25),
            duration: CMTime(value: 1, timescale: 25),
            generation: generation,
            parserMetadata: makeAccessUnit(id: 31).parserMetadata
        )
        decoder.receive(.frame(oldFrame, identity: oldIdentity), from: .videoToolbox)
        decoder.receive(
            .submissionFailure(
                accessUnitID: 31,
                failure: .badData(-31),
                identity: oldIdentity
            ),
            from: .videoToolbox
        )
        decoder.receive(
            .submissionCompleted(
                accessUnitID: 31,
                identity: oldIdentity,
                disposition: .noFrame
            ),
            from: .videoToolbox
        )

        XCTAssertThrowsError(try decoder.decode(makeAccessUnit(id: 32), flags: []))
        decoder.receive(
            .transitionCompleted(token: ffmpegToken, outcome: .completed),
            from: .ffmpeg
        )
        XCTAssertNoThrow(try decoder.decode(makeAccessUnit(id: 32), flags: []))

        XCTAssertEqual(events.events, [
            .transition(token: videoToolboxToken, outcome: .completed),
            .completed(accessUnitID: 31, identity: oldIdentity, disposition: .cancelled),
            .transition(token: ffmpegToken, outcome: .completed),
        ])
        XCTAssertEqual(ffmpeg.snapshot().first, .transitionConfigure(ffmpegToken, generation))
    }

    func testRoutingSelectsFFmpegForFirstInterlacedRandomAccess() throws {
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            eventSink: { _ in }
        )
        let format = try makeFormat(fieldCount: 1)
        let base = makeAccessUnit(id: 39)
        let firstRandomAccess = CompressedVideoAccessUnit(
            id: base.id,
            sampleBuffer: base.sampleBuffer,
            generation: base.generation,
            isRandomAccess: true,
            parserMetadata: VideoParserMetadata(
                fieldOrder: .tt,
                pictureStructure: .frame,
                isInterlaced: true,
                repeatFirstField: false,
                topFieldFirst: true,
                sourcePTS90k: nil
            )
        )

        decoder.prepareConfiguration(for: firstRandomAccess, format: format)
        let token = VideoDecoderTransitionToken()
        decoder.transition(.configure(token: token, format: format, generation: generation))

        XCTAssertEqual(ffmpeg.snapshot().first, .transitionConfigure(token, generation))
        XCTAssertTrue(videoToolbox.snapshot().isEmpty)
    }

    func testRoutingParserRequiresFFmpegTransitionOnlyAtInterlacedRandomAccess() throws {
        let videoToolbox = FakeVideoDecoder()
        let ffmpeg = FakeVideoDecoder()
        let decoder = RoutingVideoDecoder(
            videoToolbox: videoToolbox,
            ffmpeg: ffmpeg,
            eventSink: { _ in }
        )
        let format = try makeFormat(fieldCount: 1)
        let initialToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: initialToken,
            format: format,
            generation: generation
        ))
        decoder.receive(
            .transitionCompleted(token: initialToken, outcome: .completed),
            from: .videoToolbox
        )

        func accessUnit(
            id: UInt64,
            randomAccess: Bool,
            interlaced: Bool
        ) -> CompressedVideoAccessUnit {
            let base = makeAccessUnit(id: id)
            return CompressedVideoAccessUnit(
                id: id,
                sampleBuffer: base.sampleBuffer,
                generation: base.generation,
                isRandomAccess: randomAccess,
                parserMetadata: VideoParserMetadata(
                    fieldOrder: interlaced ? .tt : .progressive,
                    pictureStructure: .frame,
                    isInterlaced: interlaced,
                    repeatFirstField: false,
                    topFieldFirst: interlaced ? true : nil,
                    sourcePTS90k: nil
                )
            )
        }

        XCTAssertNil(decoder.transitionRequirement(for: accessUnit(
            id: 40,
            randomAccess: false,
            interlaced: true
        )))
        XCTAssertNil(decoder.transitionRequirement(for: accessUnit(
            id: 41,
            randomAccess: true,
            interlaced: false
        )))

        let triggeringRandomAccess = accessUnit(
            id: 42,
            randomAccess: true,
            interlaced: true
        )
        XCTAssertEqual(
            decoder.transitionRequirement(for: triggeringRandomAccess),
            .reconfigure
        )
        let ffmpegToken = VideoDecoderTransitionToken()
        decoder.transition(.configure(
            token: ffmpegToken,
            format: format,
            generation: generation
        ))

        XCTAssertEqual(ffmpeg.snapshot().first, .transitionConfigure(ffmpegToken, generation))
        XCTAssertThrowsError(try decoder.decode(triggeringRandomAccess, flags: []))

        decoder.receive(
            .transitionCompleted(token: ffmpegToken, outcome: .completed),
            from: .ffmpeg
        )
        XCTAssertNoThrow(try decoder.decode(triggeringRandomAccess, flags: []))
        XCTAssertEqual(ffmpeg.snapshot().filter { operation in
            guard case let .decode(id, decodedGeneration, _) = operation else {
                return false
            }
            return id == triggeringRandomAccess.id && decodedGeneration == generation
        }.count, 1)
    }
}
