// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import Foundation
import Metal
import XCTest
@testable import VPlayerPlayback

final class YADIFProcessorLifetimeTests: XCTestCase, YADIFProcessorTestSupport {
    func testEveryYADIFFailureHasAnExhaustiveTypedProcessingClassification() {
        let cases: [(YADIFFailure, YADIFProcessingFailureClassification)] = [
            (.invalidDimensions, .structural(.invalidSurface)),
            (.unsupportedPixelFormat(0x1234), .structural(.invalidSurface)),
            (.poolCreationFailed(-1), .structural(.surfacePool)),
            (.poolAllocationFailed(-2), .transient(.resourcePressure)),
            (.incompatibleRendererAttributes, .structural(.rendererAttributes)),
            (.nonIOSurfaceOutput, .structural(.invalidSurface)),
            (.invalidPlaneLayout, .structural(.invalidSurface)),
            (.metalTextureCacheCreationFailed(-3), .structural(.textureMapping)),
            (
                .metalTextureMappingFailed(plane: 1, status: -4),
                .structural(.textureMapping)
            ),
            (.shaderLibraryUnavailable, .structural(.shaderPipeline)),
            (.shaderFunctionUnavailable("field"), .structural(.shaderPipeline)),
            (.pipelineCreationFailed, .structural(.shaderPipeline)),
            (.commandBufferAllocationFailed, .transient(.resourcePressure)),
            (.commandEncoderAllocationFailed, .transient(.resourcePressure)),
            (.commandFailed, .structural(.commandExecution)),
        ]

        for (failure, expected) in cases {
            XCTAssertEqual(failure.processingClassification, expected, "\(failure)")
        }
    }

    func testQueueLimitsAreValidated() throws {
        let harness = try makeHarness()
        XCTAssertEqual(harness.processor.requiredInputFrameCount, 3)
        XCTAssertEqual(harness.processor.metricsSnapshot, YADIFProcessorMetrics(
            inFlightCount: 0,
            pendingFrameCount: 0,
            submittedJobCount: 0,
            completedJobCount: 0,
            gpuQueueFullDropCount: 0,
            staleGenerationDropCount: 0
        ))

        for invalidInFlight in [0, 4] {
            XCTAssertThrowsError(try YADIFProcessor(
                commandSubmitter: FakeMetalCommandQueue(),
                surfacePool: ProgressiveSurfacePool(),
                clock: TestYADIFClock(),
                maximumInFlight: invalidInFlight,
                maximumPendingFrames: 4
            ))
        }
        XCTAssertThrowsError(try YADIFProcessor(
            commandSubmitter: FakeMetalCommandQueue(),
            surfacePool: ProgressiveSurfacePool(),
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 0
        ))
    }

    func testDecodedCompatibilityValidatesTimingAndResolvesCodedOrderBeforeFallbacks() throws {
        for (coded, topFieldFirst, expectedParity) in [
            (CodedFieldOrder.bb, true, FieldParity.bottom),
            (.unknown, false, .bottom),
            (.unknown, nil, .top),
        ] {
            let harness = try makeHarness(maximumInFlight: 1)
            harness.processor.submit(try decoded(
                id: 1,
                codedOrder: coded,
                topFieldFirst: topFieldFirst
            )) { harness.results.record(id: 1, result: $0) }
            harness.processor.submit(try decoded(
                id: 2,
                codedOrder: coded,
                topFieldFirst: topFieldFirst
            )) { harness.results.record(id: 2, result: $0) }

            let identifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)
            let job = try XCTUnwrap(harness.queue.submission(identifier: identifier)).job
            XCTAssertEqual(job.order.parity, expectedParity)
            XCTAssertEqual(job.current.fieldDuration, CMTime(value: 1, timescale: 50))
            XCTAssertEqual(job.current.frameDuration, CMTime(value: 1, timescale: 25))
        }
    }

    func testDecodedCompatibilityDropsInvalidTimingAsTypedTransientWithoutGPUWork() throws {
        let invalidFrames = try [
            decoded(id: 1, pts: .invalid),
            decoded(id: 2, pts: .indefinite),
            decoded(id: 3, duration: .zero),
            decoded(id: 4, duration: CMTime(value: -1, timescale: 25)),
            decoded(id: 5, duration: .indefinite),
        ]
        for frame in invalidFrames {
            let harness = try makeHarness()
            harness.processor.submit(frame) { harness.results.record(id: frame.accessUnitID, result: $0) }
            let result = try XCTUnwrap(harness.results.results(for: frame.accessUnitID).first)
            assertTransientDrop(result, reason: .invalidTiming)
            XCTAssertEqual(harness.queue.committedCount, 0)
            XCTAssertEqual(harness.processor.metricsSnapshot.inFlightCount, 0)
        }
    }

    func testOutputsReserveExactTimingMetadataAndSequenceBeforeArbitraryGPUCompletion() throws {
        let harness = try makeHarness(maximumInFlight: 2)
        let first = try normalized(id: 1, pts: CMTime(value: 10, timescale: 25))
        let second = try normalized(id: 2, pts: CMTime(value: 11, timescale: 25))
        let third = try normalized(id: 3, pts: CMTime(value: 12, timescale: 25))
        submit(first, to: harness)
        submit(second, to: harness)
        submit(third, to: harness)
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1, 2])
        let identifiers = harness.queue.submissionIdentifiers
        let firstSubmission = try XCTUnwrap(harness.queue.submission(identifier: identifiers[0]))
        let secondSubmission = try XCTUnwrap(harness.queue.submission(identifier: identifiers[1]))

        harness.queue.complete(identifier: identifiers[1], result: .completed)
        harness.queue.complete(identifier: identifiers[0], result: .completed)

        let sourceTwo = try producedFrames(harness.results.singleResult(for: 2))
        let sourceOne = try producedFrames(harness.results.singleResult(for: 1))
        XCTAssertEqual(sourceOne.map(\.sequenceNumber), [1, 2])
        XCTAssertEqual(sourceTwo.map(\.sequenceNumber), [3, 4])
        XCTAssertEqual(sourceOne.map(\.presentationTimeStamp), [
            first.presentationTimeStamp,
            CMTimeAdd(first.presentationTimeStamp, first.fieldDuration),
        ])
        XCTAssertEqual(sourceTwo.map(\.presentationTimeStamp), [
            second.presentationTimeStamp,
            CMTimeAdd(second.presentationTimeStamp, second.fieldDuration),
        ])
        XCTAssertEqual(sourceOne.map(\.duration), [first.fieldDuration, first.fieldDuration])
        XCTAssertEqual(sourceTwo.map(\.duration), [second.fieldDuration, second.fieldDuration])
        XCTAssertEqual(sourceOne.map(\.sourceAccessUnitID), [1, 1])
        XCTAssertEqual(sourceTwo.map(\.sourceAccessUnitID), [2, 2])
        XCTAssertEqual(sourceOne.map(\.generation), [generation, generation])
        XCTAssertEqual(sourceTwo.map(\.generation), [generation, generation])
        XCTAssertEqual(sourceOne.map(\.formatMetadata), [
            first.frame.formatMetadata,
            first.frame.formatMetadata,
        ])
        XCTAssertTrue(try pixelBuffer(from: sourceOne[0]) === firstSubmission.outputs.first)
        XCTAssertTrue(try pixelBuffer(from: sourceOne[1]) === firstSubmission.outputs.second)
        XCTAssertTrue(try pixelBuffer(from: sourceTwo[0]) === secondSubmission.outputs.first)
        XCTAssertTrue(try pixelBuffer(from: sourceTwo[1]) === secondSubmission.outputs.second)
        XCTAssertEqual(harness.results.results(for: 1).count, 1)
        XCTAssertEqual(harness.results.results(for: 2).count, 1)
        XCTAssertEqual(harness.processor.metricsSnapshot.submittedJobCount, 2)
        XCTAssertEqual(harness.processor.metricsSnapshot.completedJobCount, 2)
        XCTAssertEqual(harness.processor.metricsSnapshot.inFlightCount, 0)
    }

    func testCommandOutputsBecomeTheExactPixelBufferPresentationFrames() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        submit(try normalized(id: 1), to: harness)
        submit(try normalized(id: 2), to: harness)
        let identifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)
        let submission = try XCTUnwrap(harness.queue.submission(identifier: identifier))

        harness.queue.complete(
            identifier: identifier,
            completion: YADIFCommandCompletion(result: .completed)
        )

        let frames = try producedFrames(harness.results.singleResult(for: 1))
        XCTAssertEqual(frames.count, 2)
        XCTAssertTrue(try pixelBuffer(from: frames[0]) === submission.outputs.first)
        XCTAssertTrue(try pixelBuffer(from: frames[1]) === submission.outputs.second)
    }

    func testProducedBatchBindsExactFieldOriginsAndReliableOrderToEachOutput() throws {
        for (order, expectedOrigins) in [
            (
                top,
                [PresentationOrigin.metalYADIF(field: .top), .metalYADIF(field: .bottom)]
            ),
            (
                bottom,
                [PresentationOrigin.metalYADIF(field: .bottom), .metalYADIF(field: .top)]
            ),
        ] {
            let harness = try makeHarness(maximumInFlight: 1)
            submit(try normalized(id: 1), order: order, to: harness)
            submit(try normalized(id: 2), order: order, to: harness)

            harness.queue.completeNext(.completed)

            let batch = try producedBatch(harness.results.singleResult(for: 1))
            XCTAssertEqual(batch.outputs.map(\.origin), expectedOrigins)
            XCTAssertEqual(batch.outputs.map(\.resolvedFieldOrder), [order, order])
            XCTAssertEqual(batch.outputs.map(\.frame.presentationTimeStamp), [
                CMTime.zero,
                CMTime(value: 1, timescale: 50),
            ])
            XCTAssertEqual(batch.outputs.map(\.frame.duration), [
                CMTime(value: 1, timescale: 50),
                CMTime(value: 1, timescale: 50),
            ])
        }
    }

    func testResetClosesQueuedTailImmediatelyAndInflightCompletionOnlyAfterResourceRelease() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        submit(try normalized(id: 1), to: harness)
        submit(try normalized(id: 2), to: harness)
        let identifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)
        weak var retainedToken: FakeYADIFSubmissionToken?
        autoreleasepool {
            retainedToken = harness.queue.submissionToken(identifier: identifier)
        }
        XCTAssertNotNil(retainedToken)
        XCTAssertTrue(harness.results.results(for: 1).isEmpty)
        XCTAssertTrue(harness.results.results(for: 2).isEmpty)

        let nextGeneration = MediaGeneration(rawValue: generation.rawValue + 1)
        harness.processor.reset(to: nextGeneration)

        assertCancelled(harness.results.singleResult(for: 2), reason: .reset)
        XCTAssertTrue(harness.results.results(for: 1).isEmpty)
        XCTAssertNotNil(retainedToken)
        XCTAssertEqual(harness.processor.metricsSnapshot, YADIFProcessorMetrics(
            inFlightCount: 0,
            pendingFrameCount: 0,
            submittedJobCount: 0,
            completedJobCount: 0,
            gpuQueueFullDropCount: 0,
            staleGenerationDropCount: 0
        ))

        harness.queue.complete(identifier: identifier, result: .completed)

        assertCancelled(harness.results.singleResult(for: 1), reason: .reset)
        XCTAssertEqual(harness.results.results(for: 1).count, 1)
        XCTAssertNil(retainedToken)

        submit(try normalized(id: 3, generation: nextGeneration), to: harness)
        submit(try normalized(id: 4, generation: nextGeneration), to: harness)
        let newIdentifier = try XCTUnwrap(harness.queue.submissionIdentifiers.last)
        harness.queue.complete(identifier: newIdentifier, result: .completed)
        XCTAssertEqual(
            try producedFrames(harness.results.singleResult(for: 3)).map(\.sequenceNumber),
            [1, 2]
        )
    }

    func testSameGenerationResetMakesInflightWorkStaleAndRestartsSequenceAndMetrics() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        submit(try normalized(id: 1), to: harness)
        submit(try normalized(id: 2), to: harness)
        let staleIdentifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)

        harness.processor.reset(to: generation)

        assertCancelled(harness.results.singleResult(for: 2), reason: .reset)
        XCTAssertTrue(harness.results.results(for: 1).isEmpty)
        XCTAssertEqual(harness.processor.metricsSnapshot.submittedJobCount, 0)
        submit(try normalized(id: 3), to: harness)
        submit(try normalized(id: 4), to: harness)
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1])

        harness.queue.complete(identifier: staleIdentifier, result: .completed)

        assertCancelled(harness.results.singleResult(for: 1), reason: .reset)
        XCTAssertEqual(harness.results.results(for: 1).count, 1)
        XCTAssertEqual(harness.processor.metricsSnapshot.completedJobCount, 0)
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1, 3])
        let currentIdentifier = try XCTUnwrap(harness.queue.submissionIdentifiers.last)
        harness.queue.complete(identifier: currentIdentifier, result: .completed)
        XCTAssertEqual(
            try producedFrames(harness.results.singleResult(for: 3)).map(\.sequenceNumber),
            [1, 2]
        )
        XCTAssertEqual(harness.processor.metricsSnapshot.submittedJobCount, 1)
        XCTAssertEqual(harness.processor.metricsSnapshot.completedJobCount, 1)
    }

    func testTerminalCommandCallbackOwnsProcessorAndUserCompletionUntilItFires() throws {
        let queue = FakeMetalCommandQueue()
        let results = YADIFProcessorResultRecorder()
        var processor: YADIFProcessor? = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 2
        )
        processor?.reset(to: generation)
        processor?.submit(normalized: try normalized(id: 1), order: top) {
            results.record(id: 1, result: $0)
        }
        processor?.submit(normalized: try normalized(id: 2), order: top) {
            results.record(id: 2, result: $0)
        }
        let identifier = try XCTUnwrap(queue.submissionIdentifiers.first)
        weak var retainedProcessor: YADIFProcessor?
        retainedProcessor = processor

        processor = nil

        XCTAssertNotNil(retainedProcessor)
        XCTAssertTrue(results.results(for: 1).isEmpty)
        queue.complete(identifier: identifier, result: .completed)

        XCTAssertEqual(try producedFrames(results.singleResult(for: 1)).count, 2)
        XCTAssertNil(retainedProcessor)
    }

    func testSynchronousSubmissionFailuresRollbackSlotCloseOnceAndContinueScheduling() throws {
        for (failure, expected) in [
            (
                YADIFFailure.commandBufferAllocationFailed,
                YADIFProcessingFailureClassification.transient(.resourcePressure)
            ),
            (
                .metalTextureMappingFailed(plane: 0, status: -61),
                .structural(.textureMapping)
            ),
            (
                .commandEncoderAllocationFailed,
                .transient(.resourcePressure)
            ),
        ] {
            let harness = try makeHarness(maximumInFlight: 1)
            harness.queue.failNextSubmission(with: failure)
            submit(try normalized(id: 1), to: harness)
            submit(try normalized(id: 2), to: harness)

            let result = harness.results.singleResult(for: 1)
            switch expected {
            case let .transient(reason):
                assertTransientDrop(result, reason: reason)
            case let .structural(failure):
                assertStructuralFailure(result, failure: failure)
            }
            XCTAssertEqual(harness.results.results(for: 1).count, 1)
            XCTAssertEqual(harness.processor.metricsSnapshot.inFlightCount, 0)

            submit(try normalized(id: 3), to: harness)
            XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [2])
            XCTAssertEqual(harness.processor.metricsSnapshot.inFlightCount, 1)
        }
    }

    func testTerminalCommandFailureReturnsTypedStructuralFailureAndReleasesSlot() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        submit(try normalized(id: 1), to: harness)
        submit(try normalized(id: 2), to: harness)
        let identifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)

        harness.queue.complete(identifier: identifier, result: .failed)

        assertStructuralFailure(
            harness.results.singleResult(for: 1),
            failure: .commandExecution
        )
        XCTAssertEqual(harness.results.results(for: 1).count, 1)
        XCTAssertEqual(harness.processor.metricsSnapshot.inFlightCount, 0)
        XCTAssertEqual(harness.processor.metricsSnapshot.completedJobCount, 1)
    }

    func testSubmitterMayCompleteSynchronouslyWithoutLockReentryOrDuplicateCallback() throws {
        let submitter = ImmediateYADIFCommandSubmitter()
        let results = YADIFProcessorResultRecorder()
        let processor = try YADIFProcessor(
            commandSubmitter: submitter,
            surfacePool: ProgressiveSurfacePool(),
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 2
        )
        processor.reset(to: generation)
        let first = try normalized(id: 1)
        let second = try normalized(id: 2)

        processor.submit(normalized: first, order: top) {
            results.record(id: 1, result: $0)
        }
        processor.submit(normalized: second, order: top) {
            results.record(id: 2, result: $0)
        }

        let outputs = try producedFrames(results.singleResult(for: 1))
        XCTAssertEqual(outputs.count, 2)
        XCTAssertEqual(outputs.map(\.sequenceNumber), [1, 2])
        XCTAssertEqual(results.results(for: 1).count, 1)
        XCTAssertEqual(submitter.submitCount, 1)
        XCTAssertEqual(processor.metricsSnapshot.inFlightCount, 0)
        XCTAssertEqual(processor.metricsSnapshot.submittedJobCount, 1)
        XCTAssertEqual(processor.metricsSnapshot.completedJobCount, 1)
    }

    func testDiscontinuityOrderChangeGapAndStaleGenerationCloseEachAffectedInputExactlyOnce() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        submit(try normalized(id: 1, pts: .zero), to: harness)
        submit(
            try normalized(id: 2, pts: CMTime(value: 1, timescale: 25)),
            order: top,
            discontinuity: true,
            to: harness
        )
        assertCancelled(
            harness.results.singleResult(for: 1),
            reason: .referenceWindowDiscard
        )

        submit(
            try normalized(id: 3, pts: CMTime(value: 2, timescale: 25)),
            order: bottom,
            to: harness
        )
        assertCancelled(
            harness.results.singleResult(for: 2),
            reason: .referenceWindowDiscard
        )

        submit(
            try normalized(id: 4, pts: CMTime(value: 3, timescale: 25)),
            order: bottom,
            to: harness
        )
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [3])

        submit(
            try normalized(id: 5, pts: CMTime(value: 100, timescale: 25)),
            order: bottom,
            to: harness
        )
        assertCancelled(
            harness.results.singleResult(for: 4),
            reason: .referenceWindowDiscard
        )

        let staleGeneration = MediaGeneration(rawValue: generation.rawValue - 1)
        submit(try normalized(id: 6, generation: staleGeneration), to: harness)
        assertCancelled(harness.results.singleResult(for: 6), reason: .staleGeneration)
        XCTAssertEqual(harness.processor.metricsSnapshot.staleGenerationDropCount, 1)
        for id in [1, 2, 4, 6] {
            XCTAssertEqual(harness.results.results(for: UInt64(id)).count, 1)
        }
        XCTAssertEqual(harness.queue.committedCount, 1)
    }

    func testSystemSubmitterCommitsRealMetalWorkAndCompletesWithoutWaiting() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            throw XCTSkip("Metal device unavailable")
        }
        var cache: CVMetalTextureCache?
        XCTAssertEqual(
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache),
            kCVReturnSuccess
        )
        let submitter = try YADIFSystemCommandSubmitter(
            device: device,
            commandQueue: commandQueue,
            textureCache: try XCTUnwrap(cache)
        )
        let current = try normalized(id: 2)
        let outputs = try ProgressiveSurfacePool().allocatePair(
            matching: current.frame.pixelBuffer
        )
        let completed = expectation(description: "real YADIF command completed")
        let result = YADIFCommandResultRecorder()

        try submitter.submit(
            job: YADIFJob(
                previous: try normalized(id: 1),
                current: current,
                next: try normalized(id: 3),
                order: top,
                spatialOnly: false
            ),
            outputs: outputs
        ) {
            result.record($0)
            completed.fulfill()
        }

        wait(for: [completed], timeout: 5)
        let completion = try XCTUnwrap(result.snapshot.first)
        guard case let .completedWithGPUInterval(interval) = completion.result else {
            return XCTFail("expected completed Metal GPU interval")
        }
        XCTAssertNotNil(CVPixelBufferGetIOSurface(outputs.first))
        XCTAssertNotNil(CVPixelBufferGetIOSurface(outputs.second))
        XCTAssertGreaterThanOrEqual(interval.gpuStartTime, 0)
        XCTAssertGreaterThanOrEqual(interval.gpuEndTime, interval.gpuStartTime)
    }

    func testMetricsUseCompletedCommandBufferGPUIntervalInsteadOfWallClock() throws {
        let queue = FakeMetalCommandQueue()
        let metrics = PlaybackMetrics(
            channelID: "channel",
            now: { 120 },
            residentMemoryProvider: { 1 }
        )
        let processor = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            clock: TestYADIFClock(),
            metrics: metrics
        )
        processor.reset(to: generation)
        let harness = YADIFProcessorHarness(
            processor: processor,
            queue: queue,
            clock: TestYADIFClock(),
            results: YADIFProcessorResultRecorder(),
            drops: YADIFDropRecorder()
        )
        for id in 1...3 {
            submit(try normalized(id: UInt64(id)), to: harness)
        }

        queue.completeNext(.completedWithGPUInterval(.init(
            gpuStartTime: 40,
            gpuEndTime: 40.004
        )))

        XCTAssertEqual(
            metrics.snapshot(window: .seconds(60)).gpuDurationP95Milliseconds,
            4,
            accuracy: 0.000_001
        )
    }
}
