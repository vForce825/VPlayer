// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import CryptoKit
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

struct NativeVideoFrameSnapshot: Equatable {
    let token: Int64
    let abiVersion: UInt32
    let structSize: UInt32
    let width: Int32
    let height: Int32
    let hasLuma: Bool
    let hasChromaB: Bool
    let hasChromaR: Bool
    let lumaStride: Int32
    let chromaBStride: Int32
    let chromaRStride: Int32
    let firstLuma: UInt8?
    let firstChromaB: UInt8?
    let firstChromaR: UInt8?
}

final class NativeVideoFFmpegFrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [NativeVideoFrameSnapshot] = []

    func record(_ frame: VPFFVideoFrame) {
        lock.withLock {
            storage.append(NativeVideoFrameSnapshot(
                token: frame.pts,
                abiVersion: frame.abi_version,
                structSize: frame.struct_size,
                width: frame.width,
                height: frame.height,
                hasLuma: frame.luma != nil,
                hasChromaB: frame.chroma_b != nil,
                hasChromaR: frame.chroma_r != nil,
                lumaStride: frame.luma_stride,
                chromaBStride: frame.chroma_b_stride,
                chromaRStride: frame.chroma_r_stride,
                firstLuma: frame.luma?.pointee,
                firstChromaB: frame.chroma_b?.pointee,
                firstChromaR: frame.chroma_r?.pointee
            ))
        }
    }

    var frames: [NativeVideoFrameSnapshot] { lock.withLock { storage } }
}

func recordNativeVideoFrame(
    context: UnsafeMutableRawPointer?,
    frame: UnsafePointer<VPFFVideoFrame>?
) {
    guard let context, let frame else { return }
    Unmanaged<NativeVideoFFmpegFrameRecorder>
        .fromOpaque(context)
        .takeUnretainedValue()
        .record(frame.pointee)
}

final class CapturedFFmpegVideoReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (@Sendable (BorrowedFFmpegVideoFrame) -> Void)?

    var receiver: (@Sendable (BorrowedFFmpegVideoFrame) -> Void)? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class FFmpegSurfaceAdmissionProbe: DecodedVideoSurfaceAdmitting, @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    private var cancellations = 0
    private var releases = 0

    func admitSurface(bytes _: Int) -> DecodedVideoFrameRetentionTail? { nil }

    func allocateAdmittedFFmpegSurface(
        width: Int, height: Int, range: VideoFormatMetadata.Range
    ) -> (pixelBuffer: CVPixelBuffer, tail: DecodedVideoFrameRetentionTail)? {
        lock.withLock { requests += 1 }
        let format = range == .full
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, format, [
            kCVPixelBufferIOSurfacePropertiesKey as CFString: [:],
            kCVPixelBufferMetalCompatibilityKey as CFString: true,
        ] as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        return (buffer, DecodedVideoFrameRetentionTail { [weak self] in
            self?.lock.withLock { self?.releases += 1 }
        })
    }

    func cancelSurfaceAdmission() { lock.withLock { cancellations += 1 } }
    var allocationRequests: Int { lock.withLock { requests } }
    var releaseCount: Int { lock.withLock { releases } }
}

final class FakeFFmpegVideoDecoderHandle: FFmpegVideoDecoderHandle, @unchecked Sendable {
    private let condition = NSCondition()
    private var pushedTokens: [Int64] = []
    private var storedPushResult = FFmpegVideoPushResult.success
    private var pushHook: (@Sendable (Int64) -> FFmpegVideoPushResult)?
    private var destroyHook: (@Sendable () -> Void)?
    private var blockNextPush = false
    private var blockedPushCanReturn = false
    private var pushInProgress = false
    private var destroyedWhilePushWasInProgress = false
    private var destructionCount = 0

    var pushResult: FFmpegVideoPushResult {
        get { condition.withLock { storedPushResult } }
        set { condition.withLock { storedPushResult = newValue } }
    }

    var tokens: [Int64] { condition.withLock { pushedTokens } }

    var destroyCount: Int { condition.withLock { destructionCount } }

    var hadConcurrentDestroy: Bool {
        condition.withLock { destroyedWhilePushWasInProgress }
    }

    func arrangeBlockedPush() {
        condition.withLock {
            blockNextPush = true
            blockedPushCanReturn = false
        }
    }

    func waitUntilPushStarts(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !pushInProgress {
            guard condition.wait(until: deadline) else { return false }
        }
        return true
    }

    func releaseBlockedPush() {
        condition.withLock {
            blockedPushCanReturn = true
            condition.broadcast()
        }
    }

    func handlePush(with hook: @escaping @Sendable (Int64) -> FFmpegVideoPushResult) {
        condition.withLock { pushHook = hook }
    }

    func handleDestroy(with hook: @escaping @Sendable () -> Void) {
        condition.withLock { destroyHook = hook }
    }

    func push(_ bytes: UnsafeRawBufferPointer, token: Int64) -> FFmpegVideoPushResult {
        condition.lock()
        pushedTokens.append(token)
        if blockNextPush {
            blockNextPush = false
            pushInProgress = true
            condition.broadcast()
            while !blockedPushCanReturn { condition.wait() }
            pushInProgress = false
        }
        let result = storedPushResult
        let hook = pushHook
        condition.unlock()
        return hook?(token) ?? result
    }

    func flush() {}
    func destroy() {
        let hook = condition.withLock {
            destructionCount += 1
            destroyedWhilePushWasInProgress =
                destroyedWhilePushWasInProgress || pushInProgress
            return destroyHook
        }
        hook?()
    }
}

struct FakeFFmpegVideoDecoderAPI: FFmpegVideoDecoderAPI {
    let captured: CapturedFFmpegVideoReceiver
    let handle: FakeFFmpegVideoDecoderHandle

    func create(
        extradata: Data,
        threadCount: Int32,
        receiver: @escaping @Sendable (BorrowedFFmpegVideoFrame) -> Void
    ) throws -> any FFmpegVideoDecoderHandle {
        captured.receiver = receiver
        return handle
    }
}

func deliverTestFrame(
    token: Int64,
    to receiver: (@Sendable (BorrowedFFmpegVideoFrame) -> Void)?,
    isInterlaced: Bool = true,
    topFieldFirst: Bool = true
) {
    var pixels = [UInt8](repeating: 0, count: 16 * 8 * 2)
    pixels.withUnsafeMutableBufferPointer { buffer in
        receiver?(BorrowedFFmpegVideoFrame(
            luma: UnsafePointer(buffer.baseAddress),
            chromaB: UnsafePointer(buffer.baseAddress),
            chromaR: UnsafePointer(buffer.baseAddress),
            lumaStride: 16,
            chromaBStride: 8,
            chromaRStride: 8,
            width: 16,
            height: 8,
            token: token,
            isInterlaced: isInterlaced,
            topFieldFirst: topFieldFirst,
            range: .video,
            abiVersion: VPFF_VIDEO_DECODER_ABI_VERSION,
            structSize: UInt32(MemoryLayout<VPFFVideoFrame>.size)
        ))
    }
}

protocol FFmpegVideoDecoderTestSupport {}

extension FFmpegVideoDecoderTestSupport where Self: XCTestCase {
    var generation: MediaGeneration { MediaGeneration(rawValue: 2) }

    var ordinaryFailureEventsWithoutFrame: [RecordedFFmpegDecoderEvent] {
        [
            .completed(accessUnitID: 201, generation: generation),
            .submissionFailure(
                .badData(kVTVideoDecoderUnsupportedDataFormatErr),
                generation: generation
            ),
            .completed(accessUnitID: 202, generation: generation),
        ]
    }

    func eventsAfterOrdinaryFailure(
        failureToken: @escaping @Sendable ([Int64]) -> Int64?
    ) throws -> [RecordedFFmpegDecoderEvent] {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.token-scope")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.token-scope.submit")
        let events = FFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 201), flags: [])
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
                failureToken: failureToken(tokens)
            )
        }
        try decoder.decode(makeAccessUnit(id: 202), flags: [])
        queue.sync {}
        releaseExecutor.signal()
        drain(executor)
        return events.events
    }

    func assertDrainFailureFencesClaimedFrame(
        failureToken: @escaping @Sendable ([Int64]) -> Int64?
    ) throws {
        let captured = CapturedFFmpegVideoReceiver()
        let handle = FakeFFmpegVideoDecoderHandle()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.ffmpeg.delayed-token")
        let queue = DispatchQueue(label: "org.vplayer.tests.ffmpeg.delayed-token.submit")
        let events = DetailedFFmpegEventRecorder()
        let decoder = FFmpegVideoDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: FakeFFmpegVideoDecoderAPI(captured: captured, handle: handle),
            submissionQueue: queue
        )
        try configure(decoder, format: makeFormat(fieldCount: 2), queue: queue, executor: executor)
        try decoder.decode(makeAccessUnit(id: 211), flags: [])
        try decoder.decode(makeAccessUnit(id: 212), flags: [])
        queue.sync {}
        drain(executor)
        let pendingTokens = handle.tokens
        XCTAssertEqual(pendingTokens.count, 2)

        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit { releaseExecutor.wait() }
        handle.handlePush { token in
            guard token == 0 else { return .success }
            deliverTestFrame(token: pendingTokens[0], to: captured.receiver)
            return FFmpegVideoPushResult(
                status: Int32(VPFF_VIDEO_DECODER_ERROR_UNSUPPORTED_OUTPUT),
                failureToken: failureToken(pendingTokens)
            )
        }
        let transitionToken = VideoDecoderTransitionToken()
        decoder.transition(.drainAndInvalidate(token: transitionToken))
        queue.sync {}
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(events.events.compactMap { event -> UInt64? in
            guard case let .completed(accessUnitID, _, _) = event else { return nil }
            return accessUnitID
        }, [211, 212])
        XCTAssertFalse(events.events.contains { event in
            if case .frame = event { return true }
            return false
        })
        XCTAssertFalse(events.events.contains { event in
            if case .submissionFailure = event { return true }
            return false
        })
        XCTAssertEqual(events.events.filter { event in
            guard case let .transition(token, _) = event else { return false }
            return token == transitionToken
        }, [
            .transition(
                token: transitionToken,
                outcome: .failed(.badData(kVTVideoDecoderUnsupportedDataFormatErr))
            ),
        ])
    }

    func fixture(named name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name,
            withExtension: nil,
            subdirectory: "Video"
        ))
        return try Data(contentsOf: url)
    }

    func makeNativeDecoder(
        threadCount: Int32,
        recorder: NativeVideoFFmpegFrameRecorder
    ) throws -> OpaquePointer {
        var decoder: OpaquePointer?
        let status = vp_ffmpeg_video_decoder_create(
            nil,
            0,
            threadCount,
            recordNativeVideoFrame,
            Unmanaged.passUnretained(recorder).toOpaque(),
            &decoder
        )
        XCTAssertEqual(status, 0)
        return try XCTUnwrap(decoder)
    }

    func assertLegalFixtureIsStillConsumed(
        _ bytes: Data,
        decoder: OpaquePointer,
        recorder: NativeVideoFFmpegFrameRecorder,
        token: Int64
    ) throws {
        var failureToken: Int64 = 99
        var hasFailureToken: UInt8 = 99
        let status = bytes.withUnsafeBytes { raw in
            vp_ffmpeg_video_decoder_push(
                decoder,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                raw.count,
                token,
                &failureToken,
                &hasFailureToken
            )
        }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(failureToken, 0)
        XCTAssertEqual(hasFailureToken, 0)
        XCTAssertEqual(
            vp_ffmpeg_video_decoder_push(
                decoder, nil, 0, 0, &failureToken, &hasFailureToken
            ),
            0
        )
        XCTAssertEqual(failureToken, 0)
        XCTAssertEqual(hasFailureToken, 0)
        XCTAssertEqual(recorder.frames.map(\.token), [token])
    }

    func makeAccessUnit(id: UInt64) -> CompressedVideoAccessUnit {
        var blockBuffer: CMBlockBuffer?
        _ = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: 8,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 8,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 25),
            presentationTimeStamp: CMTime(value: Int64(id), timescale: 25),
            decodeTimeStamp: .invalid
        )
        var size = 8
        _ = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: blockBuffer,
            formatDescription: nil,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuffer
        )
        return CompressedVideoAccessUnit(
            id: id,
            sampleBuffer: sampleBuffer!,
            generation: generation,
            isRandomAccess: true,
            parserMetadata: VideoParserMetadata(
                fieldOrder: nil,
                pictureStructure: .frame,
                isInterlaced: nil,
                repeatFirstField: false,
                topFieldFirst: nil,
                sourcePTS90k: nil
            )
        )
    }

    func drain(_ executor: PlaybackSerialExecutor) {
        let completed = expectation(description: "playback executor drained")
        executor.submit { completed.fulfill() }
        wait(for: [completed], timeout: 2)
    }

    func eventually(timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    func configure(
        _ decoder: FFmpegVideoDecoder,
        format: CMVideoFormatDescription,
        queue: DispatchQueue,
        executor: PlaybackSerialExecutor
    ) throws {
        enqueueConfigure(decoder, format: format, queue: queue)
        drain(executor)
    }

    func enqueueConfigure(
        _ decoder: FFmpegVideoDecoder,
        format: CMVideoFormatDescription,
        queue: DispatchQueue
    ) {
        decoder.transition(.configure(
            token: VideoDecoderTransitionToken(),
            format: format,
            generation: generation
        ))
        queue.sync {}
    }

    func invalidate(
        _ decoder: FFmpegVideoDecoder,
        queue: DispatchQueue,
        executor: PlaybackSerialExecutor
    ) {
        enqueueInvalidate(decoder, queue: queue)
        drain(executor)
    }

    func enqueueInvalidate(
        _ decoder: FFmpegVideoDecoder,
        queue: DispatchQueue
    ) {
        decoder.transition(.invalidate(token: VideoDecoderTransitionToken()))
        queue.sync {}
    }

    func makeFormat(
        fieldCount: Int?,
        codecType: CMVideoCodecType = kCMVideoCodecType_H264
    ) throws -> CMVideoFormatDescription {
        var extensions: [CFString: Any] = [
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        if let fieldCount {
            extensions[kCMFormatDescriptionExtension_FieldCount] = fieldCount as CFNumber
        }
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: nil,
            codecType: codecType,
            width: 16,
            height: 8,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &format
        )
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(format)
    }
}

enum RecordedFFmpegDecoderEvent: Equatable {
    case submissionFailure(VideoDecoderFailure, generation: MediaGeneration)
    case completed(accessUnitID: UInt64, generation: MediaGeneration)
    case frame(accessUnitID: UInt64)
}

enum DetailedFFmpegDecoderEvent: Sendable, Equatable {
    case transition(
        token: VideoDecoderTransitionToken,
        outcome: VideoDecoderTransitionOutcome
    )
    case frame(accessUnitID: UInt64, identity: VideoDecoderEventIdentity)
    case submissionFailure(VideoDecoderFailure, identity: VideoDecoderEventIdentity)
    case fatalFailure(VideoDecoderFailure, identity: VideoDecoderEventIdentity)
    case completed(
        accessUnitID: UInt64,
        identity: VideoDecoderEventIdentity,
        disposition: VideoDecoderSubmissionDisposition
    )
}

final class DetailedFFmpegEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DetailedFFmpegDecoderEvent] = []

    func record(_ event: VideoDecoderEvent) {
        let recorded: DetailedFFmpegDecoderEvent?
        switch event {
        case let .transitionCompleted(token, outcome):
            recorded = .transition(token: token, outcome: outcome)
        case let .frame(frame, identity):
            recorded = .frame(accessUnitID: frame.accessUnitID, identity: identity)
        case let .submissionFailure(_, failure, identity):
            recorded = .submissionFailure(failure, identity: identity)
        case let .fatalFailure(failure, identity):
            recorded = .fatalFailure(failure, identity: identity)
        case let .submissionCompleted(accessUnitID, identity, disposition):
            recorded = .completed(
                accessUnitID: accessUnitID,
                identity: identity,
                disposition: disposition
            )
        case .recoverableFailure:
            recorded = nil
        }
        guard let recorded else { return }
        lock.withLock { storage.append(recorded) }
    }

    var events: [DetailedFFmpegDecoderEvent] {
        lock.withLock { storage }
    }
}

final class FFmpegEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RecordedFFmpegDecoderEvent] = []

    func record(_ event: VideoDecoderEvent) {
        let recorded: RecordedFFmpegDecoderEvent?
        switch event {
        case let .submissionFailure(_, failure, identity):
            recorded = .submissionFailure(failure, generation: identity.generation)
        case let .submissionCompleted(accessUnitID, identity, _):
            recorded = .completed(accessUnitID: accessUnitID, generation: identity.generation)
        case let .frame(frame, _):
            recorded = .frame(accessUnitID: frame.accessUnitID)
        case .recoverableFailure, .fatalFailure, .transitionCompleted:
            recorded = nil
        }
        guard let recorded else { return }
        lock.withLock { storage.append(recorded) }
    }

    var events: [RecordedFFmpegDecoderEvent] {
        lock.withLock { storage }
    }
}

final class FFmpegLockedTestError: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    func store(_ error: Error) {
        lock.withLock { stored = error }
    }

    var error: Error? { lock.withLock { stored } }
}

final class FFmpegLockedStringTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func record(_ value: String) {
        lock.withLock { storage.append(value) }
    }

    var values: [String] { lock.withLock { storage } }
}

final class FFmpegFrameRecorder: @unchecked Sendable {
    private let lock = NSCondition()
    private var frames: [DecodedVideoFrame] = []

    func record(_ event: VideoDecoderEvent) {
        guard case let .frame(frame, _) = event else { return }
        lock.lock()
        frames.append(frame)
        lock.broadcast()
        lock.unlock()
    }

    func wait(timeout: TimeInterval) -> DecodedVideoFrame? {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while frames.isEmpty {
            guard lock.wait(until: deadline) else { return nil }
        }
        return frames.removeFirst()
    }
}
