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

final class VideoPipelineCoordinatorModeSwitchTests: XCTestCase, VideoCoordinatorTestSupport {
    func testTrackFieldOrderRoutesMetalBeforeTheFirstDecodedFrame() throws {
        let harness = makeHarness()

        harness.coordinator.replaceFormat(
            try PlaybackFakeMedia.videoFormat(),
            streamFieldOrder: .tt
        )

        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertEqual(harness.coordinator.requiredVideoFrameCount, 2)
        XCTAssertEqual(harness.host.requiredVideoFrameCounts.last, 2)
    }

    func testRouteTableIsCompleteAndNeverDeinterlacesProgressiveOrPsF() {
        let top = ResolvedFieldOrder(
            parity: .top,
            confidence: .signaled,
            source: .parser
        )

        XCTAssertEqual(DeinterlaceRoute.resolve(scan: .unknown), .rawWhileClassifying)
        XCTAssertEqual(DeinterlaceRoute.resolve(scan: .progressive), .bypass)
        XCTAssertEqual(
            DeinterlaceRoute.resolve(scan: .progressiveSegmentedFrame(top)),
            .bypass
        )
        XCTAssertEqual(
            DeinterlaceRoute.resolve(scan: .interlaced(top)),
            .metalYADIF2x
        )
    }

    func testSupplementalProbeDoesNotDoubleCountProgressiveFrame() throws {
        let harness = makeHarness(classifierConfiguration: ScanClassifierConfiguration(
            progressiveConfirmationFrames: 3,
            exitInterlacedConfirmationFrames: 3
        ))
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
            id: 10,
            generation: generation,
            parser: progressiveParser(sourcePTS90k: 36_000)
        )))
        harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
            id: 11,
            generation: generation,
            parser: progressiveParser(sourcePTS90k: 39_600)
        )))
        XCTAssertEqual(harness.coordinator.route, .rawWhileClassifying)
        harness.probe.completeFirst(.success(ContentProbeSample(
            combRatio: 0,
            motionRatio: 0,
            sampleCount: 2_304
        )))
        XCTAssertEqual(harness.coordinator.route, .rawWhileClassifying)

        harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
            id: 12,
            generation: generation,
            parser: progressiveParser(sourcePTS90k: 43_200)
        )))
        XCTAssertEqual(harness.coordinator.route, .bypass)
        XCTAssertTrue(harness.coordinator.isClassificationResolved)
    }

    func testLowCombContentCannotOverrideAuthoritativeFieldSignalling() throws {
        let harness = makeHarness(classifierConfiguration: ScanClassifierConfiguration(
            progressiveConfirmationFrames: 3,
            exitInterlacedConfirmationFrames: 3
        ))
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        for id in 10...12 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: fieldSignalledParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }

        XCTAssertEqual(harness.probe.pendingCount, 0)
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertFalse(harness.yadif.submissions.isEmpty)
    }

    func testFieldSignallingRoutesWithoutWaitingForAProbeResult() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        for id in 10...11 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: fieldSignalledParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }

        XCTAssertEqual(harness.probe.pendingCount, 0)
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testFieldSignalledFramesDoNotConsumeProbeBudget() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        for id in 10...13 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: fieldSignalledParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }

        XCTAssertEqual(harness.probe.pendingCount, 0)
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testDecodedFramesDoNotConsumePendingProbeBudget() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        for id in 10...20 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }

        XCTAssertEqual(harness.probe.pendingCount, 1)
        XCTAssertEqual(harness.coordinator.route, .rawWhileClassifying)
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertTrue(harness.yadif.submissions.isEmpty)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testThirdCompletedInconclusiveProbeReleasesUnknownSourceThroughBypass() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        let inconclusive = ContentProbeSample(
            combRatio: 0.04,
            motionRatio: 0.02,
            sampleCount: 2_304
        )

        for id in 10...13 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
            if id > 10, id < 13 {
                harness.probe.completeFirst(.success(inconclusive))
            }
        }

        XCTAssertEqual(harness.probe.pendingCount, 1)
        XCTAssertEqual(harness.coordinator.route, .rawWhileClassifying)

        harness.probe.completeFirst(.success(inconclusive))

        XCTAssertEqual(harness.coordinator.route, .bypass)
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testRejectedProbeSubmissionDoesNotLeavePhantomInFlightWork() throws {
        let harness = makeHarness()
        harness.probe.acceptsSubmissions = false
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        for id in 10...12 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }

        XCTAssertEqual(harness.probe.pendingCount, 0)
        XCTAssertEqual(harness.coordinator.route, .bypass)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testConfirmedBottomOrderReachesNormalizedYADIFAndSameGenerationStaleWorkDrops() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        harness.passthrough.setAutomaticallyCompletes(false)

        for id in 10...12 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)

        for id in 13...16 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: interlacedParser(
                    parity: .bottom,
                    sourcePTS90k: UInt64(id * 3_600)
                )
            )))
        }
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertFalse(harness.yadif.submissions.isEmpty)
        XCTAssertTrue(harness.yadif.submissions.allSatisfy {
            $0.order.parity == .bottom
                && $0.order.confidence == .signaled
                && $0.order.source == .parser
        })

        harness.passthrough.completePending()
        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)
        harness.probe.completeFirst(.success(ContentProbeSample(
            combRatio: 0,
            motionRatio: 0,
            sampleCount: 2_304
        )))
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testProcessingAdmissionFloorRejectsWholeOldSuccessAndFailureBeforeEffects()
        throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        harness.passthrough.setAutomaticallyCompletes(false)
        for id in 10...13 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        XCTAssertTrue(harness.passthrough.pendingAccessUnitIDs.contains(10))
        XCTAssertTrue(harness.passthrough.pendingAccessUnitIDs.contains(11))

        harness.coordinator.installProcessingAdmissionFloor(
            generation: generation,
            minimumAccessUnitID: 20,
            minimumOutputPTS: CMTime(value: 20, timescale: 25)
        )
        let failureIndex = VideoDropSource.deinterlaceFailure.rawValue
        let failuresBefore = harness.metrics.snapshot(window: .seconds(60))
            .videoDropCountsBySource[failureIndex]
        harness.passthrough.completePending(
            accessUnitID: 10,
            with: .structuralFailure(.commandExecution)
        )
        harness.passthrough.completePending(accessUnitIDs: [11])

        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)
        XCTAssertEqual(
            harness.metrics.snapshot(window: .seconds(60))
                .videoDropCountsBySource[failureIndex],
            failuresBefore
        )
    }

    func testProcessingAdmissionFloorFiltersMixedLegalCompletionFrameByFrame() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        harness.passthrough.setAutomaticallyCompletes(false)
        harness.coordinator.installProcessingAdmissionFloor(
            generation: generation,
            minimumAccessUnitID: 20,
            minimumOutputPTS: CMTime(value: 20, timescale: 25)
        )
        for id in 20...22 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        XCTAssertTrue(harness.passthrough.pendingAccessUnitIDs.contains(20))
        let source = try decodedFrame(
            id: 20,
            generation: generation,
            parser: unknownParser(sourcePTS90k: 72_000)
        )
        let mixed = [
            presentationFrame(
                from: source,
                sourceAccessUnitID: 19,
                presentationTimeStamp: CMTime(value: 21, timescale: 25)
            ),
            presentationFrame(
                from: source,
                sourceAccessUnitID: 20,
                presentationTimeStamp: CMTime(value: 20, timescale: 25)
            ),
            presentationFrame(
                from: source,
                sourceAccessUnitID: 21,
                presentationTimeStamp: CMTime(value: 19, timescale: 25)
            ),
            presentationFrame(
                from: source,
                sourceAccessUnitID: 22,
                presentationTimeStamp: CMTime(value: 22, timescale: 25),
                generation: MediaGeneration(rawValue: generation.rawValue + 1)
            ),
        ]
        harness.passthrough.completePending(
            accessUnitID: 20,
            with: .produced(VideoProcessingFrameBatch(
                first: mixed[0],
                remaining: Array(mixed.dropFirst())
            ))
        )

        XCTAssertEqual(harness.host.deliveredFrames.map(\.sourceAccessUnitID), [20])
    }

    func testProcessingAdmissionFloorPreservesSecondFieldThatCrossesFloor() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        harness.passthrough.setAutomaticallyCompletes(false)
        let floorPTS = CMTime(value: 41, timescale: 50)
        harness.coordinator.installProcessingAdmissionFloor(
            generation: generation,
            minimumAccessUnitID: 20,
            minimumOutputPTS: floorPTS
        )
        for id in 20...22 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        let source = try decodedFrame(
            id: 20,
            generation: generation,
            parser: unknownParser(sourcePTS90k: 72_000)
        )
        let firstField = presentationFrame(
            from: source,
            sourceAccessUnitID: 20,
            presentationTimeStamp: CMTime(value: 40, timescale: 50)
        )
        let secondField = presentationFrame(
            from: source,
            sourceAccessUnitID: 20,
            presentationTimeStamp: CMTime(value: 42, timescale: 50)
        )

        harness.passthrough.completePending(
            accessUnitID: 20,
            with: .produced(VideoProcessingFrameBatch(
                first: firstField,
                remaining: [secondField]
            ))
        )

        XCTAssertEqual(harness.host.deliveredFrames.map(\.presentationTimeStamp), [
            secondField.presentationTimeStamp,
        ])
    }

    func testProcessingAdmissionFloorSurvivesRouteChangeIsReplacedAndClearsOnGeneration()
        throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        var generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        harness.passthrough.setAutomaticallyCompletes(false)
        harness.coordinator.installProcessingAdmissionFloor(
            generation: generation,
            minimumAccessUnitID: 20,
            minimumOutputPTS: .zero
        )
        for id in 10...12 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: progressiveParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        XCTAssertEqual(harness.coordinator.route, .bypass)
        harness.passthrough.completePending(accessUnitIDs: [10])
        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)

        harness.coordinator.installProcessingAdmissionFloor(
            generation: generation,
            minimumAccessUnitID: 13,
            minimumOutputPTS: .zero
        )
        for id in 13...15 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: progressiveParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        harness.passthrough.completePending(accessUnitIDs: [13])
        XCTAssertEqual(harness.host.deliveredFrames.map(\.sourceAccessUnitID), [13])

        let deliveredBeforeGenerationChange = harness.host.deliveredFrames.count
        harness.coordinator.beginDiscontinuity()
        generation = harness.host.generation
        harness.coordinator.installFormatForCurrentGeneration(
            try PlaybackFakeMedia.videoFormat()
        )
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        for id in 5...7 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        harness.passthrough.completePending(accessUnitIDs: [5])
        XCTAssertEqual(
            harness.host.deliveredFrames.dropFirst(deliveredBeforeGenerationChange)
                .map(\.sourceAccessUnitID),
            [5]
        )
    }

    func testProcessingFloorRejectsStructuralCompletionByPTSWithoutConsumingRecovery()
        throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        try startMetalAttempt(
            harness,
            generation: generation,
            randomAccessUnitID: 1,
            firstFrameID: 10
        )
        harness.coordinator.installProcessingAdmissionFloor(
            generation: generation,
            minimumAccessUnitID: 0,
            minimumOutputPTS: CMTime(value: 100, timescale: 25)
        )
        let dropsBefore = videoDropCount(.deinterlaceFailure, metrics: harness.metrics)

        XCTAssertTrue(harness.yadif.completeFirst(
            generation: generation,
            with: .structuralFailure(.commandExecution)
        ))

        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertEqual(harness.host.failures.count, 0)
        XCTAssertEqual(
            videoDropCount(.deinterlaceFailure, metrics: harness.metrics),
            dropsBefore
        )

        // A completion fenced by the PTS floor must not secretly consume the
        // structural bucket: two later admitted failures still recover, and
        // only the third admitted failure is terminal.
        for id in 101...105 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: interlacedParser(
                    parity: .top,
                    sourcePTS90k: UInt64(id * 3_600)
                )
            )))
        }
        XCTAssertTrue(harness.yadif.completeFirst(
            generation: generation,
            minimumAccessUnitID: 101,
            with: .structuralFailure(.commandExecution)
        ))
        var recoveryGeneration = harness.host.generation
        XCTAssertEqual(recoveryGeneration.rawValue, generation.rawValue + 1)

        for attempt in 0..<2 {
            try startMetalAttempt(
                harness,
                generation: recoveryGeneration,
                randomAccessUnitID: UInt64(200 + attempt),
                firstFrameID: UInt64(300 + attempt * 10)
            )
            XCTAssertTrue(harness.yadif.completeFirst(
                generation: recoveryGeneration,
                with: .structuralFailure(.commandExecution)
            ))
            if attempt == 0 {
                let nextGeneration = harness.host.generation
                XCTAssertEqual(
                    nextGeneration.rawValue,
                    recoveryGeneration.rawValue + 1
                )
                recoveryGeneration = nextGeneration
                XCTAssertTrue(harness.host.failures.isEmpty)
            } else {
                XCTAssertEqual(harness.host.generation, recoveryGeneration)
                XCTAssertEqual(harness.host.failures.count, 1)
            }
        }
    }
}
