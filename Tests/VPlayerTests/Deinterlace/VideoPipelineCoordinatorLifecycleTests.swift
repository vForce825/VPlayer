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

final class VideoPipelineCoordinatorLifecycleTests: XCTestCase, VideoCoordinatorTestSupport {
    func testAcceptedFrameThreadWarmupDoesNotConsumeRecoveryBudget() {
        var budget = VideoRecoveryBudget(maximumRecoveriesPerMediaEpoch: 2)
        for _ in 0..<32 { XCTAssertEqual(budget.observe(.acceptedPending), .none) }
        XCTAssertEqual(budget.recoveriesConsumed, 0)
        XCTAssertEqual(budget.observe(.produced), .none)
        XCTAssertEqual(budget.requestRecovery(for: .stall), .recover(.stall))
    }

    func testVideoRecoveryBudgetSharesFourTotalRecoveriesAndTwoStructuralRecoveries() {
        var budget = VideoRecoveryBudget(
            maximumRecoveriesPerMediaEpoch: 4,
            maximumStructuralRecoveriesPerMediaEpoch: 2
        )

        XCTAssertEqual(budget.requestRecovery(for: .stall), .recover(.stall))
        budget.beginDecoderAttempt()
        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .recover(.processingStructural)
        )
        budget.beginDecoderAttempt()
        XCTAssertEqual(
            budget.requestRecovery(for: .sessionFailure),
            .recover(.sessionFailure)
        )
        budget.beginDecoderAttempt()
        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .recover(.processingStructural)
        )
        budget.beginDecoderAttempt()

        XCTAssertEqual(
            budget.requestRecovery(for: .noFrame),
            .exhausted(.noFrame)
        )
        XCTAssertEqual(budget.recoveriesConsumed, 4)
        XCTAssertEqual(budget.structuralRecoveriesConsumed, 2)
    }

    func testVideoRecoveryBudgetStructuralBucketExhaustsBeforeSharedTotal() {
        var budget = VideoRecoveryBudget(
            maximumRecoveriesPerMediaEpoch: 4,
            maximumStructuralRecoveriesPerMediaEpoch: 2
        )

        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .recover(.processingStructural)
        )
        budget.beginDecoderAttempt()
        XCTAssertEqual(budget.observe(.produced), .none)
        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .recover(.processingStructural)
        )
        budget.beginDecoderAttempt()
        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .exhausted(.processingStructural)
        )
        XCTAssertEqual(budget.recoveriesConsumed, 2)
        XCTAssertEqual(budget.structuralRecoveriesConsumed, 2)
    }

    func testVideoRecoveryBudgetDoesNotDoubleChargeAnInflightStructuralRecovery() {
        var budget = VideoRecoveryBudget(
            maximumRecoveriesPerMediaEpoch: 4,
            maximumStructuralRecoveriesPerMediaEpoch: 2
        )

        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .recover(.processingStructural)
        )
        for _ in 0..<8 {
            XCTAssertEqual(
                budget.requestRecovery(for: .processingStructural),
                .none
            )
        }
        XCTAssertEqual(budget.recoveriesConsumed, 1)
        XCTAssertEqual(budget.structuralRecoveriesConsumed, 1)
    }

    func testVideoRecoveryBudgetTriggersOneRecoveryPerDecoderAttemptAtTwelveNoFrames() {
        var budget = VideoRecoveryBudget(maximumRecoveriesPerMediaEpoch: 3)

        for _ in 0..<11 {
            XCTAssertEqual(budget.observe(.noFrame), .none)
        }
        XCTAssertEqual(budget.observe(.noFrame), .recover(.noFrame))

        // One decoder attempt is one incident. Late completions from that
        // attempt cannot consume another recovery while its transition is in
        // flight.
        for _ in 0..<24 {
            XCTAssertEqual(budget.observe(.noFrame), .none)
        }
        XCTAssertEqual(budget.observe(.cancelled), .none)
        XCTAssertEqual(budget.recoveriesConsumed, 1)

        budget.beginDecoderAttempt()
        for _ in 0..<11 {
            XCTAssertEqual(budget.observe(.noFrame), .none)
        }
        XCTAssertEqual(budget.observe(.noFrame), .recover(.noFrame))
        XCTAssertEqual(budget.recoveriesConsumed, 2)

        // A real output also resets a partial streak within the current
        // decoder attempt, but never replenishes the media-epoch total.
        budget.beginDecoderAttempt()
        for _ in 0..<8 {
            XCTAssertEqual(budget.observe(.noFrame), .none)
        }
        XCTAssertEqual(budget.observe(.produced), .none)
        for _ in 0..<11 {
            XCTAssertEqual(budget.observe(.noFrame), .none)
        }
        XCTAssertEqual(budget.observe(.noFrame), .recover(.noFrame))
        XCTAssertEqual(budget.recoveriesConsumed, 3)
    }

    func testVideoRecoveryBudgetIsSharedAcrossNoFrameStallAndSessionFailurePerMediaEpoch() {
        var budget = VideoRecoveryBudget(maximumRecoveriesPerMediaEpoch: 3)

        XCTAssertEqual(budget.requestRecovery(for: .stall), .recover(.stall))
        budget.beginDecoderAttempt()
        XCTAssertEqual(budget.observe(.produced), .none)
        XCTAssertEqual(
            budget.requestRecovery(for: .sessionFailure),
            .recover(.sessionFailure)
        )
        budget.beginDecoderAttempt()
        for _ in 0..<11 {
            XCTAssertEqual(budget.observe(.noFrame), .none)
        }
        XCTAssertEqual(budget.observe(.noFrame), .recover(.noFrame))
        XCTAssertEqual(budget.recoveriesConsumed, 3)

        budget.beginDecoderAttempt()
        XCTAssertEqual(
            budget.requestRecovery(for: .stall),
            .exhausted(.stall)
        )
        XCTAssertEqual(budget.observe(.produced), .none)
        XCTAssertEqual(budget.recoveriesConsumed, 3)

        budget.beginMediaEpoch()
        XCTAssertEqual(budget.recoveriesConsumed, 0)
        XCTAssertEqual(budget.structuralRecoveriesConsumed, 0)
        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .recover(.processingStructural)
        )
        budget.beginDecoderAttempt()
        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .recover(.processingStructural)
        )
        XCTAssertEqual(budget.structuralRecoveriesConsumed, 2)
        budget.beginDecoderAttempt()
        XCTAssertEqual(
            budget.requestRecovery(for: .processingStructural),
            .exhausted(.processingStructural)
        )

        budget.beginMediaEpoch()
        XCTAssertEqual(
            budget.requestRecovery(for: .sessionFailure),
            .recover(.sessionFailure)
        )
    }

    func testInitialFormatWaitsForIDRAndUnknownRawPresentationDoesNotWaitForProbe() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation

        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: false
        ))
        XCTAssertFalse(harness.decoder.snapshot().contains { operation in
            if case .decode = operation { return true }
            return false
        })

        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: generation,
            randomAccess: true
        ))
        let startupOperations = harness.decoder.snapshot().suffix(2)
        XCTAssertTrue(startupOperations.contains { operation in
            guard case let .transitionConfigure(_, configuredGeneration) = operation else {
                return false
            }
            return configuredGeneration == generation
        })
        XCTAssertTrue(startupOperations.contains(
            .decode(2, generation, ._EnableAsynchronousDecompression)
        ))

        for id in 10...12 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }

        XCTAssertEqual(harness.coordinator.route, .rawWhileClassifying)
        XCTAssertFalse(harness.coordinator.isClassificationResolved)
        XCTAssertEqual(harness.coordinator.requiredVideoFrameCount, 1)
        XCTAssertEqual(harness.probe.pendingCount, 1)
        XCTAssertEqual(harness.host.deliveredFrames.count, 1)
        XCTAssertTrue(harness.yadif.submissions.isEmpty)
    }

    func testInitialRandomAccessPreparesDecoderBeforeConfiguration() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        harness.trace.removeAll()
        let generation = harness.host.generation

        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 3,
            generation: generation,
            randomAccess: true
        )))

        let trace = harness.trace.values
        let preparation = try XCTUnwrap(trace.firstIndex(of: "decoder.prepare:3"))
        let configuration = try XCTUnwrap(trace.firstIndex(
            of: "decoder.transition.configure:\(generation.rawValue)"
        ))
        XCTAssertLessThan(preparation, configuration)
    }

    func testInterlacedStartupWaitsForSecondRandomAccessGOP() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation

        func interlacedUnit(id: UInt64, randomAccess: Bool) throws
            -> CompressedVideoAccessUnit {
            let base = try PlaybackFakeMedia.accessUnit(
                id: id,
                generation: generation,
                randomAccess: randomAccess
            )
            return CompressedVideoAccessUnit(
                id: base.id,
                sampleBuffer: base.sampleBuffer,
                generation: base.generation,
                isRandomAccess: randomAccess,
                parserMetadata: VideoParserMetadata(
                    fieldOrder: .tt,
                    pictureStructure: .frame,
                    isInterlaced: true,
                    repeatFirstField: false,
                    topFieldFirst: true,
                    sourcePTS90k: nil
                )
            )
        }

        XCTAssertFalse(harness.coordinator.handle(accessUnit: try interlacedUnit(
            id: 10, randomAccess: true
        )))
        XCTAssertFalse(harness.coordinator.handle(accessUnit: try interlacedUnit(
            id: 11, randomAccess: false
        )))
        XCTAssertFalse(harness.decoder.snapshot().contains { operation in
            if case .transitionConfigure = operation { return true }
            return false
        })

        XCTAssertTrue(harness.coordinator.handle(accessUnit: try interlacedUnit(
            id: 12, randomAccess: true
        )))
        XCTAssertTrue(harness.decoder.snapshot().contains(
            .decode(12, generation, ._EnableAsynchronousDecompression)
        ))
    }

    func testHLSInterlacedStartupKeepsFirstRandomAccessGOP() throws {
        let admission = CoordinatorAtomicAdmission(results: [])
        let harness = makeHarness(atomicEncodingAdmission: admission)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        let base = try PlaybackFakeMedia.accessUnit(
            id: 13,
            generation: generation,
            randomAccess: true
        )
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

        XCTAssertTrue(harness.coordinator.handle(accessUnit: firstRandomAccess))
        XCTAssertTrue(harness.decoder.snapshot().contains(
            .decode(13, generation, ._EnableAsynchronousDecompression)
        ))
    }

    func testConfigureTransitionRetainsTriggeringRandomAccessUntilMatchingCompletion() throws {
        let harness = makeHarness(automaticallyCompletesTransitions: false)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        let initialInvalidation = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionInvalidate(token) = operation else { return nil }
            return token
        }.last)
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: initialInvalidation,
            outcome: .completed
        ))
        let baselineCloseCount = harness.host.operations.filter { $0 == "close" }.count
        let baselineOpenCount = harness.host.operations.filter { $0 == "open" }.count

        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 41,
            generation: generation,
            randomAccess: true
        )))

        let token = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionConfigure(token, configuredGeneration) = operation,
                  configuredGeneration == generation else { return nil }
            return token
        }.last)
        XCTAssertFalse(harness.decoder.snapshot().contains { operation in
            guard case let .decode(id, _, _) = operation else { return false }
            return id == 41
        })
        XCTAssertEqual(
            harness.host.operations.filter { $0 == "close" }.count,
            baselineCloseCount + 1
        )

        harness.coordinator.handle(decoder: .transitionCompleted(
            token: VideoDecoderTransitionToken(),
            outcome: .completed
        ))
        XCTAssertFalse(harness.decoder.snapshot().contains { operation in
            guard case let .decode(id, _, _) = operation else { return false }
            return id == 41
        })
        XCTAssertEqual(
            harness.host.operations.filter { $0 == "open" }.count,
            baselineOpenCount
        )

        harness.coordinator.handle(decoder: .transitionCompleted(
            token: token,
            outcome: .completed
        ))
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: token,
            outcome: .completed
        ))

        XCTAssertEqual(harness.decoder.snapshot().filter { operation in
            guard case let .decode(id, decodedGeneration, _) = operation else {
                return false
            }
            return id == 41 && decodedGeneration == generation
        }.count, 1)
        XCTAssertEqual(
            harness.host.operations.filter { $0 == "open" }.count,
            baselineOpenCount + 1
        )
    }

    func testWithheldConfigureTransitionTimesOutOnceRejectsRetainedRandomAccessAndFencesLateCompletion() throws {
        let scheduler = ManualCoordinatorTransitionDeadlineScheduler()
        let harness = makeHarness(
            automaticallyCompletesTransitions: false,
            transitionDeadlineScheduler: scheduler.schedule
        )
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        let invalidationToken = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionInvalidate(token) = operation else { return nil }
            return token
        }.last)
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: invalidationToken,
            outcome: .completed
        ))
        XCTAssertTrue(scheduler.fireNext(), "cancelled invalidation deadline remains a fenced ticket")
        XCTAssertTrue(harness.host.failures.isEmpty)

        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 42,
            generation: generation,
            randomAccess: true
        )))
        let configureToken = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionConfigure(token, configuredGeneration) = operation,
                  configuredGeneration == generation else { return nil }
            return token
        }.last)
        let openCount = harness.host.operations.filter { $0 == "open" }.count

        XCTAssertTrue(scheduler.fireNext())
        XCTAssertEqual(harness.host.failures.map(\.0), [.videoDecoderTransitionTimeout])
        XCTAssertEqual(harness.host.failures.map(\.1), [generation])
        XCTAssertEqual(harness.host.submissionRejections.map(\.0), [42])
        XCTAssertFalse(harness.coordinator.isDecoderTransitionPending)

        harness.coordinator.handle(decoder: .transitionCompleted(
            token: configureToken,
            outcome: .completed
        ))
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: configureToken,
            outcome: .completed
        ))
        XCTAssertEqual(harness.host.failures.count, 1)
        XCTAssertEqual(harness.host.submissionRejections.count, 1)
        XCTAssertEqual(harness.host.operations.filter { $0 == "open" }.count, openCount)
    }

    func testWithheldInvalidationTimesOutOnceAndStopCancelsItsDeadline() throws {
        let scheduler = ManualCoordinatorTransitionDeadlineScheduler()
        let harness = makeHarness(
            automaticallyCompletesTransitions: false,
            transitionDeadlineScheduler: scheduler.schedule
        )
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let token = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionInvalidate(token) = operation else { return nil }
            return token
        }.last)

        XCTAssertTrue(scheduler.fireNext())
        XCTAssertEqual(harness.host.failures.map(\.0), [.videoDecoderTransitionTimeout])
        XCTAssertFalse(harness.coordinator.isDecoderTransitionPending)
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: token,
            outcome: .completed
        ))
        XCTAssertEqual(harness.host.failures.count, 1)
        XCTAssertFalse(harness.host.operations.contains("open"))

        let stoppedScheduler = ManualCoordinatorTransitionDeadlineScheduler()
        let stopped = makeHarness(
            automaticallyCompletesTransitions: false,
            transitionDeadlineScheduler: stoppedScheduler.schedule
        )
        stopped.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        stopped.coordinator.stop(emergency: true)
        XCTAssertTrue(stoppedScheduler.fireNext())
        XCTAssertTrue(stopped.host.failures.isEmpty)
    }

    func testTrueFormatAndRecoveryInvalidationWaitForMatchingCompletionBeforeAdmission() throws {
        let harness = makeHarness(automaticallyCompletesTransitions: false)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let firstGeneration = harness.host.generation
        let firstInvalidation = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionInvalidate(token) = operation else { return nil }
            return token
        }.last)
        XCTAssertFalse(harness.host.operations.contains("open"))
        XCTAssertFalse(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 50,
            generation: firstGeneration,
            randomAccess: true
        )))

        harness.coordinator.handle(decoder: .transitionCompleted(
            token: VideoDecoderTransitionToken(),
            outcome: .completed
        ))
        XCTAssertFalse(harness.host.operations.contains("open"))
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: firstInvalidation,
            outcome: .completed
        ))
        XCTAssertEqual(harness.host.operations.filter { $0 == "open" }.count, 1)

        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 51,
            generation: firstGeneration,
            randomAccess: true
        )))
        let configurationToken = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionConfigure(token, generation) = operation,
                  generation == firstGeneration else { return nil }
            return token
        }.last)
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: configurationToken,
            outcome: .completed
        ))
        XCTAssertEqual(harness.decoder.snapshot().filter {
            guard case let .decode(id, _, _) = $0 else { return false }
            return id == 51
        }.count, 1)

        harness.decoder.decodeFailures = [.backpressureTimeout]
        XCTAssertFalse(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 52,
            generation: firstGeneration,
            randomAccess: false
        )))
        let recoveryGeneration = harness.host.generation
        XCTAssertGreaterThan(recoveryGeneration, firstGeneration)
        let recoveryInvalidation = try XCTUnwrap(harness.decoder.snapshot().compactMap {
            operation -> VideoDecoderTransitionToken? in
            guard case let .transitionInvalidate(token) = operation else { return nil }
            return token
        }.last)
        let opensBeforeRecoveryCompletion = harness.host.operations.filter { $0 == "open" }.count
        XCTAssertFalse(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 53,
            generation: recoveryGeneration,
            randomAccess: true
        )))
        harness.coordinator.handle(decoder: .transitionCompleted(
            token: recoveryInvalidation,
            outcome: .completed
        ))
        XCTAssertEqual(
            harness.host.operations.filter { $0 == "open" }.count,
            opensBeforeRecoveryCompletion + 1
        )
    }

    func testHandleReturnsTrueOnlyWhenAccessUnitReachesDecoder() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation

        XCTAssertFalse(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: false
        )))
        XCTAssertFalse(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: MediaGeneration(rawValue: generation.rawValue - 1),
            randomAccess: true
        )))
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 3,
            generation: generation,
            randomAccess: true
        )))

        harness.decoder.decodeFailures = [.badData(kVTVideoDecoderBadDataErr)]
        XCTAssertFalse(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 4,
            generation: generation,
            randomAccess: false
        )))
    }

    func testSubmissionCompletionDoesNotChangeCoordinatorState() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        let operations = harness.decoder.snapshot()
        let hostOperations = harness.host.operations

        harness.coordinator.handle(decoder: .submissionCompleted(
            accessUnitID: 9,
            generation: generation
        ))

        XCTAssertEqual(harness.decoder.snapshot(), operations)
        XCTAssertEqual(harness.host.operations, hostOperations)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testNormalAndEmergencyStopOnlyEnqueueNonblockingDecoderTransitions() throws {
        let normal = makeHarness()
        normal.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let normalGeneration = normal.host.generation
        normal.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: normalGeneration,
            randomAccess: true
        ))
        normal.trace.removeAll()
        normal.coordinator.stop(emergency: false)
        normal.coordinator.stop(emergency: false)
        XCTAssertEqual(normal.trace.values, [
            "host.close",
            "decoder.transition.drainAndInvalidate",
        ])
        XCTAssertEqual(normal.host.generation, normalGeneration)

        let emergency = makeHarness()
        emergency.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let oldGeneration = emergency.host.generation
        emergency.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: oldGeneration,
            randomAccess: true
        ))
        emergency.trace.removeAll()
        emergency.coordinator.stop(emergency: true)
        let newGeneration = emergency.host.generation
        XCTAssertEqual(newGeneration.rawValue, oldGeneration.rawValue + 1)
        XCTAssertEqual(emergency.trace.values, [
            "host.close",
            "host.advance:\(newGeneration.rawValue)",
            "host.reset:\(newGeneration.rawValue):1",
            "decoder.transition.invalidate",
        ])
    }

    func testNormalStopDropsPendingProcessorAndProbeCompletions() throws {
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
        XCTAssertEqual(harness.probe.pendingCount, 1)

        harness.coordinator.stop(emergency: false)
        harness.passthrough.completePending()
        harness.probe.completeFirst(.success(ContentProbeSample(
            combRatio: 0.2,
            motionRatio: 0.2,
            sampleCount: 2_304
        )))

        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)
        XCTAssertEqual(harness.coordinator.route, .rawWhileClassifying)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testFatalDecoderFailureIsTerminal() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        harness.coordinator.handle(decoder: harness.fatalFailureEvent(
            .sessionCreate(-81),
            generation: generation
        ))

        XCTAssertEqual(harness.host.failures.map(\.0), [.videoDecoderFailure(.sessionCreate(-81))])
        XCTAssertEqual(harness.host.failures.map(\.1), [generation])
    }

    func testRecoverableDecoderFailureDropsOnlyThatFrame() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        harness.coordinator.handle(decoder: harness.recoverableFailureEvent(
            .badData(kVTVideoDecoderBadDataErr),
            generation: generation
        ))
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: generation,
            randomAccess: false
        ))

        XCTAssertTrue(harness.host.failures.isEmpty)
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertEqual(
            harness.decoder.snapshot().last,
            .decode(2, generation, ._EnableAsynchronousDecompression)
        )
    }

    func testRecoverableSynchronousDecodeFailureDropsOnlyThatAccessUnit() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        harness.decoder.decodeFailures = [
            .badData(kVTVideoDecoderReferenceMissingErr),
        ]

        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: generation,
            randomAccess: false
        ))
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 3,
            generation: generation,
            randomAccess: false
        ))

        XCTAssertTrue(harness.host.failures.isEmpty)
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertEqual(
            harness.decoder.snapshot().last,
            .decode(3, generation, ._EnableAsynchronousDecompression)
        )
    }

    func testSessionMalfunctionRebuildsTheDecoderInsteadOfDroppingEveryFrame() throws {
        for status in [
            kVTVideoDecoderMalfunctionErr,
            kVTSessionMalfunctionErr,
            kVTVideoDecoderNotAvailableNowErr,
            kVTVideoDecoderRemovedErr,
            kVTInvalidSessionErr,
        ] {
            let harness = makeHarness()
            harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
            let oldGeneration = harness.host.generation
            harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
                id: 1,
                generation: oldGeneration,
                randomAccess: true
            ))
            harness.decoder.decodeFailures = [.malfunction(status)]

            harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
                id: 2,
                generation: oldGeneration,
                randomAccess: false
            ))

            // A malfunctioning session fails every later submission the same way,
            // so counting this as one more dropped frame froze video for good
            // while access units kept arriving.
            XCTAssertGreaterThan(harness.host.generation, oldGeneration)
            XCTAssertTrue(harness.host.failures.isEmpty)
            XCTAssertTrue(harness.decoder.snapshot().last.map { operation in
                if case .transitionInvalidate = operation { return true }
                return false
            } ?? false)
        }
    }

    func testUnrecoverableSessionMalfunctionIsReportedRatherThanRestartedForever() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        var identifier: UInt64 = 1
        for _ in 0...8 where harness.host.failures.isEmpty {
            harness.decoder.decodeFailures = [.malfunction(kVTVideoDecoderMalfunctionErr)]
            harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
                id: identifier,
                generation: harness.host.generation,
                randomAccess: true
            ))
            identifier += 1
        }

        // Restarting is bounded: a session that never comes back has to surface
        // as a real failure instead of silently discarding every frame.
        XCTAssertFalse(harness.host.failures.isEmpty)
    }

    func testDecodeBackpressureTimeoutRebuildsAtNextRandomAccessWithoutDrainingStalledSession() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let oldGeneration = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: oldGeneration,
            randomAccess: true
        ))
        harness.decoder.decodeFailures = [.backpressureTimeout]

        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: oldGeneration,
            randomAccess: false
        ))

        let newGeneration = harness.host.generation
        XCTAssertGreaterThan(newGeneration, oldGeneration)
        XCTAssertTrue(harness.host.failures.isEmpty)
        XCTAssertEqual(harness.host.operations.suffix(4), [
            "close",
            "advance:\(newGeneration.rawValue)",
            "reset:\(newGeneration.rawValue):1",
            "open",
        ])
        let recoveryOperations = harness.decoder.snapshot().suffix(2)
        XCTAssertTrue(recoveryOperations.contains(
            .decode(2, oldGeneration, ._EnableAsynchronousDecompression)
        ))
        XCTAssertTrue(recoveryOperations.contains { operation in
            if case .transitionInvalidate = operation { return true }
            return false
        })

        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 3,
            generation: newGeneration,
            randomAccess: false
        ))
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 4,
            generation: newGeneration,
            randomAccess: true
        ))

        let replacementOperations = harness.decoder.snapshot().suffix(2)
        XCTAssertTrue(replacementOperations.contains { operation in
            guard case let .transitionConfigure(_, configuredGeneration) = operation else {
                return false
            }
            return configuredGeneration == newGeneration
        })
        XCTAssertTrue(replacementOperations.contains(
            .decode(4, newGeneration, ._EnableAsynchronousDecompression)
        ))
    }

    func testLegacyCodecBadDataSynchronousFailureDropsOnlyThatAccessUnit() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        harness.decoder.decodeFailures = [.badData(-8_969)]

        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: generation,
            randomAccess: false
        ))
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 3,
            generation: generation,
            randomAccess: false
        ))

        XCTAssertTrue(harness.host.failures.isEmpty)
        XCTAssertEqual(
            harness.decoder.snapshot().last,
            .decode(3, generation, ._EnableAsynchronousDecompression)
        )
    }

    func testObservedPositiveStatusSynchronousFailureDropsOnlyThatAccessUnit() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        harness.decoder.decodeFailures = [.badData(1)]

        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: generation,
            randomAccess: false
        ))
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 3,
            generation: generation,
            randomAccess: false
        ))

        XCTAssertTrue(harness.host.failures.isEmpty)
        XCTAssertEqual(
            harness.decoder.snapshot().last,
            .decode(3, generation, ._EnableAsynchronousDecompression)
        )
    }

    func testLegacyCodecBadDataDrainFailureDoesNotBlockADiscontinuityReset() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        var generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
            id: 10,
            generation: generation,
            parser: interlacedParser(parity: .top, sourcePTS90k: 36_000)
        )))
        harness.decoder.nextDrainOutcome = .failed(.badData(-8_969))
        let oldGeneration = generation

        harness.coordinator.beginDiscontinuity()

        generation = harness.host.generation
        XCTAssertEqual(generation.rawValue, oldGeneration.rawValue + 1)
        XCTAssertEqual(harness.coordinator.route, .rawWhileClassifying)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testLateAsynchronousYADIFCompletionDropsAfterAGenerationSwitch() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let oldGeneration = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: oldGeneration,
            randomAccess: true
        ))
        for id in 10...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: oldGeneration,
                parser: interlacedParser(
                    parity: .top,
                    sourcePTS90k: UInt64(id * 3_600)
                )
            )))
        }
        XCTAssertGreaterThan(harness.yadif.pendingCompletionCount, 0)
        let staleCompletionCount = harness.yadif.pendingCompletionCount

        harness.coordinator.beginDiscontinuity()
        XCTAssertGreaterThan(harness.host.generation, oldGeneration)
        harness.yadif.completeAll()

        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)
        XCTAssertTrue(harness.host.failures.isEmpty)
        XCTAssertEqual(
            harness.metrics.snapshot(window: .seconds(60)).staleGenerationDropCount,
            UInt64(staleCompletionCount)
        )
    }

    func testCurrentStructuralFailurePreservesMetalRouteRebuildsOnceAndWaitsForRandomAccess()
        throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let oldGeneration = harness.host.generation
        try startMetalAttempt(
            harness,
            generation: oldGeneration,
            randomAccessUnitID: 1,
            firstFrameID: 10
        )
        let resetsBefore = harness.yadif.resets.count
        let invalidationsBefore = decoderInvalidationCount(harness.decoder.snapshot())

        XCTAssertTrue(harness.yadif.completeFirst(
            generation: oldGeneration,
            with: .structuralFailure(.commandExecution)
        ))

        let recoveryGeneration = harness.host.generation
        XCTAssertEqual(recoveryGeneration.rawValue, oldGeneration.rawValue + 1)
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertEqual(harness.coordinator.requiredVideoFrameCount, 2)
        XCTAssertEqual(harness.yadif.resets.count, resetsBefore + 1)
        XCTAssertEqual(
            decoderInvalidationCount(harness.decoder.snapshot()),
            invalidationsBefore + 1
        )
        XCTAssertTrue(harness.host.operations.contains(
            "reset:\(recoveryGeneration.rawValue):2"
        ))

        XCTAssertFalse(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: recoveryGeneration,
            randomAccess: false
        )))
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 3,
            generation: recoveryGeneration,
            randomAccess: true
        )))

        let failuresBeforeLateCompletion = harness.host.failures.count
        XCTAssertTrue(harness.yadif.completeFirst(
            generation: oldGeneration,
            with: .structuralFailure(.textureMapping)
        ))
        XCTAssertEqual(harness.host.generation, recoveryGeneration)
        XCTAssertEqual(harness.host.failures.count, failuresBeforeLateCompletion)
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
    }

    func testTwoStructuralRecoveriesThenThirdFailureIsTerminalExactlyOnce() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        var generation = harness.host.generation
        try startMetalAttempt(
            harness,
            generation: generation,
            randomAccessUnitID: 1,
            firstFrameID: 10
        )

        for attempt in 0..<2 {
            XCTAssertTrue(harness.yadif.completeFirst(
                generation: generation,
                with: .structuralFailure(.commandExecution)
            ))
            let nextGeneration = harness.host.generation
            XCTAssertEqual(nextGeneration.rawValue, generation.rawValue + 1)
            generation = nextGeneration
            try startMetalAttempt(
                harness,
                generation: generation,
                randomAccessUnitID: UInt64(100 + attempt),
                firstFrameID: UInt64(200 + attempt * 10)
            )
        }

        let invalidationsBeforeTerminal = decoderInvalidationCount(harness.decoder.snapshot())
        XCTAssertGreaterThanOrEqual(harness.yadif.pendingCompletionCount(for: generation), 2)
        XCTAssertTrue(harness.yadif.completeFirst(
            generation: generation,
            with: .structuralFailure(.commandExecution)
        ))
        XCTAssertEqual(harness.host.failures.count, 1)
        XCTAssertEqual(harness.host.failures.first?.0, .metalCommand("yadif.command.execution"))
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertEqual(
            decoderInvalidationCount(harness.decoder.snapshot()),
            invalidationsBeforeTerminal
        )
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)

        XCTAssertTrue(harness.yadif.completeFirst(
            generation: generation,
            with: .structuralFailure(.invalidSurface)
        ))
        XCTAssertEqual(harness.host.failures.count, 1)
        XCTAssertEqual(harness.host.generation, generation)
    }

    func testStaleGenerationStructuralCompletionHasNoRecoveryOrTerminalSideEffect() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let staleGeneration = harness.host.generation
        try startMetalAttempt(
            harness,
            generation: staleGeneration,
            randomAccessUnitID: 1,
            firstFrameID: 10
        )
        harness.coordinator.beginDiscontinuity()
        let currentGeneration = harness.host.generation
        let invalidationsBeforeCompletion = decoderInvalidationCount(harness.decoder.snapshot())
        let failuresBefore = videoDropCount(.deinterlaceFailure, metrics: harness.metrics)

        XCTAssertTrue(harness.yadif.completeFirst(
            generation: staleGeneration,
            with: .structuralFailure(.textureMapping)
        ))

        XCTAssertEqual(harness.host.generation, currentGeneration)
        XCTAssertEqual(
            decoderInvalidationCount(harness.decoder.snapshot()),
            invalidationsBeforeCompletion
        )
        XCTAssertEqual(
            videoDropCount(.deinterlaceFailure, metrics: harness.metrics),
            failuresBefore
        )
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testStaleRouteStructuralCompletionHasNoRecoveryOrTerminalSideEffect() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        for id in 10...11 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        harness.probe.completeFirst(.success(ContentProbeSample(
            combRatio: 0.2,
            motionRatio: 0.2,
            sampleCount: 2_304
        )))
        for id in 12...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertGreaterThan(harness.yadif.pendingCompletionCount(for: generation), 0)
        for id in 30...34 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: progressiveParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }
        XCTAssertEqual(harness.coordinator.route, .bypass)
        let invalidationsBeforeCompletion = decoderInvalidationCount(harness.decoder.snapshot())
        let failuresBefore = videoDropCount(.deinterlaceFailure, metrics: harness.metrics)

        XCTAssertTrue(harness.yadif.completeFirst(
            generation: generation,
            with: .structuralFailure(.shaderPipeline)
        ))

        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertEqual(
            decoderInvalidationCount(harness.decoder.snapshot()),
            invalidationsBeforeCompletion
        )
        XCTAssertEqual(
            videoDropCount(.deinterlaceFailure, metrics: harness.metrics),
            failuresBefore
        )
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testTransientDropMetricsDoNotDoubleCountQueuePressure() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        try startMetalAttempt(
            harness,
            generation: generation,
            randomAccessUnitID: 1,
            firstFrameID: 10
        )
        let queueBefore = videoDropCount(.deinterlaceQueueFull, metrics: harness.metrics)
        let failureBefore = videoDropCount(.deinterlaceFailure, metrics: harness.metrics)

        XCTAssertTrue(harness.yadif.completeFirst(
            generation: generation,
            with: .transientDrop(.queuePressure)
        ))
        XCTAssertEqual(
            videoDropCount(.deinterlaceQueueFull, metrics: harness.metrics),
            queueBefore
        )
        XCTAssertEqual(
            videoDropCount(.deinterlaceFailure, metrics: harness.metrics),
            failureBefore
        )

        XCTAssertTrue(harness.yadif.completeFirst(
            generation: generation,
            with: .transientDrop(.resourcePressure)
        ))
        XCTAssertEqual(
            videoDropCount(.deinterlaceFailure, metrics: harness.metrics),
            failureBefore + 1
        )
        XCTAssertEqual(harness.host.generation, generation)
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testConfiguredReorderDepthHandlesDeepBPyramidInMonotonicOrder() throws {
        let harness = makeHarness()
        harness.coordinator.replaceFormat(
            try PlaybackFakeMedia.videoFormat(),
            streamFieldOrder: .progressive,
            reorderDepth: 4
        )
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))

        let decodeOrderPTS: [UInt64] = [0, 28_800, 14_400, 7_200, 3_600, 10_800, 21_600, 18_000, 25_200]
        for (offset, pts90k) in decodeOrderPTS.enumerated() {
            let frame = try decodedFrame(
                id: UInt64(offset + 1),
                generation: generation,
                parser: progressiveParser(sourcePTS90k: pts90k)
            )
            harness.coordinator.handle(decoder: harness.frameEvent(frame))
        }
        let drained = expectation(description: "natural EOF drain completed")
        harness.coordinator.drainForNaturalEOF { outcome in
            XCTAssertEqual(outcome, .completed)
            drained.fulfill()
        }
        wait(for: [drained], timeout: 2)

        let deliveredPTS = harness.host.deliveredFrames.map { $0.presentationTimeStamp.value }
        XCTAssertEqual(
            deliveredPTS,
            [0, 3_600, 7_200, 10_800, 14_400, 18_000, 21_600, 25_200, 28_800]
        )
        XCTAssertTrue(harness.host.failures.isEmpty)
    }
}
