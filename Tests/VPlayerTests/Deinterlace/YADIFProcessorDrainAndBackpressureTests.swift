// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import Foundation
import Metal
import XCTest
@testable import VPlayerPlayback

final class YADIFProcessorDrainAndBackpressureTests: XCTestCase, YADIFProcessorTestSupport {
    func testMaximumThreeInflightJobsAndArbitraryCompletionResumeFIFOReadyWorkWithoutWait() throws {
        let harness = try makeHarness(
            maximumInFlight: 3,
            maximumPendingFrames: 4
        )
        for id in 1...6 {
            submit(try normalized(id: UInt64(id)), to: harness)
        }

        XCTAssertEqual(harness.queue.committedCount, 3)
        XCTAssertEqual(harness.queue.pendingSubmissionCount, 3)
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1, 2, 3])
        XCTAssertEqual(harness.queue.waitUntilCompletedCallCount, 0)
        XCTAssertEqual(harness.processor.metricsSnapshot.inFlightCount, 3)
        XCTAssertEqual(harness.processor.metricsSnapshot.pendingFrameCount, 3)

        let identifiers = harness.queue.submissionIdentifiers
        harness.queue.complete(identifier: identifiers[1], result: .completed)

        XCTAssertEqual(harness.queue.committedCount, 4)
        XCTAssertEqual(harness.queue.pendingSubmissionCount, 3)
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1, 2, 3, 4])
        XCTAssertEqual(harness.queue.waitUntilCompletedCallCount, 0)
        XCTAssertEqual(harness.processor.metricsSnapshot.inFlightCount, 3)

        harness.queue.complete(identifier: identifiers[0], result: .completed)
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1, 2, 3, 4, 5])
    }

    func testPendingOverflowDropsOldestEligibleUnsubmittedJobAndNeverInflightWork() throws {
        let clock = TestYADIFClock()
        clock.set(CMTime(value: 4, timescale: 25))
        let harness = try makeHarness(
            clock: clock,
            maximumInFlight: 3,
            maximumPendingFrames: 2
        )
        for id in 1...6 {
            submit(try normalized(id: UInt64(id)), to: harness)
        }

        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1, 2, 3])
        XCTAssertEqual(harness.drops.snapshot, [YADIFDropEvent(
            reason: .gpuQueueFull,
            sourceAccessUnitID: 4,
            presentationTimeStamp: CMTime(value: 3, timescale: 25)
        )])
        assertTransientDrop(
            harness.results.singleResult(for: 4),
            reason: .queuePressure
        )
        XCTAssertEqual(harness.results.results(for: 4).count, 1)
        XCTAssertEqual(harness.processor.metricsSnapshot.gpuQueueFullDropCount, 1)
        XCTAssertEqual(harness.processor.metricsSnapshot.pendingFrameCount, 2)
        XCTAssertEqual(harness.queue.waitUntilCompletedCallCount, 0)

        harness.queue.complete(
            identifier: try XCTUnwrap(harness.queue.submissionIdentifiers.last),
            result: .completed
        )
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1, 2, 3, 5])
        XCTAssertFalse(harness.queue.submittedSourceAccessUnitIDs.contains(4))
    }

    func testHLSTrySubmitRefusesBeforeQueuePressureAndAdmitsAfterGPUCompletion() throws {
        let harness = try makeHarness(maximumInFlight: 1, maximumPendingFrames: 1)
        let capacityReleased = expectation(description: "YADIF 容量已释放")
        harness.processor.installCapacityReleaseSink { capacityReleased.fulfill() }

        for id in 1...2 {
            XCTAssertEqual(
                harness.processor.trySubmit(normalized: try normalized(id: UInt64(id)), order: top) {
                    harness.results.record(id: UInt64(id), result: $0)
                },
                .accepted
            )
        }

        XCTAssertEqual(
            harness.processor.trySubmit(normalized: try normalized(id: 3), order: top) {
                harness.results.record(id: 3, result: $0)
            },
            .retry
        )
        XCTAssertTrue(harness.drops.snapshot.isEmpty)

        XCTAssertEqual(harness.queue.pendingSubmissionCount, 1)
        harness.queue.completeNext(.completed)
        wait(for: [capacityReleased], timeout: 2)

        XCTAssertEqual(
            harness.processor.trySubmit(normalized: try normalized(id: 3), order: top) {
                harness.results.record(id: 3, result: $0)
            },
            .accepted
        )
        XCTAssertTrue(harness.drops.snapshot.isEmpty)
    }

    func testHLSTrySubmitTreatsPausedSchedulerAsBackpressureWithoutDroppingFIFO() throws {
        let harness = try makeHarness(maximumInFlight: 1, maximumPendingFrames: 2)
        harness.processor.setSubmissionSchedulingPaused(true)

        for id in UInt64(1)...2 {
            XCTAssertEqual(
                harness.processor.trySubmit(normalized: try normalized(id: id), order: top) {
                    harness.results.record(id: id, result: $0)
                },
                .accepted
            )
        }
        XCTAssertEqual(harness.queue.pendingSubmissionCount, 0)
        XCTAssertEqual(
            harness.processor.trySubmit(normalized: try normalized(id: 3), order: top) {
                harness.results.record(id: 3, result: $0)
            },
            .retry,
            "原子编码桥暂停 YADIF 时，HLS 必须把完整 FIFO 留给上游重试"
        )
        XCTAssertTrue(harness.drops.snapshot.isEmpty)

        harness.processor.setSubmissionSchedulingPaused(false)
        XCTAssertEqual(harness.queue.pendingSubmissionCount, 1)
        harness.queue.completeNext(.completed)
        XCTAssertTrue(harness.drops.snapshot.isEmpty)
    }

    func testHLSTrySubmitRefusesWhenPendingCapacityIsReachedEvenIfGPUHasAvailableSlot() throws {
        let harness = try makeHarness(maximumInFlight: 1, maximumPendingFrames: 2)

        for id in 1...3 {
            XCTAssertEqual(
                harness.processor.trySubmit(normalized: try normalized(id: UInt64(id)), order: top) {
                    harness.results.record(id: UInt64(id), result: $0)
                },
                .accepted
            )
        }
        // At this point: Job 1 is on GPU (occupied = 1).
        // Job 2 is in readyJobs (readyJobs = 1, unemitted reference in window = 1 -> sum = 2 == maximumPendingFrames).
        // With maximumPendingFrames == 2, the pending queue is now full.
        // trySubmit must refuse Frame 4 because pending capacity has reached maximumPendingFrames.
        XCTAssertEqual(
            harness.processor.trySubmit(normalized: try normalized(id: 4), order: top) {
                harness.results.record(id: 4, result: $0)
            },
            .retry,
            "待处理帧数达到上限且已有 readyJob 时，必须返回 retry 施加背压"
        )
        XCTAssertTrue(harness.drops.snapshot.isEmpty)
    }

    // Raising the bound from the settings sheet has to help the stream already
    // playing, and lowering it has to shed down to the new bound rather than wait
    // for the next arrival to notice.
    func testPendingBoundChangesApplyToAProcessorThatIsAlreadyRunning() throws {
        let clock = TestYADIFClock()
        clock.set(CMTime(value: 4, timescale: 25))
        let harness = try makeHarness(
            clock: clock,
            maximumInFlight: 3,
            maximumPendingFrames: 2
        )
        harness.processor.setMaximumPendingFrames(6)
        for id in 1...8 {
            submit(try normalized(id: UInt64(id)), to: harness)
        }
        XCTAssertTrue(harness.drops.snapshot.isEmpty)
        XCTAssertEqual(harness.processor.metricsSnapshot.gpuQueueFullDropCount, 0)
        XCTAssertEqual(harness.processor.metricsSnapshot.pendingFrameCount, 5)

        harness.processor.setMaximumPendingFrames(2)
        XCTAssertEqual(harness.processor.metricsSnapshot.pendingFrameCount, 2)
        XCTAssertEqual(harness.processor.metricsSnapshot.gpuQueueFullDropCount, 3)

        // A bound below one would stall the deinterlacer outright.
        harness.processor.setMaximumPendingFrames(0)
        XCTAssertEqual(harness.processor.metricsSnapshot.pendingFrameCount, 2)
    }

    func testLateReadyJobsAreNotDroppedWithoutPendingPressure() throws {
        let clock = TestYADIFClock()
        clock.set(CMTime(value: 1_000, timescale: 1))
        let harness = try makeHarness(
            clock: clock,
            maximumInFlight: 3,
            maximumPendingFrames: 4
        )
        for id in 1...6 {
            submit(try normalized(id: UInt64(id)), to: harness)
        }

        XCTAssertTrue(harness.drops.snapshot.isEmpty)
        XCTAssertEqual(harness.processor.metricsSnapshot.gpuQueueFullDropCount, 0)
        XCTAssertEqual(harness.processor.metricsSnapshot.pendingFrameCount, 3)
    }

    func testPendingBoundIsImmediateWhileCommandSubmissionIsBlockedOutsideLock() throws {
        let submitter = BlockingYADIFCommandSubmitter()
        let results = YADIFProcessorResultRecorder()
        let drops = YADIFDropRecorder()
        let processor = try YADIFProcessor(
            commandSubmitter: submitter,
            surfacePool: ProgressiveSurfacePool(),
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 1,
            dropSink: { drops.record($0) }
        )
        processor.reset(to: generation)
        let frames = try (1...9).map { try normalized(id: UInt64($0)) }
        processor.submit(normalized: frames[0], order: top) {
            results.record(id: 1, result: $0)
        }

        let blockedSubmitReturned = expectation(description: "blocked command submit returned")
        let order = top
        DispatchQueue.global().async {
            processor.submit(normalized: frames[1], order: order) {
                results.record(id: 2, result: $0)
            }
            blockedSubmitReturned.fulfill()
        }
        XCTAssertTrue(submitter.waitUntilBlocked())

        for (index, frame) in frames[2...].enumerated() {
            processor.submit(normalized: frame, order: top) {
                results.record(id: UInt64(index + 3), result: $0)
            }
        }

        let pendingFrameCountWhileBlocked = processor.metricsSnapshot.pendingFrameCount
        let dropIDsWhileBlocked = drops.snapshot.map(\.sourceAccessUnitID)
        let resultCountsWhileBlocked = (UInt64(2)...8).map {
            results.results(for: $0).count
        }

        submitter.unblock()
        wait(for: [blockedSubmitReturned], timeout: 5)
        processor.reset(to: generation)
        submitter.completeNext(.completed)

        XCTAssertEqual(pendingFrameCountWhileBlocked, 1)
        XCTAssertEqual(dropIDsWhileBlocked, Array(UInt64(2)...8))
        XCTAssertEqual(resultCountsWhileBlocked, Array(repeating: 1, count: 7))
        for id in UInt64(2)...8 {
            assertTransientDrop(results.singleResult(for: id), reason: .queuePressure)
        }
        XCTAssertEqual(results.results(for: 1).count, 1)
        XCTAssertEqual(results.results(for: 9).count, 1)
    }

    func testPendingBoundCountsReservedAttemptBeforeAndAfterResetWhileAllocationIsBlocked() throws {
        let queue = FakeMetalCommandQueue()
        let allocator = BlockingYADIFOutputAllocator()
        let results = YADIFProcessorResultRecorder()
        let drops = YADIFDropRecorder()
        let outputAllocator: YADIFOutputAllocator = { source in
            let pair = try allocator.allocate(matching: source.pixelBuffer)
            return YADIFAllocatedOutputs(first: pair.first, second: pair.second)
        }
        let processor = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            outputAllocator: outputAllocator,
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 1,
            dropSink: { drops.record($0) }
        )
        processor.reset(to: generation)
        let frames = try (1...9).map { try normalized(id: UInt64($0)) }
        processor.submit(normalized: frames[0], order: top) {
            results.record(id: 1, result: $0)
        }

        let blockedSubmitReturned = expectation(description: "blocked allocation submit returned")
        let order = top
        DispatchQueue.global().async {
            processor.submit(normalized: frames[1], order: order) {
                results.record(id: 2, result: $0)
            }
            blockedSubmitReturned.fulfill()
        }
        XCTAssertTrue(allocator.waitUntilBlocked())

        for (index, frame) in frames[2...4].enumerated() {
            processor.submit(normalized: frame, order: top) {
                results.record(id: UInt64(index + 3), result: $0)
            }
        }

        XCTAssertEqual(processor.metricsSnapshot.pendingFrameCount, 1)
        XCTAssertEqual(drops.snapshot.map(\.sourceAccessUnitID), [2, 3, 4])
        processor.reset(to: generation)
        XCTAssertEqual(results.results(for: 1).count, 1)
        XCTAssertEqual(results.results(for: 5).count, 1)

        for (index, frame) in frames[5...8].enumerated() {
            processor.submit(normalized: frame, order: top) {
                results.record(id: UInt64(index + 6), result: $0)
            }
        }
        XCTAssertEqual(processor.metricsSnapshot.pendingFrameCount, 1)
        XCTAssertEqual(drops.snapshot.map(\.sourceAccessUnitID), [2, 3, 4, 6, 7, 8])
        processor.reset(to: generation)
        XCTAssertEqual(results.results(for: 9).count, 1)

        allocator.unblock()
        wait(for: [blockedSubmitReturned], timeout: 5)
        XCTAssertEqual(queue.committedCount, 0)
        for id in UInt64(1)...9 {
            XCTAssertEqual(results.results(for: id).count, 1)
        }
    }

    func testDrainProcessesOneFrameTailActsAsBarrierAndRejectsSubmitsUntilReset() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        let barriers = YADIFDrainBarrierRecorder()
        submit(try normalized(id: 1), to: harness)
        harness.processor.drain { barriers.record(id: 100) }

        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1])
        XCTAssertTrue(harness.results.results(for: 1).isEmpty)
        XCTAssertEqual(barriers.count(for: 100), 0)

        submit(try normalized(id: 2), to: harness)
        assertCancelled(harness.results.singleResult(for: 2), reason: .draining)
        let identifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)
        harness.queue.complete(identifier: identifier, result: .completed)

        let tail = try producedFrames(harness.results.singleResult(for: 1))
        XCTAssertEqual(tail.count, 2)
        XCTAssertEqual(tail.map(\.sourceAccessUnitID), [1, 1])
        XCTAssertEqual(barriers.count(for: 100), 1)

        harness.processor.drain { barriers.record(id: 101) }
        XCTAssertEqual(barriers.count(for: 101), 1)

        let nextGeneration = MediaGeneration(rawValue: generation.rawValue + 1)
        harness.processor.reset(to: nextGeneration)
        submit(try normalized(id: 3, generation: nextGeneration), to: harness)
        XCTAssertTrue(harness.results.results(for: 3).isEmpty)
    }

    func testDuplicateNormalizedInstanceOwnsBothCompletionsExactlyOnceThroughDrain() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        let barriers = YADIFDrainBarrierRecorder()
        let frame = try normalized(id: 1)
        harness.processor.submit(normalized: frame, order: top) {
            harness.results.record(id: 101, result: $0)
        }
        harness.processor.submit(normalized: frame, order: top) {
            harness.results.record(id: 102, result: $0)
        }

        let firstResultBeforeDrain = harness.results.results(for: 101).first
        let secondResultCountBeforeDrain = harness.results.results(for: 102).count
        harness.processor.drain { barriers.record(id: 103) }
        harness.queue.completeNext(.completed)

        if let firstResultBeforeDrain {
            assertCancelled(firstResultBeforeDrain, reason: .referenceWindowDiscard)
        } else {
            XCTFail("first duplicate completion must close before drain")
        }
        XCTAssertEqual(secondResultCountBeforeDrain, 0)
        XCTAssertEqual(harness.queue.submittedSourceAccessUnitIDs, [1])
        XCTAssertEqual(try? producedFrames(harness.results.singleResult(for: 102)).count, 2)
        XCTAssertEqual(barriers.count(for: 103), 1)
        for id in UInt64(101)...102 {
            XCTAssertEqual(harness.results.results(for: id).count, 1)
        }
    }

    func testDuplicateNormalizedInstanceOwnsBothCompletionsExactlyOnceThroughReset() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        let frame = try normalized(id: 1)
        harness.processor.submit(normalized: frame, order: top) {
            harness.results.record(id: 101, result: $0)
        }
        harness.processor.submit(normalized: frame, order: top) {
            harness.results.record(id: 102, result: $0)
        }

        harness.processor.reset(to: generation)

        assertCancelled(
            harness.results.singleResult(for: 101),
            reason: .referenceWindowDiscard
        )
        assertCancelled(harness.results.singleResult(for: 102), reason: .reset)
        XCTAssertEqual(harness.results.results(for: 101).count, 1)
        XCTAssertEqual(harness.results.results(for: 102).count, 1)
        XCTAssertEqual(harness.queue.committedCount, 0)
    }

    func testSameInputKeyIncreasingTimestampsPopCompletionsInSubmissionOrder() throws {
        let submitter = ImmediateYADIFCommandSubmitter()
        let results = YADIFProcessorResultRecorder()
        let barriers = YADIFDrainBarrierRecorder()
        let processor = try YADIFProcessor(
            commandSubmitter: submitter,
            surfacePool: ProgressiveSurfacePool(),
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 2
        )
        processor.reset(to: generation)
        let first = try normalized(id: 1, pts: .zero)
        let laterTimestamp = CMTime(value: 1, timescale: 25)
        let later = NormalizedDecodedFrame(
            frame: first.frame,
            presentationTimeStamp: laterTimestamp,
            frameDuration: first.frameDuration,
            fieldDuration: first.fieldDuration,
            timingWasSynthesized: first.timingWasSynthesized,
            provenance: first.provenance
        )
        processor.submit(normalized: first, order: top) {
            results.record(id: 101, result: $0)
        }
        processor.submit(normalized: later, order: top) {
            results.record(id: 102, result: $0)
        }
        processor.drain { barriers.record(id: 103) }

        XCTAssertEqual(
            try? producedFrames(results.singleResult(for: 101)).first?.presentationTimeStamp,
            first.presentationTimeStamp
        )
        XCTAssertEqual(
            try? producedFrames(results.singleResult(for: 102)).first?.presentationTimeStamp,
            laterTimestamp
        )
        XCTAssertEqual(barriers.count(for: 103), 1)
        for id in UInt64(101)...102 {
            XCTAssertEqual(results.results(for: id).count, 1)
        }
    }

    func testSameInputKeyInvalidTimestampDiscardsBothCompletionsInSubmissionOrder() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        let valid = try normalized(id: 1)
        let invalid = NormalizedDecodedFrame(
            frame: valid.frame,
            presentationTimeStamp: .invalid,
            frameDuration: valid.frameDuration,
            fieldDuration: valid.fieldDuration,
            timingWasSynthesized: valid.timingWasSynthesized,
            provenance: valid.provenance
        )
        harness.processor.submit(normalized: valid, order: top) {
            harness.results.record(id: 101, result: $0)
        }
        harness.processor.submit(normalized: invalid, order: top) {
            harness.results.record(id: 102, result: $0)
        }

        assertCancelled(
            harness.results.singleResult(for: 101),
            reason: .referenceWindowDiscard
        )
        assertCancelled(
            harness.results.singleResult(for: 102),
            reason: .referenceWindowDiscard
        )
        XCTAssertEqual(harness.results.results(for: 101).count, 1)
        XCTAssertEqual(harness.results.results(for: 102).count, 1)
        XCTAssertEqual(harness.queue.committedCount, 0)
    }

    func testResetClosesReservedAttemptWhileAllocationIsBlockedAndFinalizeDoesNotResubmit() throws {
        let queue = FakeMetalCommandQueue()
        let allocator = BlockingYADIFOutputAllocator()
        let outputAllocator: YADIFOutputAllocator = { source in
            let pair = try allocator.allocate(matching: source.pixelBuffer)
            return YADIFAllocatedOutputs(first: pair.first, second: pair.second)
        }
        let results = YADIFProcessorResultRecorder()
        let processor = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            outputAllocator: outputAllocator,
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
        let order = top
        let submitReturned = expectation(description: "blocked submit returned")
        DispatchQueue.global().async {
            processor.submit(normalized: second, order: order) {
                results.record(id: 2, result: $0)
            }
            submitReturned.fulfill()
        }
        XCTAssertTrue(allocator.waitUntilBlocked())

        processor.reset(to: generation)

        assertCancelled(results.singleResult(for: 1), reason: .reset)
        assertCancelled(results.singleResult(for: 2), reason: .reset)
        XCTAssertEqual(results.results(for: 1).count, 1)
        XCTAssertEqual(results.results(for: 2).count, 1)
        XCTAssertEqual(processor.metricsSnapshot.submittedJobCount, 0)
        allocator.unblock()
        wait(for: [submitReturned], timeout: 5)
        XCTAssertEqual(queue.committedCount, 0)
        XCTAssertEqual(results.results(for: 1).count, 1)
        XCTAssertEqual(results.results(for: 2).count, 1)
    }

    func testDrainBarrierWaitsAcrossReservedAttemptAndCommittedCompletion() throws {
        let queue = FakeMetalCommandQueue()
        let allocator = BlockingYADIFOutputAllocator()
        let outputAllocator: YADIFOutputAllocator = { source in
            let pair = try allocator.allocate(matching: source.pixelBuffer)
            return YADIFAllocatedOutputs(first: pair.first, second: pair.second)
        }
        let results = YADIFProcessorResultRecorder()
        let barriers = YADIFDrainBarrierRecorder()
        let processor = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            outputAllocator: outputAllocator,
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 2
        )
        processor.reset(to: generation)
        let first = try normalized(id: 1)
        processor.submit(normalized: first, order: top) {
            results.record(id: 1, result: $0)
        }
        let drainReturned = expectation(description: "blocked drain returned")
        DispatchQueue.global().async {
            processor.drain { barriers.record(id: 100) }
            drainReturned.fulfill()
        }
        XCTAssertTrue(allocator.waitUntilBlocked())
        XCTAssertTrue(results.results(for: 1).isEmpty)
        XCTAssertEqual(barriers.count(for: 100), 0)

        allocator.unblock()
        wait(for: [drainReturned], timeout: 5)
        XCTAssertEqual(queue.committedCount, 1)
        XCTAssertEqual(barriers.count(for: 100), 0)

        queue.completeNext(.completed)
        XCTAssertEqual(try producedFrames(results.singleResult(for: 1)).count, 2)
        XCTAssertEqual(barriers.count(for: 100), 1)
    }

    func testResetDuringDrainWaitsForOldGPUCompletionAndOrdersSubmitBeforeBarrier() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        let events = YADIFLifecycleEventRecorder()
        let frame = try normalized(id: 1)
        harness.processor.submit(normalized: frame, order: top) { result in
            harness.results.record(id: 1, result: result)
            events.record("submit")
        }
        harness.processor.drain { events.record("drain") }
        let identifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)
        XCTAssertEqual(events.snapshot, [])

        harness.processor.reset(to: MediaGeneration(rawValue: generation.rawValue + 1))

        XCTAssertEqual(events.snapshot, [])
        harness.queue.complete(identifier: identifier, result: .completed)
        XCTAssertEqual(events.snapshot, ["submit", "drain"])
        assertCancelled(harness.results.singleResult(for: 1), reason: .reset)
    }

    func testResetDuringDrainWaitsUntilBlockedAllocatorRetiresBeforeBarrier() throws {
        let queue = FakeMetalCommandQueue()
        let allocator = BlockingYADIFOutputAllocator()
        let events = YADIFLifecycleEventRecorder()
        let results = YADIFProcessorResultRecorder()
        let outputAllocator: YADIFOutputAllocator = { source in
            let pair = try allocator.allocate(matching: source.pixelBuffer)
            return YADIFAllocatedOutputs(first: pair.first, second: pair.second)
        }
        let processor = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            outputAllocator: outputAllocator,
            clock: TestYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 2
        )
        processor.reset(to: generation)
        let frame = try normalized(id: 1)
        processor.submit(normalized: frame, order: top) { result in
            results.record(id: 1, result: result)
            events.record("submit")
        }
        let drainReturned = expectation(description: "drain returned after allocator")
        DispatchQueue.global().async {
            processor.drain { events.record("drain") }
            drainReturned.fulfill()
        }
        XCTAssertTrue(allocator.waitUntilBlocked())

        processor.reset(to: MediaGeneration(rawValue: generation.rawValue + 1))

        XCTAssertEqual(events.snapshot, ["submit"])
        allocator.unblock()
        wait(for: [drainReturned], timeout: 5)
        XCTAssertEqual(events.snapshot, ["submit", "drain"])
        XCTAssertEqual(queue.committedCount, 0)
        assertCancelled(results.singleResult(for: 1), reason: .reset)
    }

    func testOldDrainCutoffDoesNotWaitForNewGenerationWork() throws {
        let harness = try makeHarness(maximumInFlight: 2)
        let events = YADIFLifecycleEventRecorder()
        let oldFrame = try normalized(id: 1)
        harness.processor.submit(normalized: oldFrame, order: top) { result in
            harness.results.record(id: 1, result: result)
            events.record("old-submit")
        }
        harness.processor.drain { events.record("old-drain") }
        let oldIdentifier = try XCTUnwrap(harness.queue.submissionIdentifiers.first)

        let nextGeneration = MediaGeneration(rawValue: generation.rawValue + 1)
        harness.processor.reset(to: nextGeneration)
        for id in UInt64(2)...4 {
            submit(try normalized(id: id, generation: nextGeneration), to: harness)
        }
        XCTAssertEqual(harness.queue.pendingSubmissionCount, 2)

        harness.queue.complete(identifier: oldIdentifier, result: .completed)

        XCTAssertEqual(events.snapshot, ["old-submit", "old-drain"])
        assertCancelled(harness.results.singleResult(for: 1), reason: .reset)
        XCTAssertGreaterThan(harness.queue.pendingSubmissionCount, 0)
        XCTAssertTrue(harness.results.results(for: 2).isEmpty)
    }

    func testDrainBarrierCallbackMayReenterResetAndSubmitWithoutDeadlock() throws {
        let harness = try makeHarness(maximumInFlight: 1)
        let nextGeneration = MediaGeneration(rawValue: generation.rawValue + 1)
        let reentered = expectation(description: "drain callback reentered processor")
        let oldFrame = try normalized(id: 1)
        let newFrame = try normalized(id: 2, generation: nextGeneration)
        let order = top
        harness.processor.submit(normalized: oldFrame, order: top) {
            harness.results.record(id: 1, result: $0)
        }
        harness.processor.drain {
            harness.processor.reset(to: nextGeneration)
            harness.processor.submit(normalized: newFrame, order: order) {
                harness.results.record(id: 2, result: $0)
            }
            reentered.fulfill()
        }

        harness.queue.completeNext(.completed)

        wait(for: [reentered], timeout: 1)
        XCTAssertEqual(try producedFrames(harness.results.singleResult(for: 1)).count, 2)
        XCTAssertTrue(harness.results.results(for: 2).isEmpty)
    }

    func testDrainKeepsNaturalEOFTailWhenGPUIsFull() throws {
        let harness = try makeHarness(maximumInFlight: 1, maximumPendingFrames: 1)
        let barriers = YADIFDrainBarrierRecorder()
        for id in UInt64(1)...2 { submit(try normalized(id: id), to: harness) }
        XCTAssertEqual(harness.queue.pendingSubmissionCount, 1)
        let third = try normalized(id: 3)
        let thirdAdmission = harness.processor.trySubmit(
            normalized: third, order: top, discontinuity: false
        ) { harness.results.record(id: third.frame.accessUnitID, result: $0) }
        XCTAssertEqual(thirdAdmission, .retry,
                       "GPU 满时 HLS 必须让上游保留已付费尾，而不是产生 transient drop")

        XCTAssertEqual(harness.queue.pendingSubmissionCount, 1)
        harness.queue.completeNext(.completed)
        XCTAssertEqual(
            harness.processor.trySubmit(
                normalized: third, order: top, discontinuity: false
            ) { harness.results.record(id: third.frame.accessUnitID, result: $0) },
            .accepted
        )
        harness.processor.drain { barriers.record(id: 1) }
        for completionIndex in 0..<2 {
            XCTAssertEqual(harness.queue.pendingSubmissionCount, 1,
                           "每次自然 drain GPU 完成前都必须有且仅有一个实际待完成 job")
            harness.queue.completeNext(.completed)
            if completionIndex == 0 {
                let nextDeadline = Date().addingTimeInterval(1)
                while harness.queue.pendingSubmissionCount == 0, Date() < nextDeadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                }
            }
        }
        XCTAssertEqual(try producedFrames(harness.results.singleResult(for: 1)).count, 2)
        XCTAssertEqual(try producedFrames(harness.results.singleResult(for: 2)).count, 2)
        XCTAssertEqual(try producedFrames(harness.results.singleResult(for: 3)).count, 2,
                       "GPU 满时 natural drain 仍须交付最后一个双场 batch")
        XCTAssertEqual(barriers.count(for: 1), 1,
                       "drain completion 只能在最后一个已接纳 GPU job 实际完成后触发")
    }
}
