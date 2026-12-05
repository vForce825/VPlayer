// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

protocol VideoCoordinatorTestSupport {}

extension VideoCoordinatorTestSupport where Self: XCTestCase {
    func startMetalAttempt(
        _ harness: CoordinatorHarness,
        generation: MediaGeneration,
        randomAccessUnitID: UInt64,
        firstFrameID: UInt64
    ) throws {
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: randomAccessUnitID,
            generation: generation,
            randomAccess: true
        )))
        for offset in UInt64(0)..<5 {
            let id = firstFrameID + offset
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: interlacedParser(
                    parity: .top,
                    sourcePTS90k: id * 3_600
                )
            )))
        }
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertEqual(harness.coordinator.requiredVideoFrameCount, 2)
        XCTAssertGreaterThan(harness.yadif.pendingCompletionCount(for: generation), 0)
    }

    func decoderInvalidationCount(
        _ operations: [RecordingCoordinatorDecoder.Operation]
    ) -> Int {
        operations.count { operation in
            switch operation {
            case .transitionDrainAndInvalidate, .transitionInvalidate:
                true
            case .transitionConfigure, .decode:
                false
            }
        }
    }

    func videoDropCount(
        _ source: VideoDropSource,
        metrics: PlaybackMetrics
    ) -> UInt64 {
        metrics.snapshot(window: .seconds(60)).videoDropCountsBySource[source.rawValue]
    }

    func makeHarness(
        classifierConfiguration: ScanClassifierConfiguration = ScanClassifierConfiguration(
            progressiveConfirmationFrames: 1,
            exitInterlacedConfirmationFrames: 1
        ),
        automaticallyCompletesTransitions: Bool = true,
        transitionDeadlineScheduler: VideoPipelineCoordinator.DecoderTransitionDeadlineScheduler? = nil,
        atomicEncodingRecorder: CoordinatorAtomicEncodingRecorder? = nil,
        atomicEncodingAdmission: (any VideoAtomicEncodingAdmitting)? = nil,
        hookScheduler: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil
    ) -> CoordinatorHarness {
        let trace = CoordinatorTrace()
        let decoder = RecordingCoordinatorDecoder(
            trace: trace,
            automaticallyCompletesTransitions: automaticallyCompletesTransitions
        )
        let passthrough = FakePipelineVideoProcessor()
        let yadif = FakeCoordinatorYADIFProcessor()
        let probe = FakeCoordinatorProbe()
        let host = CoordinatorHost(trace: trace)
        let metrics = PlaybackMetrics(
            channelID: "channel",
            now: { 60 },
            residentMemoryProvider: { 1 }
        )
        let atomicEncodingSink: VideoAtomicEncodingSink?
        if let atomicEncodingRecorder {
            atomicEncodingSink = { event, generation in
                atomicEncodingRecorder.record(event, generation: generation)
            }
        } else {
            atomicEncodingSink = nil
        }
        let coordinator = VideoPipelineCoordinator(
            decoder: decoder,
            passthrough: passthrough,
            yadif: yadif,
            probe: probe,
            initialGeneration: host.generation,
            classifierConfiguration: classifierConfiguration,
            decoderTransitionDeadlineScheduler: transitionDeadlineScheduler,
            metrics: metrics,
            atomicEncodingSink: atomicEncodingSink,
            atomicEncodingAdmission: atomicEncodingAdmission,
            hooks: host.hooks(schedule: hookScheduler)
        )
        decoder.installTransitionEventSink { [weak coordinator] event in
            coordinator?.handle(decoder: event)
        }
        return CoordinatorHarness(
            coordinator: coordinator,
            decoder: decoder,
            passthrough: passthrough,
            yadif: yadif,
            probe: probe,
            host: host,
            metrics: metrics,
            trace: trace
        )
    }

    func decodedFrame(
        id: UInt64,
        generation: MediaGeneration,
        parser: VideoParserMetadata
    ) throws -> DecodedVideoFrame {
        let base = try PlaybackFakeMedia.decodedFrame(
            id: id,
            generation: generation,
            pts: CMTime(value: Int64(id), timescale: 25),
            interlaced: false
        )
        return DecodedVideoFrame(
            accessUnitID: base.accessUnitID,
            pixelBuffer: base.pixelBuffer,
            presentationTimeStamp: base.presentationTimeStamp,
            duration: base.duration,
            generation: base.generation,
            parserMetadata: parser,
            formatMetadata: base.formatMetadata
        )
    }

    func presentationFrame(
        from source: DecodedVideoFrame,
        sourceAccessUnitID: UInt64,
        presentationTimeStamp: CMTime,
        generation: MediaGeneration? = nil
    ) -> VideoPresentationFrame {
        VideoPresentationFrame(
            pixelBuffer: source.pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: source.duration,
            generation: generation ?? source.generation,
            sequenceNumber: sourceAccessUnitID,
            sourceAccessUnitID: sourceAccessUnitID,
            formatMetadata: source.formatMetadata
        )
    }

    func unknownParser(sourcePTS90k: UInt64?) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: nil,
            pictureStructure: .frame,
            isInterlaced: nil,
            repeatFirstField: false,
            topFieldFirst: nil,
            sourcePTS90k: sourcePTS90k
        )
    }

    func progressiveParser(sourcePTS90k: UInt64?) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: .progressive,
            pictureStructure: .frame,
            isInterlaced: false,
            repeatFirstField: false,
            topFieldFirst: nil,
            sourcePTS90k: sourcePTS90k
        )
    }

    func interlacedParser(
        parity: FieldParity,
        sourcePTS90k: UInt64?
    ) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: parity == .top ? .tt : .bb,
            pictureStructure: parity == .top ? .topField : .bottomField,
            isInterlaced: true,
            repeatFirstField: false,
            topFieldFirst: parity == .top,
            sourcePTS90k: sourcePTS90k
        )
    }

    func fieldSignalledParser(sourcePTS90k: UInt64?) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: .tt,
            pictureStructure: .frame,
            isInterlaced: true,
            repeatFirstField: false,
            topFieldFirst: true,
            sourcePTS90k: sourcePTS90k
        )
    }

    func unorderedInterlacedParser(sourcePTS90k: UInt64?) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: nil,
            pictureStructure: .frame,
            isInterlaced: true,
            repeatFirstField: false,
            topFieldFirst: nil,
            sourcePTS90k: sourcePTS90k
        )
    }

    func pictureOnlyParser(
        parity: FieldParity,
        sourcePTS90k: UInt64?
    ) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: nil,
            pictureStructure: parity == .top ? .topField : .bottomField,
            isInterlaced: true,
            repeatFirstField: false,
            topFieldFirst: nil,
            sourcePTS90k: sourcePTS90k
        )
    }

    func conflictingInterlacedParser(sourcePTS90k: UInt64?) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: .tt,
            pictureStructure: .frame,
            isInterlaced: true,
            repeatFirstField: false,
            topFieldFirst: false,
            sourcePTS90k: sourcePTS90k
        )
    }

    func number(_ value: Int32) -> CFNumber {
        var value = value
        return CFNumberCreate(kCFAllocatorDefault, .sInt32Type, &value)
    }
}

final class CoordinatorAtomicEncodingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(VideoAtomicEncodingEvent, MediaGeneration)] = []

    func record(_ event: VideoAtomicEncodingEvent, generation: MediaGeneration) {
        lock.withLock { events.append((event, generation)) }
    }

    var batches: [VideoProcessingFrameBatch] {
        lock.withLock {
            events.compactMap { event, _ in
                guard case let .batch(batch) = event else { return nil }
                return batch
            }
        }
    }

    var failures: [VideoAtomicEncodingFailure] {
        lock.withLock {
            events.compactMap { event, _ in
                guard case let .failure(failure) = event else { return nil }
                return failure
            }
        }
    }
}

final class CoordinatorHLSBridgeEncoder: HLSVideoEncoding, @unchecked Sendable {
    static let inputFormat = VideoEncodingInputFormatSignature(
        pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        width: 16,
        height: 16,
        bitDepth: 8,
        range: .video,
        primaries: .bt709,
        transfer: .bt709,
        matrix: .bt709,
        cleanAperture: nil,
        sampleAspectRatio: nil,
        chromaLocation: .init(topField: nil, bottomField: nil),
        masteringDisplayColorVolume: nil,
        contentLightLevelInfo: nil
    )

    private let lock = NSLock()
    private let encoded = DispatchSemaphore(value: 0)
    private var count = 0
    private var cancelled = false

    var encodeCount: Int { lock.withLock { count } }
    func waitForEncode(timeout: TimeInterval = 2) -> Bool {
        encoded.wait(timeout: .now() + timeout) == .success
    }
    var terminal: HLSVideoEncoderTerminal? {
        lock.withLock { cancelled ? .cancelled : nil }
    }

    func encode(frame: VideoEncodingFrame,
                completion _: @escaping @Sendable (Result<HLSVideoEncodedOutput,
                                                         VTVideoEncoderFailure>) -> Void) {
        lock.withLock { count += 1 }
        encoded.signal()
        // 本测试只验证首个真实 bridge 是否可达；故意不完成 native callback，
        // 随后的 coordinator.stop 会通过 branch.cancel 回收 surface lease。
        _ = frame
    }

    func finish(completion _: @escaping @Sendable (Result<HLSVideoEncoderFinishReceipt,
                                                           VTVideoEncoderFailure>) -> Void) {}

    func cancel(completion: @escaping @Sendable (Bool) -> Void) {
        // 此 fake 没有 native worker；同一临界区完成其唯一取消动作后才给 receipt。
        lock.withLock { cancelled = true }
        completion(true)
    }
}

final class CoordinatorAtomicAdmission: VideoAtomicEncodingAdmitting,
    @unchecked Sendable {
    private let lock = NSLock()
    private var results: [VideoAtomicEncodingAdmissionResult]
    private var storedBatches: [[UInt64]] = []
    private var pendingEvent: VideoAtomicEncodingEvent?
    private(set) var cancelCount = 0

    init(results: [VideoAtomicEncodingAdmissionResult]) {
        self.results = results
    }

    var batchSequenceNumbers: [[UInt64]] { lock.withLock { storedBatches } }
    var hasPendingWork: Bool { lock.withLock { pendingEvent != nil } }

    func submit(_ event: VideoAtomicEncodingEvent,
                generation _: MediaGeneration) -> VideoAtomicEncodingAdmissionResult {
        lock.withLock {
            record(event)
            let result = nextResult()
            if result == .retry { pendingEvent = event }
            return result
        }
    }

    func retryPending() -> VideoAtomicEncodingAdmissionResult { lock.withLock {
        guard let pendingEvent else { return .rejected }
        record(pendingEvent)
        let result = nextResult()
        if result != .retry { self.pendingEvent = nil }
        return result
    } }

    func cancel() { lock.withLock { cancelCount += 1 } }

    private func nextResult() -> VideoAtomicEncodingAdmissionResult {
        results.isEmpty ? .accepted : results.removeFirst()
    }

    private func record(_ event: VideoAtomicEncodingEvent) {
        if case let .batch(batch) = event {
            storedBatches.append(batch.outputs.map(\.frame.sequenceNumber))
        }
    }
}

struct CoordinatorHarness {
    let coordinator: VideoPipelineCoordinator
    let decoder: RecordingCoordinatorDecoder
    let passthrough: FakePipelineVideoProcessor
    let yadif: FakeCoordinatorYADIFProcessor
    let probe: FakeCoordinatorProbe
    let host: CoordinatorHost
    let metrics: PlaybackMetrics
    let trace: CoordinatorTrace

    func frameEvent(_ frame: DecodedVideoFrame) -> VideoDecoderEvent {
        .frame(frame, identity: decoder.identity(for: frame.generation))
    }

    func fatalFailureEvent(
        _ failure: VideoDecoderFailure,
        generation: MediaGeneration
    ) -> VideoDecoderEvent {
        .fatalFailure(failure, identity: decoder.identity(for: generation))
    }

    func recoverableFailureEvent(
        _ failure: VideoDecoderFailure,
        generation: MediaGeneration
    ) -> VideoDecoderEvent {
        .recoverableFailure(failure, identity: decoder.identity(for: generation))
    }
}

final class CoordinatorHost: @unchecked Sendable {
    private let trace: CoordinatorTrace
    private(set) var generation = MediaGeneration(rawValue: 0)
    private(set) var deliveredFrames: [VideoPresentationFrame] = []
    private(set) var failures: [(PlaybackCoreError, MediaGeneration)] = []
    private(set) var submissionRejections: [(UInt64, VideoDecoderEventIdentity)] = []
    private(set) var requiredVideoFrameCounts: [Int] = []
    private(set) var operations: [String] = []

    init(trace: CoordinatorTrace) {
        self.trace = trace
    }

    func hooks(
        schedule: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil
    ) -> VideoPipelineCoordinatorHooks {
        VideoPipelineCoordinatorHooks(
            closeAdmission: { [weak self] in
                self?.operations.append("close")
                self?.trace.append("host.close")
            },
            advanceGeneration: { [weak self] in
                guard let self else { return MediaGeneration(rawValue: 0) }
                generation = MediaGeneration(rawValue: generation.rawValue + 1)
                operations.append("advance:\(generation.rawValue)")
                trace.append("host.advance:\(generation.rawValue)")
                return generation
            },
            resetPlayback: { [weak self] generation, requiredCount, _ in
                self?.operations.append("reset:\(generation.rawValue):\(requiredCount)")
                self?.trace.append("host.reset:\(generation.rawValue):\(requiredCount)")
            },
            submissionRejected: { [weak self] accessUnitID, identity in
                self?.submissionRejections.append((accessUnitID, identity))
            },
            decoderInvalidationBegan: { _ in },
            decoderInvalidationFinished: { _, _ in },
            reopenAdmission: { [weak self] in
                self?.operations.append("open")
                self?.trace.append("host.open")
            },
            routeDidChange: { [weak self] requiredCount in
                self?.requiredVideoFrameCounts.append(requiredCount)
            },
            deliver: { [weak self] frames, _ in
                self?.deliveredFrames.append(contentsOf: frames)
            },
            fail: { [weak self] failure, generation in
                self?.failures.append((failure, generation))
            },
            schedule: schedule ?? { operation in operation() }
        )
    }
}

final class SwitchableCoordinatorOwnerScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [@Sendable () -> Void] = []
    var defersOperations = false

    func schedule(_ operation: @escaping @Sendable () -> Void) {
        let deferOperation = lock.withLock { () -> Bool in
            if defersOperations { pending.append(operation) }
            return defersOperations
        }
        if !deferOperation { operation() }
    }

    func runAll() {
        while true {
            let operation = lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
            guard let operation else { return }
            operation()
        }
    }
}

final class CoordinatorTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
    func removeAll() { lock.withLock { storage.removeAll(keepingCapacity: true) } }
}

final class ManualCoordinatorTransitionDeadlineScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var operations: [@Sendable () -> Void] = []

    func schedule(
        after _: DispatchTimeInterval,
        _ operation: @escaping @Sendable () -> Void
    ) {
        lock.withLock { operations.append(operation) }
    }

    @discardableResult
    func fireNext() -> Bool {
        let operation = lock.withLock { () -> (@Sendable () -> Void)? in
            guard !operations.isEmpty else { return nil }
            return operations.removeFirst()
        }
        guard let operation else { return false }
        operation()
        return true
    }
}

final class RecordingCoordinatorDecoder: VideoDecoding, @unchecked Sendable {
    enum Operation: Equatable {
        case transitionConfigure(VideoDecoderTransitionToken, MediaGeneration)
        case transitionDrainAndInvalidate(VideoDecoderTransitionToken)
        case transitionInvalidate(VideoDecoderTransitionToken)
        case decode(UInt64, MediaGeneration, VTDecodeFrameFlags)
    }

    private let lock = NSLock()
    private let trace: CoordinatorTrace
    private let automaticallyCompletesTransitions: Bool
    private var operations: [Operation] = []
    private var transitionEventSink: (@Sendable (VideoDecoderEvent) -> Void)?
    var decodeFailures: [VideoDecoderFailure] = []
    var nextDrainOutcome: VideoDecoderTransitionOutcome = .completed

    init(trace: CoordinatorTrace, automaticallyCompletesTransitions: Bool) {
        self.trace = trace
        self.automaticallyCompletesTransitions = automaticallyCompletesTransitions
    }

    func installTransitionEventSink(
        _ sink: @escaping @Sendable (VideoDecoderEvent) -> Void
    ) {
        transitionEventSink = sink
    }

    func prepareConfiguration(
        for accessUnit: CompressedVideoAccessUnit,
        format _: CMVideoFormatDescription
    ) {
        trace.append("decoder.prepare:\(accessUnit.id)")
    }

    func transition(_ transition: VideoDecoderTransition) {
        let completion: (VideoDecoderTransitionToken, VideoDecoderTransitionOutcome)
        switch transition {
        case let .configure(transitionToken, _, generation):
            lock.withLock {
                operations.append(.transitionConfigure(transitionToken, generation))
            }
            trace.append("decoder.transition.configure:\(generation.rawValue)")
            completion = (transitionToken, .completed)
        case let .drain(transitionToken):
            lock.withLock { operations.append(.transitionDrainAndInvalidate(transitionToken)) }
            trace.append("decoder.transition.drain")
            completion = (transitionToken, nextDrainOutcome)
            nextDrainOutcome = .completed
        case let .drainAndInvalidate(transitionToken):
            lock.withLock {
                operations.append(.transitionDrainAndInvalidate(transitionToken))
            }
            trace.append("decoder.transition.drainAndInvalidate")
            completion = (transitionToken, nextDrainOutcome)
            nextDrainOutcome = .completed
        case let .invalidate(transitionToken):
            lock.withLock { operations.append(.transitionInvalidate(transitionToken)) }
            trace.append("decoder.transition.invalidate")
            completion = (transitionToken, .completed)
        }
        if automaticallyCompletesTransitions {
            transitionEventSink?(.transitionCompleted(
                token: completion.0,
                outcome: completion.1
            ))
        }
    }

    func decode(_ accessUnit: CompressedVideoAccessUnit, flags: VTDecodeFrameFlags) throws {
        lock.withLock {
            operations.append(.decode(accessUnit.id, accessUnit.generation, flags))
        }
        trace.append("decoder.decode:\(accessUnit.id):\(accessUnit.generation.rawValue)")
        if !decodeFailures.isEmpty { throw decodeFailures.removeFirst() }
    }

    func snapshot() -> [Operation] { lock.withLock { operations } }

    func identity(for generation: MediaGeneration) -> VideoDecoderEventIdentity {
        lock.withLock {
            for operation in operations.reversed() {
                guard case let .transitionConfigure(token, configuredGeneration) = operation,
                      configuredGeneration == generation else { continue }
                return VideoDecoderEventIdentity(
                    generation: generation,
                    transitionToken: token
                )
            }
            preconditionFailure("missing configured decoder identity for generation")
        }
    }
}

final class FakeCoordinatorProbe: LumaScanProbing, @unchecked Sendable {
    struct Pending: @unchecked Sendable {
        let generation: MediaGeneration
        let completion: @Sendable (Result<ContentProbeSample, LumaScanProbeFailure>) -> Void
    }

    private(set) var pending: [Pending] = []
    private(set) var stopped: [MediaGeneration] = []
    var acceptsSubmissions = true
    var pendingCount: Int { pending.count }

    @discardableResult
    func submit(
        current _: CVPixelBuffer,
        previous _: CVPixelBuffer,
        generation: MediaGeneration,
        completion: @escaping @Sendable (
            Result<ContentProbeSample, LumaScanProbeFailure>
        ) -> Void
    ) -> Bool {
        guard acceptsSubmissions else { return false }
        pending.append(Pending(generation: generation, completion: completion))
        return true
    }

    func stop(generation: MediaGeneration) {
        stopped.append(generation)
    }


    func completeFirst(
        _ result: Result<ContentProbeSample, LumaScanProbeFailure>
    ) {
        let item = pending.removeFirst()
        item.completion(result)
    }
}

final class FakeCoordinatorYADIFProcessor: YADIFFrameProcessing, @unchecked Sendable {
    struct Submission: @unchecked Sendable {
        let frame: NormalizedDecodedFrame
        let order: ResolvedFieldOrder
    }

    private struct Pending: @unchecked Sendable {
        let frame: NormalizedDecodedFrame
        let completion: @Sendable (VideoProcessingResult) -> Void
    }

    private(set) var resets: [MediaGeneration] = []
    private(set) var submissions: [Submission] = []
    private var pendingCompletions: [Pending] = []
    var nextTrySubmitResult: YADIFFrameAdmission?
    private var capacityReleaseSink: (@Sendable () -> Void)?
    private(set) var isSubmissionSchedulingPaused = false
    var rejectSubmissionsWhilePaused = false
    var pendingCompletionCount: Int { pendingCompletions.count }
    func pendingCompletionCount(for generation: MediaGeneration) -> Int {
        pendingCompletions.count { $0.frame.frame.generation == generation }
    }

    func reset(to generation: MediaGeneration) {
        resets.append(generation)
    }

    func submit(
        normalized frame: NormalizedDecodedFrame,
        order: ResolvedFieldOrder,
        discontinuity _: Bool,
        completion: @escaping @Sendable (VideoProcessingResult) -> Void
    ) {
        submissions.append(Submission(frame: frame, order: order))
        pendingCompletions.append(Pending(frame: frame, completion: completion))
    }

    func trySubmit(
        normalized frame: NormalizedDecodedFrame,
        order: ResolvedFieldOrder,
        discontinuity _: Bool,
        completion: @escaping @Sendable (VideoProcessingResult) -> Void
    ) -> YADIFFrameAdmission {
        if let result = nextTrySubmitResult {
            nextTrySubmitResult = nil
            if result == .retry { return .retry }
        }
        if rejectSubmissionsWhilePaused, isSubmissionSchedulingPaused {
            return .retry
        }
        submit(normalized: frame, order: order, discontinuity: false, completion: completion)
        return .accepted
    }

    func installCapacityReleaseSink(_ sink: @escaping @Sendable () -> Void) {
        capacityReleaseSink = sink
    }

    func signalCapacityReleased() { capacityReleaseSink?() }

    func setSubmissionSchedulingPaused(_ paused: Bool) {
        isSubmissionSchedulingPaused = paused
    }

    func drain(completion: @escaping @Sendable () -> Void) { completion() }

    func completeFirst(with result: VideoProcessingResult) {
        pendingCompletions.removeFirst().completion(result)
    }

    @discardableResult
    func completeFirst(
        generation: MediaGeneration,
        minimumAccessUnitID: UInt64 = 0,
        with result: VideoProcessingResult
    ) -> Bool {
        guard let index = pendingCompletions.firstIndex(where: {
            $0.frame.frame.generation == generation
                && $0.frame.frame.accessUnitID >= minimumAccessUnitID
        }) else { return false }
        pendingCompletions.remove(at: index).completion(result)
        return true
    }

    func completeAll() {
        let pending = pendingCompletions
        let frames = pending.enumerated().map { offset, item in
            VideoPresentationFrame(
                pixelBuffer: item.frame.frame.pixelBuffer,
                presentationTimeStamp: item.frame.presentationTimeStamp,
                duration: item.frame.fieldDuration,
                generation: item.frame.frame.generation,
                sequenceNumber: UInt64(offset + 1),
                sourceAccessUnitID: item.frame.frame.accessUnitID,
                formatMetadata: item.frame.frame.formatMetadata
            )
        }
        pendingCompletions.removeAll(keepingCapacity: true)
        for (pending, frame) in zip(pending, frames) {
            pending.completion(.produced(VideoProcessingFrameBatch(first: frame)))
        }
    }
}
