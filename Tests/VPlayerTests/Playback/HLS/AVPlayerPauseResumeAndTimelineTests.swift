// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreVideo
import Darwin
import VideoToolbox
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

@MainActor

final class AVPlayerPauseResumeAndTimelineTests: AVPlayerItemCoordinatorTestCase {
    func testControllerRateAdmissionWithoutGeneratedMediaClockAdvanceKeepsOriginalStartupDeadline() async throws {
        try await withWatchdogController { controller, registry, clock, factory, _ in
            let parent = try XCTUnwrap(registry.outputResourceContextSnapshot()?.parentDeadline)
            let budget: PlaybackProgressBudgetTicket
            switch parent { case .coldStart(let value), .outputRecovery(let value): budget = value }
            XCTAssertNotNil(registry.playbackOperationDeadlineArmSnapshot(), "Rate admission cannot mint media progress")
            let remaining = try budget.remainingNanoseconds(at: clock.nowNanoseconds)
            XCTAssertGreaterThan(remaining, 0)
            clock.advance(nanoseconds: remaining - 1)
            registry.executor.sync {}
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.parentDeadline, parent)
            XCTAssertEqual(factory.builder?.buildCount, 1)
            clock.advance(nanoseconds: 1)
            try await waitForWatchdogCondition {
                let state = await controller.currentStateForTesting
                if case .failed = state { return true }
                return false
            }
            await registry.joinOwnedTerminalCleanup()
            XCTAssertNil(registry.ownedResourceSnapshot())
            XCTAssertEqual(factory.builder?.buildCount, 1, "A never-progressing item must terminate its original deadline")
        }
    }

    func testRepeatedGeneratedUnexpectedPauseExhaustsOriginalRequestRecoveryBudget() async throws {
        try await withWatchdogController { controller, registry, _, factory, _ in
            let builder = try XCTUnwrap(factory.builder)
            let session = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sessionIdentity)
            for attempt in 0..<3 {
                let driver = try XCTUnwrap(factory.driver)
                let oldPrepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.prepareTicket)
                let oldActivation = try XCTUnwrap(registry.outputResourceContextSnapshot()?.activation)
                driver.emitTimeControlStatus(.playing)
                driver.emitTimeControlStatus(.paused)
                if attempt < 2 {
                    try await waitForWatchdogCondition {
                        guard let context = registry.outputResourceContextSnapshot(), let task = context.sourceTask else { return false }
                        return context.prepared && context.owner == nil && context.prepareTicket != oldPrepare &&
                            context.activation != oldActivation && registry.phase(of: task) == .terminal(.completed) &&
                            driver.playCallCount == attempt + 2
                    }
                    XCTAssertEqual(builder.buildCount, attempt + 2)
                    XCTAssertEqual(builder.retirementCount, attempt + 1)
                    XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionIdentity, session)
                    XCTAssertNotNil(registry.playbackOperationDeadlineArmSnapshot())
                } else {
                    try await waitForWatchdogCondition {
                        let state = await controller.currentStateForTesting
                        if case .failed(let failure) = state {
                            return failure.code == "hls.watchdog.recovery-exhausted"
                        }
                        return false
                    }
                    await registry.joinOwnedTerminalCleanup()
                    XCTAssertEqual(builder.buildCount, 3, "Late live EOF must not build a fourth producer")
                    XCTAssertEqual(builder.retirementCount, 3)
                    XCTAssertNil(registry.ownedResourceSnapshot())
                }
            }
        }
    }

    func testObservedStallsReprepareRealHLSBackendAndExhaustRequestBudget() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        try await withWatchdogController { controller, registry, clock, factory, _ in
            let initialSession = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sessionIdentity)
            let builder = try XCTUnwrap(factory.builder)
            for attempt in 0..<3 {
                let driver = try XCTUnwrap(factory.driver)
                let oldPrepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.prepareTicket)
                let oldActivation = try XCTUnwrap(registry.outputResourceContextSnapshot()?.activation)
                let oldProgressInvocation = try XCTUnwrap(driver.lastPositiveRateInvocation)
                let reads = driver.playbackTimeReadCount
                driver.observedPlaybackTime = Task21Fixtures.time(1)
                clock.advance(nanoseconds: 250_000_000)
                try await waitForWatchdogCondition {
                    driver.playbackTimeReadCount > reads
                }
                if attempt > 0 {
                    XCTAssertNil(registry.playbackOperationDeadlineArmSnapshot(),
                        "Real progress on the recovered item must settle its original recovery deadline")
                }
                if attempt == 1 {
                    for sample in 1...140 {
                        let priorReads = driver.playbackTimeReadCount
                        driver.observedPlaybackTime = Task21Fixtures.time(1 + Double(sample) / 2)
                        clock.advance(nanoseconds: 500_000_000)
                        try await waitForWatchdogCondition { driver.playbackTimeReadCount > priorReads }
                        XCTAssertEqual(builder.buildCount, 2)
                    }
                }
                clock.advance(nanoseconds: 3_000_000_000)
                if attempt < 2 {
                    try await waitForWatchdogCondition {
                        guard let context = registry.outputResourceContextSnapshot() else { return false }
                        guard let activationTask = context.sourceTask,
                              registry.phase(of: activationTask) == .terminal(.completed),
                              factory.coordinator?.progressObservationIdentity != nil else { return false }
                        return context.prepared && context.owner == nil && context.prepareTicket != oldPrepare
                            && context.activation != oldActivation && driver.playCallCount == attempt + 2
                    }
                    XCTAssertEqual(builder.buildCount, attempt + 2)
                    XCTAssertEqual(builder.retirementCount, attempt + 1)
                    XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionIdentity, initialSession)
                    XCTAssertEqual(factory.drivers.count, 1, "The real backend/coordinator is retained")
                    let successorDeadline = try XCTUnwrap(registry.playbackOperationDeadlineArmSnapshot())
                    let successorBudget = try XCTUnwrap(registry.outputResourceContextSnapshot()?.parentDeadline)
                    XCTAssertFalse(oldProgressInvocation.completeObservedMediaProgress(),
                        "An old activation cannot complete its successor's recovery progress budget")
                    XCTAssertEqual(registry.playbackOperationDeadlineArmSnapshot(), successorDeadline,
                        "Rejected stale progress must leave the exact successor deadline unchanged")
                    XCTAssertEqual(registry.outputResourceContextSnapshot()?.parentDeadline, successorBudget,
                        "Rejected stale progress cannot reset or extend the successor's remaining budget")
                } else {
                    try await waitForWatchdogCondition {
                        if case .failed(let failure) = await controller.currentStateForTesting {
                            return failure.code == "hls.watchdog.recovery-exhausted"
                        }
                        return false
                    }
                    await registry.joinOwnedTerminalCleanup()
                    XCTAssertNil(registry.ownedResourceSnapshot())
                    XCTAssertEqual(builder.buildCount, 3, "A third stall must never create a fourth producer")
                    XCTAssertEqual(builder.retirementCount, 3)
                }
            }
            XCTAssertEqual(factory.maximumAudibleOutputs, 1)
        }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)
    }

    func testOriginalQueuedProgressDeliveryCannotAdoptActualRouteReplacement() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        try await withWatchdogController { controller, registry, clock, factory, sdk in
            let oldCoordinator = try XCTUnwrap(factory.coordinator)
            let oldDriver = try XCTUnwrap(factory.driver)
            let oldIdentity = try XCTUnwrap(oldCoordinator.progressObservationIdentity)
            let originalSession = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sessionIdentity)
            // This is the exact original callback identity copied before the
            // route transition, delivered only after both backend handoffs.
            let lateDelivery = { oldCoordinator.hlsProgressDeadlineFired(identity: oldIdentity) }
            for kind in [PlaybackBackendKind.sampleBuffer, .hlsAVPlayer] {
                sdk.lock.withLock { sdk.initialPorts = kind == .hlsAVPlayer ? .airPlay : .hdmi }
                let handoff = Task { await controller.requestRouteHandoff(to: kind) }
                try await waitForWatchdogCondition(registry: registry, clock: clock) {
                    guard let context = registry.outputResourceContextSnapshot() else { return false }
                    return context.desiredBackendKind == kind && context.prepared && context.owner == nil
                        && context.activation != nil
                }
                await handoff.value
            }
            let currentDriver = try XCTUnwrap(factory.driver)
            XCTAssertFalse(currentDriver === oldDriver)
            let currentPrepare = registry.outputResourceContextSnapshot()?.prepareTicket
            let reads = currentDriver.playbackTimeReadCount
            let before = oldCoordinator.stopTaskCount
            lateDelivery()
            for _ in 0..<8 { await Task.yield() }
            XCTAssertEqual(currentDriver.playbackTimeReadCount, reads)
            XCTAssertEqual(oldCoordinator.stopTaskCount, before)
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.prepareTicket, currentPrepare)
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionIdentity, originalSession)
            XCTAssertEqual(factory.maximumAudibleOutputs, 1)
        }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)
    }

    func testInitiallyInvalidCurrentItemClockKeepsPollingUntilProgressThenStall() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let live = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2), progressClock: clock)
        let owner = Task21OwnedTestHarness(live, resourceBaseline: baseline)
        addTeardownBlock { try await owner.tearDown() }
        _ = try await live.prepare()
        _ = try await live.activate()
        let scheduler = try XCTUnwrap(live.progressScheduler)
        XCTAssertNotNil(scheduler.hlsProgressIdentitySnapshot())
        let initialReads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 4_000_000_000)
        try await awaitWatchdogSample(live, after: initialReads)
        XCTAssertEqual(live.coordinator.stopTaskCount, 0)
        for sample in [0.0, 1.0] {
            live.driver.observedPlaybackTime = Task21Fixtures.time(sample)
            let reads = live.driver.playbackTimeReadCount
            clock.advance(nanoseconds: 250_000_000)
            try await awaitWatchdogSample(live, after: reads)
        }
        let reads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 3_000_000_000)
        try await awaitWatchdogSample(live, after: reads)
        XCTAssertEqual(live.coordinator.stopTaskCount, 1)
        XCTAssertNil(scheduler.hlsProgressIdentitySnapshot())
        let retiring = await live.backend.waitForRetirementCall(timeout: .seconds(2))
        XCTAssertTrue(retiring)
    }

    func testInvalidCurrentItemClockAfterProgressTriggersOnceWithoutTimerSpin() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let live = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2), progressClock: clock)
        let owner = Task21OwnedTestHarness(live, resourceBaseline: baseline)
        addTeardownBlock { try await owner.tearDown() }
        live.driver.observedPlaybackTime = Task21Fixtures.time(0)
        _ = try await live.prepare()
        _ = try await live.activate()
        live.driver.observedPlaybackTime = Task21Fixtures.time(1)
        let firstReads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 250_000_000)
        try await awaitWatchdogSample(live, after: firstReads)
        live.driver.observedPlaybackTime = nil
        let reads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 3_000_000_000)
        try await awaitWatchdogSample(live, after: reads)
        XCTAssertEqual(live.coordinator.stopTaskCount, 1)
        XCTAssertNil(live.progressScheduler?.hlsProgressIdentitySnapshot())
        let retired = await live.backend.waitForRetirementCall(timeout: .seconds(2))
        XCTAssertTrue(retired)
        let settledReads = live.driver.playbackTimeReadCount
        for _ in 0..<10 { clock.advance(nanoseconds: 1); await Task.yield() }
        XCTAssertEqual(live.driver.playbackTimeReadCount, settledReads)
        XCTAssertEqual(live.backend.retireCallCount, 1)
    }

    func testForeignPhysicalItemCancelsProgressWithoutAdoptingReplacementClock() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let live = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2), progressClock: clock)
        let owner = Task21OwnedTestHarness(live, resourceBaseline: baseline)
        addTeardownBlock { try await owner.tearDown() }
        live.driver.observedPlaybackTime = Task21Fixtures.time(0)
        _ = try await live.prepare()
        _ = try await live.activate()
        live.driver.observedPlaybackTime = Task21Fixtures.time(1)
        let firstReads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 250_000_000)
        try await awaitWatchdogSample(live, after: firstReads)
        let scheduler = try XCTUnwrap(live.progressScheduler)
        let identity = try XCTUnwrap(scheduler.hlsProgressIdentitySnapshot())
        live.driver.foreignPhysicalPlaybackItem = true
        let reads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 3_000_000_000)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while scheduler.hlsProgressIdentitySnapshot() != nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertNil(scheduler.hlsProgressIdentitySnapshot())
        live.driver.observedPlaybackTime = Task21Fixtures.time(500)
        live.coordinator.hlsProgressDeadlineFired(identity: identity)
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(live.driver.playbackTimeReadCount, reads)
        XCTAssertEqual(live.coordinator.stopTaskCount, 0)
        XCTAssertEqual(live.backend.retireCallCount, 0)
    }

    func testRegistryProgressPollingSurvivesSeventySecondsAndCancelsOnOwnedPause() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let live = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
            progressClock: clock)
        let owner = Task21OwnedTestHarness(live, resourceBaseline: baseline)
        addTeardownBlock { try await owner.tearDown() }
        live.driver.observedPlaybackTime = Task21Fixtures.time(0)
        _ = try await live.prepare()
        _ = try await live.activate()
        _ = live.graph.registry.completeSampleBufferReadiness(live.lifecycle.backendIdentity)
        live.driver.emitTimeControlStatus(.playing)
        let scheduler = try XCTUnwrap(live.progressScheduler)
        let handlerCount = clock.deadlineTimerHandlerInstallationCount
        for sample in 1...140 {
            live.driver.observedPlaybackTime = Task21Fixtures.time(Double(sample) / 2)
            let reads = live.driver.playbackTimeReadCount
            clock.advance(nanoseconds: 500_000_000)
            try await awaitWatchdogSample(live, after: reads)
            XCTAssertEqual(live.coordinator.stopTaskCount, 0)
        }
        let queuedIdentity = try XCTUnwrap(scheduler.hlsProgressIdentitySnapshot())
        _ = try await live.stop()
        XCTAssertNil(scheduler.hlsProgressIdentitySnapshot())
        let readsAfterPause = live.driver.playbackTimeReadCount
        live.coordinator.hlsProgressDeadlineFired(identity: queuedIdentity)
        clock.advance(nanoseconds: 10_000_000_000)
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(live.driver.playbackTimeReadCount, readsAfterPause)
        XCTAssertEqual(live.coordinator.stopTaskCount, 1, "Only the explicit owned pause may stop output")
        XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, handlerCount)
        XCTAssertEqual(live.driver.fixedTimerCount, 0)
    }

    func testRegistryDeadlineDetectsWaitingOnlyAfterActualMediaClockAdvance() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let live = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
            progressClock: clock)
        let owner = Task21OwnedTestHarness(live, resourceBaseline: baseline)
        addTeardownBlock { try await owner.tearDown() }
        live.driver.observedPlaybackTime = Task21Fixtures.time(0)
        _ = try await live.prepare()
        _ = try await live.activate()
        let scheduler = try XCTUnwrap(live.progressScheduler)
        let originalIdentity = try XCTUnwrap(scheduler.hlsProgressIdentitySnapshot())
        let handlerCount = clock.deadlineTimerHandlerInstallationCount
        // Initial waiting is not proof that the player ever advanced.
        live.driver.emitTimeControlStatus(.waitingToPlayAtSpecifiedRate)
        clock.advance(nanoseconds: 4_000_000_000)
        try await awaitWatchdogSample(live, after: live.driver.playbackTimeReadCount)
        XCTAssertEqual(live.coordinator.stopTaskCount, 0)
        XCTAssertNotEqual(scheduler.hlsProgressIdentitySnapshot(), originalIdentity)
        live.driver.observedPlaybackTime = Task21Fixtures.time(0.25)
        let reads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 250_000_000)
        try await awaitWatchdogSample(live, after: reads)
        XCTAssertEqual(live.coordinator.stopTaskCount, 0)
        let beforeDeadline = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 2_999_999_999)
        try await awaitWatchdogSample(live, after: beforeDeadline)
        XCTAssertEqual(live.coordinator.stopTaskCount, 0)
        // The next scoped poll observes a genuinely stalled waiting player.
        let stalledReads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 1)
        try await awaitWatchdogSample(live, after: stalledReads)
        XCTAssertEqual(live.coordinator.stopTaskCount, 1)
        XCTAssertNotNil(live.graph.registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertNil(scheduler.hlsProgressIdentitySnapshot())
        XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, handlerCount,
            "All progress polls reuse the Registry's single existing timer handler")
        XCTAssertEqual(live.driver.fixedTimerCount, 0)
        let retired = await live.backend.waitForRetirementCall(timeout: .seconds(2))
        XCTAssertTrue(retired)
        XCTAssertEqual(live.backend.retireCallCount, 1)
    }

    func testQueuedProgressDeadlineCannotRecoverCanceledActivation() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let live = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
            progressClock: clock)
        let owner = Task21OwnedTestHarness(live, resourceBaseline: baseline)
        addTeardownBlock { try await owner.tearDown() }
        live.driver.observedPlaybackTime = Task21Fixtures.time(0)
        _ = try await live.prepare()
        _ = try await live.activate()
        live.driver.observedPlaybackTime = Task21Fixtures.time(1)
        let firstReads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 250_000_000)
        try await awaitWatchdogSample(live, after: firstReads)
        let scheduler = try XCTUnwrap(live.progressScheduler)
        let queuedIdentity = try XCTUnwrap(scheduler.hlsProgressIdentitySnapshot())
        clock.advance(nanoseconds: 3_000_000_000)
        // Advance has enqueued the real deadline callback; revoke synchronously
        // before MainActor can consume that exact activation's delivery.
        let task = try XCTUnwrap(live.graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(live.graph.registry.requestCancel(task))
        live.coordinator.hlsProgressDeadlineFired(identity: queuedIdentity)
        await MainActor.run {}
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(live.coordinator.stopTaskCount, 0)
        XCTAssertEqual(live.backend.retireCallCount, 0)
        XCTAssertNil(scheduler.hlsProgressIdentitySnapshot())
    }

    func testOwnedPauseCursorSystemReadRejectsInvalidTimeAndStaleNativeItemWithoutNewBudget() throws {
        let player = Task21PausedTimePlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_102),
            itemGeneration: 1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-owned-pause-cursor.m3u8"),
                           identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        driver.pause(item: item)
        let resourceBytes = PlaybackResourceContextLedger.shared.chargedBytes
        let callbackCount = AVPlayerSDKCallbackLease.occupiedCount
        player.observedPausedTime = CMTime(value: 336_001, timescale: 48_000)
        XCTAssertEqual(driver.pausedTime(item: item),
                       ExactMediaTime(value: 336_001, timescale: 48_000))
        for invalid in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity,
                        CMTime(value: 1, timescale: 0, flags: .valid, epoch: 0),
                        CMTime(value: 1, timescale: 48_000, flags: .valid, epoch: 1)] {
            player.observedPausedTime = invalid
            XCTAssertNil(driver.pausedTime(item: item), "Invalid SDK time cannot become a cursor")
        }
        player.observedPausedTime = .zero
        let reads = player.pausedTimeReadCount
        XCTAssertNil(driver.pausedTime(item: Task21Fixtures.staleGenerationItem(from: item)))
        player.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/tmp/successor.m3u8")))
        XCTAssertNil(driver.pausedTime(item: item), "Logical identity cannot certify a replaced native item")
        XCTAssertEqual(player.pausedTimeReadCount, reads,
                       "Reject stale scope before consulting the player's time")
        XCTAssertEqual(driver.activeWaiterCount, 0)
        XCTAssertEqual(driver.fixedTimerCount, 0)
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackCount)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBytes)
    }

    func testOwnedPauseCursorContractRejectsUnsettledConnectionAndNonpausedState() async throws {
        let driver = Task21FakeDriver()
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_103),
            itemGeneration: 1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-cursor-transition.m3u8"), identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        driver.observedPausedTime = CMTime(value: 7, timescale: 1)
        driver.rate = 1
        XCTAssertNil(driver.pausedTime(item: item))
        driver.rate = 0
        driver.timeControlStatus = .waitingToPlayAtSpecifiedRate
        XCTAssertNil(driver.pausedTime(item: item))
        driver.timeControlStatus = .paused
        XCTAssertNil(driver.pausedTime(item: Task21Fixtures.staleGenerationItem(from: item)))
        driver.holdAudioConnectionCompletion = true
        let transition = Task { try await driver.setDisconnectedFromSystemAudio(true, item: item) }
        let held = await driver.waitForHeldAudioConnection()
        XCTAssertTrue(held)
        if held {
            driver.systemAudioDisconnected = true
            XCTAssertNil(driver.pausedTime(item: item),
                         "A physically changed state still cannot certify an unfinished transition")
        }
        driver.holdAudioConnectionCompletion = false
        driver.releaseAudioConnection()
        try await transition.value
        XCTAssertEqual(driver.pausedTime(item: item), ExactMediaTime(value: 7, timescale: 1))
    }

    func testOwnedPauseCursorCapturesBeforeDisconnectAndRepeatedStopPreservesOriginalBinding() async throws {
        try await withOwnedSelectionHarness { try await Task21Harness() } body: { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            let original = ExactMediaTime(value: 336_001, timescale: 48_000)
            harness.driver.observedPausedTime = original.cmTime
            harness.driver.holdAudioConnectionCompletion = true
            let stop = Task { try await harness.stop() }
            defer {
                harness.driver.holdAudioConnectionCompletion = false
                harness.driver.releaseAudioConnection()
                stop.cancel()
            }
            let held = await harness.driver.waitForHeldAudioConnection()
            XCTAssertTrue(held)
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt,
                         "The sampled cursor must remain local until the original physical stop commits")
            harness.driver.observedPausedTime = CMTime(value: 99, timescale: 1)
            harness.driver.releaseAudioConnection()
            let receipt = try await stop.value
            let binding = try XCTUnwrap(harness.coordinator.capturedPausedCursor(for: receipt))
            XCTAssertTrue(binding.stopIdentity === receipt.identity)
            XCTAssertEqual(binding.item, harness.item)
            XCTAssertEqual(binding.time, original)
            for (identity, item) in [
                (AVPlayerQuiescenceReceiptIdentity(), receipt.item),
                (receipt.identity, Task21Fixtures.staleGenerationItem(from: receipt.item))
            ] {
                let forged = AVPlayerQuiescenceReceipt(identity: identity,
                    item: item, suspendTicket: receipt.suspendTicket,
                    priorActivationEpoch: receipt.priorActivationEpoch,
                    stopNonce: receipt.stopNonce, closeClaim: receipt.closeClaim,
                    directlyConfirmedRateZero: true)
                XCTAssertNil(harness.coordinator.capturedPausedCursor(for: forged),
                             "Neither a copied receipt nor its identity can retime another item")
            }
            let invocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
            let resources = PlaybackResourceContextLedger.shared.chargedBytes
            let graph = harness.coordinator.retainedGraphCapacitySnapshot
            let repeated = try await harness.coordinator.stop(invocation)
            let replay = try XCTUnwrap(harness.coordinator.capturedPausedCursor(for: repeated))
            XCTAssertTrue(repeated.identity === receipt.identity)
            XCTAssertTrue(replay.stopIdentity === binding.stopIdentity)
            XCTAssertEqual(replay.time, original)
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1,
                           "Receipt reconstruction cannot refresh or lose the original cursor")
            XCTAssertEqual(harness.driver.pauseCallCount, 1)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertEqual(harness.driver.operations.filter { $0 == .seek }.count, 1)
            XCTAssertEqual(harness.driver.activeWaiterCount, 0)
            XCTAssertEqual(harness.driver.fixedTimerCount, 0)
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resources)
            XCTAssertEqual(harness.coordinator.retainedGraphCapacitySnapshot.applicationChargeableBytes,
                           graph.applicationChargeableBytes)
            let pointer = UnsafeRawPointer(Unmanaged.passUnretained(harness.coordinator).toOpaque())
            let actual = malloc_size(pointer)
            var inspected: Int?
            harness.coordinator.inspectRetainedPreparationRoots { _, allocation, bytes in
                if allocation == pointer {
                    XCTAssertNil(inspected)
                    inspected = bytes
                }
            }
            XCTAssertGreaterThan(actual, 0)
            XCTAssertEqual(inspected, actual)
            XCTAssertEqual(AVPlayerItemCoordinator.resourceContextReservationBytes, 12 * 1_024)
            XCTAssertLessThanOrEqual(actual, AVPlayerItemCoordinator.resourceContextReservationBytes)
            XCTAssertLessThanOrEqual(malloc_good_size(class_getInstanceSize(OutputPlayerStopTask.self)), 96)
            print("OWNED_PAUSE_CURSOR_ROOT actual=\(actual) reservation=\(AVPlayerItemCoordinator.resourceContextReservationBytes)")
        }
    }

    func testOwnedPauseCursorInvalidOrUnavailableReadDoesNotBlockPhysicalStopOrTeardown() async throws {
        for time in [CMTime.invalid, .indefinite, .positiveInfinity,
                     CMTime(value: 1, timescale: 0, flags: .valid, epoch: 0),
                     CMTime(value: 1, timescale: 48_000, flags: .valid, epoch: 1), .zero] {
            try await withOwnedSelectionHarness { try await Task21Harness() } body: { harness in
                _ = try await harness.prepare()
                _ = try await harness.activate()
                harness.driver.observedPausedTime = time
                harness.driver.pausedTimeUnavailable = time == .zero
                let receipt = try await harness.stop()
                XCTAssertTrue(harness.coordinator.accept(receipt))
                XCTAssertNil(harness.coordinator.capturedPausedCursor(for: receipt))
                XCTAssertEqual(harness.driver.pauseCallCount, 1)
                XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
                try harness.coordinator.completeLifecycleCleanup(receipt)
                XCTAssertNil(harness.driver.currentItemIdentity)
                XCTAssertTrue(harness.coordinator.accept(receipt))
            }
        }
    }

    func testOwnedPauseCursorCanceledCallerStillJoinsTheOriginalSuccessfulPhysicalStop() async throws {
        try await withOwnedSelectionHarness { try await Task21Harness() } body: { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            harness.driver.observedPausedTime = CMTime(value: 7, timescale: 1)
            harness.driver.holdAudioConnectionCompletion = true
            let stop = Task { try await harness.stop() }
            defer {
                harness.driver.holdAudioConnectionCompletion = false
                harness.driver.releaseAudioConnection()
                stop.cancel()
            }
            let held = await harness.driver.waitForHeldAudioConnection()
            XCTAssertTrue(held)
            stop.cancel()
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            harness.driver.observedPausedTime = CMTime(value: 9, timescale: 1)
            harness.driver.releaseAudioConnection()
            let receipt = try await stop.value
            XCTAssertTrue(harness.coordinator.accept(receipt))
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: receipt)?.time,
                           ExactMediaTime(value: 7, timescale: 1))
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            XCTAssertEqual(harness.driver.pauseCallCount, 1)
        }
    }

    func testOwnedPauseCursorFailedOriginalStopCannotPublishOrRetryItsCapturedTime() async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let owner: Task21OwnedTestHarness
        do {
            let harness = try await Task21Harness()
            owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
            addTeardownBlock {
                try await owner.tearDownFailedTransport()
                try await owner.tearDown()
            }
            _ = try await harness.prepare()
            _ = try await harness.activate()
            harness.driver.observedPausedTime = CMTime(value: 7, timescale: 1)
            harness.driver.directFailure = .directPauseNotConfirmed
            let stop = Task { try await harness.stop() }
            defer { harness.backend.allowRetirementCompletion(); stop.cancel() }
            let retiring = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
            XCTAssertTrue(retiring)
            harness.backend.allowRetirementCompletion()
            await XCTAssertThrowsErrorAsync(try await stop.value)
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertNil(harness.backend.quiescenceReceipt)
            let invocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
            await XCTAssertThrowsErrorAsync(try await harness.coordinator.stop(invocation))
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            XCTAssertEqual(harness.driver.pauseCallCount, 1)
            try await owner.tearDownFailedTransport()
        }
        try await owner.tearDown()
    }

    func testOwnedPauseCursorCanceledPredecessorReadCannotCommitAgainstSuccessorItem() async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let owner: Task21OwnedTestHarness
        do {
            let harness = try await Task21Harness()
            owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
            addTeardownBlock {
                try await owner.tearDownFailedTransport()
                try await owner.tearDown()
            }
            _ = try await harness.prepare()
            _ = try await harness.activate()
            harness.driver.observedPausedTime = CMTime(value: 7, timescale: 1)
            harness.driver.holdDirectPausedRead = true
            let reads = harness.driver.directStateCallCount
            let stop = Task { try await harness.stop() }
            defer {
                harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
                harness.backend.allowRetirementCompletion()
                stop.cancel()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while harness.driver.directStateCallCount == reads, ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertGreaterThan(harness.driver.directStateCallCount, reads)
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            let successor = Task21Fixtures.staleGenerationItem(from: harness.item)
            harness.driver.currentItemIdentity = successor
            harness.driver.observedPausedTime = CMTime(value: 11, timescale: 1)
            stop.cancel()
            harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
            let retiring = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
            XCTAssertTrue(retiring)
            harness.backend.allowRetirementCompletion()
            await XCTAssertThrowsErrorAsync(try await stop.value)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertNil(harness.backend.quiescenceReceipt)
            XCTAssertEqual(harness.driver.currentItemIdentity, successor)
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            let invocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
            await XCTAssertThrowsErrorAsync(try await harness.coordinator.stop(invocation))
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            try await owner.tearDownFailedTransport()
            XCTAssertEqual(harness.driver.currentItemIdentity, successor,
                           "Failed predecessor retirement cannot detach or certify the successor")
        }
        try await owner.tearDown()
    }

    func testOwnedPauseCursorInvalidationDuringDisconnectCannotPublishTheLocalSample() async throws {
        try await withOwnedSelectionHarness { try await Task21Harness() } body: { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            harness.driver.holdAudioConnectionCompletion = true
            let stop = Task { try await harness.stop() }
            defer {
                harness.driver.holdAudioConnectionCompletion = false
                harness.driver.releaseAudioConnection()
                stop.cancel()
            }
            let held = await harness.driver.waitForHeldAudioConnection()
            XCTAssertTrue(held)
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
            harness.coordinator.observeAccessLogURI(try harness.malformedCurrentAuthorityURL(),
                                                    item: harness.item)
            harness.driver.releaseAudioConnection()
            let receipt = try await stop.value
            XCTAssertTrue(harness.coordinator.accept(receipt),
                          "Metadata invalidation must preserve physical quiescence for cleanup")
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: receipt),
                         "A local sample captured before failure cannot publish when the stop returns")
        }
    }

    func testOwnedPauseCursorFailureInvalidatesAcceptedBindingBeforeRetirement() async throws {
        try await withOwnedSelectionHarness { try await Task21Harness() } body: { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            let receipt = try await harness.stop()
            XCTAssertNotNil(harness.coordinator.capturedPausedCursor(for: receipt))
            harness.coordinator.observeAccessLogURI(try harness.malformedCurrentAuthorityURL(),
                                                    item: harness.item)
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: receipt))
            XCTAssertTrue(harness.coordinator.accept(receipt),
                          "Invalid metadata must not revoke the original physical cleanup receipt")
            let invocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
            let repeated = try await harness.coordinator.stop(invocation)
            XCTAssertTrue(repeated.identity === receipt.identity)
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: repeated))
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 1)
        }
    }

    func testOwnedPauseCursorPriorValidBindingCannotSurviveNewUnavailableCaptureOrReplay() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            let originalTime = try prepared.identity.playerItemTime.adding(ExactMediaTime(value: 1, timescale: 4))
            _ = try await harness.activate()
            harness.driver.observedPausedTime = originalTime.cmTime
            let first = try await harness.stop()
            let original = try XCTUnwrap(harness.coordinator.capturedPausedCursor(for: first))
            let priorInvocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let resumed = try await harness.resumeThroughRegistry()
            XCTAssertEqual(resumed, .armed(harness.activation))
            harness.driver.pausedTimeUnavailable = true
            let second = try await harness.stop()
            XCTAssertFalse(second.identity === first.identity)
            XCTAssertTrue(harness.coordinator.accept(second))
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: first))
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: second))
            // A later valid read cannot repair metadata absent from the original
            // successful stop or borrow its predecessor's captured cursor.
            harness.driver.pausedTimeUnavailable = false
            harness.driver.observedPausedTime = try originalTime.adding(ExactMediaTime(value: 1, timescale: 2)).cmTime
            let invocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
            let replay = try await harness.coordinator.stop(invocation)
            XCTAssertTrue(replay.identity === second.identity)
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: replay))
            await XCTAssertThrowsErrorAsync(try await harness.coordinator.stop(priorInvocation))
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: first))
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: second))
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 3)
            XCTAssertEqual(harness.driver.pauseCallCount, 2)
            XCTAssertEqual(original.time, originalTime)
        }
    }

    func testOwnedPauseCursorAcceptedResumeRetiresPredecessorAndLateStopCannotOverwriteSuccessor() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            let originalTime = try prepared.identity.playerItemTime.adding(ExactMediaTime(value: 1, timescale: 4))
            _ = try await harness.activate()
            harness.driver.observedPausedTime = originalTime.cmTime
            let first = try await harness.stop()
            let predecessor = try XCTUnwrap(harness.coordinator.capturedPausedCursor(for: first))
            let firstInvocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
            let rejected = try await harness.resumeThroughRegistry()
            XCTAssertEqual(rejected, .rejected)
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: first)?.time, predecessor.time,
                           "A rejected activation cannot clear the original captured scope")
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let resumed = try await harness.resumeThroughRegistry()
            XCTAssertEqual(resumed, .armed(harness.activation))
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: first))
            harness.driver.observedPausedTime = try originalTime.adding(ExactMediaTime(value: 1, timescale: 2)).cmTime
            let successor = try await harness.stop()
            let current = try XCTUnwrap(harness.coordinator.capturedPausedCursor(for: successor))
            XCTAssertFalse(current.stopIdentity === predecessor.stopIdentity)
            await XCTAssertThrowsErrorAsync(try await harness.coordinator.stop(firstInvocation))
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: first))
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: successor)?.time, current.time)
            XCTAssertEqual(current.time, try originalTime.adding(ExactMediaTime(value: 1, timescale: 2)))
            XCTAssertEqual(predecessor.time, originalTime,
                           "A safely copied immutable binding retains its original value")
            XCTAssertEqual(harness.driver.pausedTimeReadCount, 3)
            try harness.coordinator.completeLifecycleCleanup(successor)
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: successor))
            let repeated = try await harness.coordinator.stop(try XCTUnwrap(harness.backend.lastSuspendInvocation))
            XCTAssertTrue(repeated.identity === successor.identity)
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: repeated),
                         "Post-cleanup receipt replay cannot resurrect a cursor")
        }
    }

    func testPausedResumeRestoresOwnedCursorAfterReconnectWithoutChangingTimeline() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            let timeline = prepared.identity.timelineMappingAuthority
            let target = try prepared.identity.playerItemTime.adding(
                ExactMediaTime(value: 1, timescale: 4))
            let endpoint = try XCTUnwrap(timeline.aacEndpointReceipt)
            let targetSource = try timeline.sourceTime(for: target)
            XCTAssertLessThanOrEqual(CMTimeCompare(
                try targetSource.adding(prepared.minimumCoverageDuration).cmTime,
                endpoint.lastEffectiveEnd.cmTime), 0,
                "The owned cursor must have a full ordinary lead in real completed media")
            _ = try await harness.activate()
            harness.driver.observedPausedTime = target.cmTime
            let receipt = try await harness.stop()
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: receipt)?.time, target)
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let before = harness.driver.operations.count
            let loadedBefore = harness.driver.loadedRangeCallCount
            let directBefore = harness.driver.directStateCallCount
            let observationsBefore = harness.driver.observedPlayheads.count
            let cursorReadsBefore = harness.driver.pausedTimeReadCount
            // A real disconnect/reconnect can shift currentTime. The new seek
            // must use the stop's owned value, never this later SDK observation.
            harness.driver.reconnectedPausedTime = try target.adding(
                ExactMediaTime(value: 1, timescale: 1_000_000)).cmTime
            harness.driver.applySeekToObservedPausedTime = true

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .armed(harness.activation))
            XCTAssertEqual(harness.driver.requestedSeekTime, target)
            XCTAssertEqual(harness.driver.lastPlayedPausedTime, target)
            XCTAssertEqual(harness.driver.operations.dropFirst(before).filter { $0 == .seek }.count, 1)
            XCTAssertEqual(harness.driver.operations.dropFirst(before).filter { $0 == .preroll }.count, 1)
            XCTAssertEqual(harness.driver.loadedRangeCallCount, loadedBefore + 1)
            XCTAssertEqual(harness.driver.lastRequestedLoadedRange,
                ExactMediaInterval(try FMP4PresentationRange(start: target, duration: prepared.minimumCoverageDuration)))
            XCTAssertEqual(harness.driver.directStateCallCount, directBefore + 1)
            XCTAssertEqual(harness.driver.pausedTimeReadCount, cursorReadsBefore + 1,
                "Only final paused readback may read again; it cannot replace the captured target")
            XCTAssertTrue(harness.driver.observedPlayheads.dropFirst(observationsBefore).allSatisfy {
                $0.timelineMappingAuthority === timeline && $0.playerItemTime == target
            })
            XCTAssertEqual(harness.driver.currentItemIdentity, prepared.item)
            XCTAssertEqual(harness.driver.operations.filter { $0 == .install }.count, 1)
            XCTAssertFalse(harness.coordinator.accept(receipt))
        }
    }

    func testPausedResumePreservesObservedNanosecondCursorThroughRealCoverage() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            let timeline = prepared.identity.timelineMappingAuthority
            let target = ExactMediaTime(value: 259_475_417, timescale: 1_000_000_000)
            let source = try timeline.sourceTime(for: target)
            let sourceEnd = try source.adding(ExactMediaTime(value: 3, timescale: 1))
            let final = try harness.pausedFinalPublication()
            XCTAssertLessThan(CMTimeCompare(sourceEnd.cmTime, final.effectivePlaybackHorizon.cmTime), 0)
            _ = try await harness.activate()
            harness.driver.observedPausedTime = target.cmTime
            let receipt = try await harness.stop()
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: receipt)?.time, target)
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            harness.driver.applySeekToObservedPausedTime = true
            harness.driver.reconnectedPausedTime = try target.adding(
                ExactMediaTime(value: 1, timescale: 1_000_000)).cmTime
            let result = try await harness.resumeThroughRegistry()
            XCTAssertEqual(result, .armed(harness.activation))
            XCTAssertEqual(harness.driver.requestedSeekTime, target)
            XCTAssertEqual(harness.driver.lastPlayedPausedTime, target)
            XCTAssertEqual(harness.driver.lastRequestedLoadedRange?.start, target)
            XCTAssertEqual(harness.driver.lastRequestedLoadedRange?.end,
                try target.adding(ExactMediaTime(value: 3, timescale: 1)))
            XCTAssertEqual(harness.driver.playCallCount, 2)
            XCTAssertTrue(harness.driver.observedPlayheads.allSatisfy {
                $0.timelineMappingAuthority === timeline
            })
        }
    }

    func testPausedResumeWithoutOwnedCursorRejectsBeforeReconnect() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            harness.driver.pausedTimeUnavailable = true
            let receipt = try await harness.stop()
            XCTAssertNil(harness.coordinator.capturedPausedCursor(for: receipt))
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            harness.driver.pausedTimeUnavailable = false
            let changes = harness.driver.audioConnectionChanges

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .rejected)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertEqual(harness.driver.audioConnectionChanges, changes)
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            XCTAssertEqual(harness.driver.rate, 0)
        }
    }

    func testPausedResumeRevalidatesPublicationAfterExactSeekAwait() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            _ = try await harness.stop()
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            var completedResumeSeek = false
            harness.driver.onSeekCompletion = {
                completedResumeSeek = true
                harness.evidence.readinessIdentityMutation = .sequence
            }
            defer {
                harness.driver.onSeekCompletion = nil
                harness.evidence.readinessIdentityMutation = .none
            }

            let result = try await harness.resumeThroughRegistry()

            XCTAssertTrue(completedResumeSeek, "Resume must reach its owned exact seek")
            XCTAssertEqual(result, .rejected)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            XCTAssertEqual(harness.driver.rate, 0)
        }
    }

    func testPausedResumeCancellationDuringExactSeekSettlesDisconnectedWithoutPlaying() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            _ = try await harness.stop()
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let gate = Task21PrepareCancellationGate()
            harness.driver.seekCancellationGate = gate
            defer {
                harness.driver.seekCancellationGate = nil
                gate.releaseForFailedRED()
            }
            let activation = Task { try await harness.resumeThroughRegistry() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !gate.started, ContinuousClock.now < deadline { await Task.yield() }
            guard gate.started else {
                _ = try await activation.value
                XCTFail("Resume skipped the exact seek await and its cancellation boundary")
                return
            }
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            let stop = Task { try await harness.stop(strongerReason: true) }
            let cancellationDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !gate.cancellationObserved, ContinuousClock.now < cancellationDeadline { await Task.yield() }
            let canceled = gate.cancellationObserved
            if !canceled { gate.releaseForFailedRED() }
            _ = try await activation.value
            _ = try await stop.value
            XCTAssertTrue(canceled, "The original Registry runner must own and cancel the seek")
            XCTAssertFalse(gate.hasWaiter)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            XCTAssertEqual(harness.driver.rate, 0)
        }
    }

    func testPausedResumeCapacityFailureRejectsBeforeReconnect() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            _ = try await harness.stop()
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let ledger = PlaybackResourceContextLedger.shared
            let blocker = try ledger.reserve(allocationIdentity: .stable(UUID()),
                bytes: PlaybackResourceContextLedger.hardBytes - ledger.chargedBytes)
            defer { ledger.release(blocker) }
            let changes = harness.driver.audioConnectionChanges
            let before = harness.driver.operations.count

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .rejected)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertEqual(harness.driver.audioConnectionChanges, changes,
                "Exact lease/workspace/callback admission must precede physical reconnect")
            XCTAssertFalse(harness.driver.operations.dropFirst(before).contains(.seek))
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            XCTAssertEqual(harness.driver.rate, 0)
        }
    }

    func testPausedResumePreservesSeekFailureWhenRollbackAlsoFails() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            let oldReceipt = try await harness.stop()
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            harness.driver.prepareMutation = .seekAfterOneTick
            harness.driver.disconnectFailure = .systemAudioConnectionNotConfirmed
            defer {
                harness.driver.prepareMutation = .none
                harness.driver.disconnectFailure = nil
            }

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .rejected)
            XCTAssertEqual(harness.backend.lastActivationError as? AVPlayerItemCoordinatorFailure, .seekMismatch,
                "The original seek failure must survive a second physical rollback failure")
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertFalse(harness.driver.disconnectedFromSystemAudio,
                "A failed disconnect must remain physically unconfirmed")
            XCTAssertEqual(harness.coordinator.unresolvedActivationRollbackFailure,
                           .systemAudioConnectionNotConfirmed)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertFalse(harness.coordinator.accept(oldReceipt))
            XCTAssertNotNil(harness.graph.registry.outputResourceContextSnapshot()?.interval,
                "Only a later successful original-owner cleanup may close the interval")
            harness.driver.prepareMutation = .none
            harness.driver.disconnectFailure = nil
            let cleanup = try await harness.stop(strongerReason: true)
            XCTAssertTrue(harness.coordinator.accept(cleanup))
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            XCTAssertNil(harness.coordinator.unresolvedActivationRollbackFailure,
                "Only the successful registered physical stop clears unresolved rollback")
        }
    }

    func testPausedResumeRejectsLatchedSourceFailureWhilePaused() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            _ = try await harness.stop()
            let requested = try FMP4PresentationRange(start: prepared.identity.mediaTime,
                duration: ExactMediaTime(value: 3, timescale: 1))
            try await harness.publishUnrelatedPausedSourceFailure(excluding: requested)
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let changes = harness.driver.audioConnectionChanges

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .rejected)
            XCTAssertEqual(harness.backend.lastActivationError as? CompletedMediaEvidenceError, .capacityExceeded)
            XCTAssertEqual(harness.driver.audioConnectionChanges, changes)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
        }
    }

    func testPausedResumeRejectsLatchedSourceFailureAfterCoverageFreeze() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            _ = try await harness.stop()
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let requested = try FMP4PresentationRange(start: prepared.identity.mediaTime,
                duration: ExactMediaTime(value: 3, timescale: 1))
            var failedAfterFreeze = false
            harness.driver.onPrerollCompletion = {
                try await harness.publishUnrelatedPausedSourceFailure(excluding: requested)
                failedAfterFreeze = true
            }
            defer { harness.driver.onPrerollCompletion = nil }

            let result = try await harness.resumeThroughRegistry()

            XCTAssertTrue(failedAfterFreeze, "The terminal event must arrive after resume coverage was frozen")
            XCTAssertEqual(result, .rejected)
            XCTAssertEqual(harness.backend.lastActivationError as? CompletedMediaEvidenceError, .capacityExceeded)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
        }
    }

    func testPausedResumeBeyondStartupWindowUsesAdvancedPrefixFullLead() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2), startupPrefix: true)
        } body: { harness in
            let prepared = try await harness.prepare()
            let timeline = prepared.identity.timelineMappingAuthority
            XCTAssertNotNil(timeline.aacPrefixReceipt)
            XCTAssertNil(timeline.aacEndpointReceipt)
            let lead = ExactMediaTime(value: 3, timescale: 1)
            XCTAssertEqual(prepared.minimumCoverageDuration, lead)
            let startupEnd = try prepared.identity.playerItemTime.adding(lead)
            let target = try startupEnd.adding(ExactMediaTime(value: 1, timescale: 4))
            _ = try await harness.activate()
            let current = try await harness.advancePausedPrefixAndCompleteBodies()
            let sourceTarget = try timeline.sourceTime(for: target)
            XCTAssertGreaterThan(current.sequence, prepared.identity.publicationSequence)
            XCTAssertFalse(current.isFinal)
            XCTAssertGreaterThan(CMTimeCompare(target.cmTime, startupEnd.cmTime), 0)
            XCTAssertLessThanOrEqual(CMTimeCompare(
                try sourceTarget.adding(lead).cmTime, current.horizon.cmTime), 0,
                "Actual committed prefix progress must supply a full fresh lead after the old window")
            harness.driver.observedPausedTime = target.cmTime
            let stop = try await harness.stop()
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: stop)?.time, target)
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let observationsBefore = harness.driver.observedPlayheads.count
            harness.driver.applySeekToObservedPausedTime = true
            harness.driver.reconnectedPausedTime = try target.adding(
                ExactMediaTime(value: 1, timescale: 1_000_000)).cmTime
            harness.driver.loadedRangesOverride = [try FMP4PresentationRange(start: target, duration: lead)]

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .armed(harness.activation))
            XCTAssertEqual(harness.driver.requestedSeekTime, target)
            XCTAssertEqual(harness.driver.lastPlayedPausedTime, target)
            XCTAssertEqual(harness.driver.lastRequestedLoadedRange,
                ExactMediaInterval(try FMP4PresentationRange(start: target, duration: lead)))
            XCTAssertEqual(harness.driver.playCallCount, 2)
            XCTAssertTrue(harness.driver.observedPlayheads.dropFirst(observationsBefore).allSatisfy {
                $0.timelineMappingAuthority === timeline && $0.playerItemTime == target
            })
            XCTAssertEqual(harness.driver.operations.filter { $0 == .install }.count, 1)
        }
    }

    func testPausedResumeCommittedFinalTailUsesExactRemainingInterval() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let originalFinal = try harness.pausedFinalPublication()
            let prepared = try await harness.prepare()
            let timeline = prepared.identity.timelineMappingAuthority
            let endpoint = try XCTUnwrap(timeline.aacEndpointReceipt)
            XCTAssertEqual(originalFinal.publicationSequence, prepared.identity.publicationSequence)
            XCTAssertEqual(originalFinal.binding, endpoint.binding)
            XCTAssertEqual(originalFinal.effectivePlaybackHorizon, endpoint.lastEffectiveEnd)
            let itemEnd = try timeline.playerItemTime(for: endpoint.lastEffectiveEnd)
            let remaining = ExactMediaTime(value: 1, timescale: 4)
            let target = try itemEnd.subtracting(remaining)
            XCTAssertGreaterThanOrEqual(target.value, 0)
            XCTAssertLessThan(CMTimeCompare(remaining.cmTime, ExactMediaTime(value: 3, timescale: 1).cmTime), 0)
            _ = try await harness.activate()
            harness.driver.observedPausedTime = target.cmTime
            _ = try await harness.stop()
            XCTAssertEqual(try harness.pausedFinalPublication(), originalFinal,
                "Both original and current committed finality must be independently present")
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let expected = try FMP4PresentationRange(start: target, duration: remaining)
            harness.driver.loadedRangesOverride = [expected]
            harness.driver.applySeekToObservedPausedTime = true
            harness.driver.reconnectedPausedTime = try target.adding(
                ExactMediaTime(value: 1, timescale: 1_000_000)).cmTime

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .armed(harness.activation))
            XCTAssertEqual(harness.driver.requestedSeekTime, target)
            XCTAssertEqual(harness.driver.lastPlayedPausedTime, target)
            XCTAssertEqual(harness.driver.lastRequestedLoadedRange, ExactMediaInterval(expected))
            XCTAssertEqual(harness.driver.lastRequestedLoadedRange?.end, itemEnd)
            XCTAssertEqual(harness.driver.playCallCount, 2)
            XCTAssertEqual(harness.driver.prerollCallCount, 2)
        }
    }

    func testPausedResumeFinalTailRetirementAtEachAwaitRejectsBeforeNextEffect() async throws {
        for (index, fence) in Task21ResumeAwaitFence.allCases.enumerated() {
            try await withOwnedSelectionHarness {
                try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
            } body: { harness in
                let originalFinal = try harness.pausedFinalPublication()
                let prepared = try await harness.prepare()
                let timeline = prepared.identity.timelineMappingAuthority
                let endpoint = try XCTUnwrap(timeline.aacEndpointReceipt)
                XCTAssertEqual(originalFinal.publicationSequence, prepared.identity.publicationSequence)
                XCTAssertEqual(originalFinal.effectivePlaybackHorizon, endpoint.lastEffectiveEnd)
                let remaining = ExactMediaTime(value: 1, timescale: 4)
                let target = try timeline.playerItemTime(for: endpoint.lastEffectiveEnd).subtracting(remaining)
                _ = try await harness.activate()
                harness.driver.observedPausedTime = target.cmTime
                _ = try await harness.stop()
                let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
                XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
                harness.driver.applySeekToObservedPausedTime = true
                harness.driver.loadedRangesOverride = [try FMP4PresentationRange(start: target, duration: remaining)]
                var observed: [Task21ResumeAwaitFence] = []
                harness.driver.onResumeAwaitCompletion = { completed in
                    observed.append(completed)
                    if completed == fence { harness.retirePausedFinalParticipant() }
                }
                defer { harness.driver.onResumeAwaitCompletion = nil }

                let result = try await harness.resumeThroughRegistry()

                XCTAssertEqual(observed, Array(Task21ResumeAwaitFence.allCases.prefix(index + 1)),
                    "The actual final publication must be invalidated at the intended await")
                XCTAssertEqual(result, .rejected)
                XCTAssertEqual(harness.backend.lastActivationError as? AVPlayerItemCoordinatorFailure,
                    .insufficientCoverage)
                XCTAssertEqual(harness.driver.playCallCount, 1)
                XCTAssertEqual(harness.driver.rate, 0)
                XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            }
        }
    }

    func testPausedResumeAtOrBeyondCommittedEndpointRejectsBeforeReconnect() async throws {
        for delta in [ExactMediaTime(value: 0, timescale: 1), ExactMediaTime(value: 1, timescale: 48_000)] {
            try await withOwnedSelectionHarness {
                try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
            } body: { harness in
                let originalFinal = try harness.pausedFinalPublication()
                let prepared = try await harness.prepare()
                let endpoint = try XCTUnwrap(prepared.identity.timelineMappingAuthority.aacEndpointReceipt)
                XCTAssertEqual(originalFinal.effectivePlaybackHorizon, endpoint.lastEffectiveEnd)
                let target = try prepared.identity.timelineMappingAuthority
                    .playerItemTime(for: endpoint.lastEffectiveEnd).adding(delta)
                _ = try await harness.activate()
                harness.driver.observedPausedTime = target.cmTime
                _ = try await harness.stop()
                let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
                XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
                let changes = harness.driver.audioConnectionChanges
                let seekCount = harness.driver.operations.filter { $0 == .seek }.count

                let result = try await harness.resumeThroughRegistry()

                XCTAssertEqual(result, .rejected)
                XCTAssertEqual(harness.driver.audioConnectionChanges, changes)
                XCTAssertEqual(harness.driver.operations.filter { $0 == .seek }.count, seekCount)
                XCTAssertEqual(harness.driver.playCallCount, 1)
                XCTAssertEqual(harness.driver.rate, 0)
                XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            }
        }
    }

    func testPausedResumeNonfinalShortLeadRejectsBeforeReconnect() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2), startupPrefix: true)
        } body: { harness in
            let prepared = try await harness.prepare()
            XCTAssertNil(prepared.identity.timelineMappingAuthority.aacEndpointReceipt)
            _ = try await harness.activate()
            let current = try await harness.advancePausedPrefixAndCompleteBodies()
            XCTAssertFalse(current.isFinal)
            let targetSource = try current.horizon.subtracting(ExactMediaTime(value: 1, timescale: 4))
            let target = try prepared.identity.timelineMappingAuthority.playerItemTime(for: targetSource)
            XCTAssertGreaterThanOrEqual(target.value, 0)
            harness.driver.observedPausedTime = target.cmTime
            _ = try await harness.stop()
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let changes = harness.driver.audioConnectionChanges

            let result = try await harness.resumeThroughRegistry()

            XCTAssertEqual(result, .rejected)
            XCTAssertEqual(harness.driver.audioConnectionChanges, changes)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
        }
    }

    func testQueuedStatusAfterOwnedPauseRevocationCannotInvalidateResumableItem() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            let activation = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.activation)
            let context = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(harness.graph.coordinator.begin(contextNonce: context.contextNonce,
                reason: .pause, at: harness.graph.registry.clock.nowNanoseconds))
            let revoked = try XCTUnwrap(harness.backend.lastActivationInvocation)
            let suspend = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.suspend)
            XCTAssertEqual(harness.graph.registry.phase(of: suspend.task), .queued)
            // These are original KVO deliveries selected before revocation,
            // arriving before the owned physical stop can enter MainActor.
            let queuedStatuses: [AVPlayer.TimeControlStatus] = [.waitingToPlayAtSpecifiedRate, .playing, .paused]
            for status in queuedStatuses {
                harness.coordinator.observeTimeControlStatus(status,
                    item: harness.item, activation: activation)
            }
            XCTAssertEqual(harness.coordinator.phase, .stopping)
            XCTAssertEqual(harness.coordinator.publishedPlayingCount, 0)
            XCTAssertEqual(harness.coordinator.invalidationCount, 0)
            XCTAssertEqual(harness.driver.pauseCallCount, 0,
                "The relay fences state; only the original registered stop may pause")
            XCTAssertEqual(harness.graph.registry.outputResourceContextSnapshot()?.owner, owner)
            XCTAssertEqual(harness.graph.registry.outputResourceContextSnapshot()?.suspend, suspend)
            XCTAssertEqual(harness.graph.registry.phase(of: suspend.task), .queued,
                "Queued native status must not dispatch an existing pause owner's runner")
            harness.driver.holdAudioConnectionCompletion = true
            defer {
                harness.driver.holdAudioConnectionCompletion = false
                harness.driver.releaseAudioConnection()
            }
            XCTAssertTrue(harness.graph.registry.startOutputSuspendOperation(suspend.task, owner: owner),
                "The original pause owner must retain its first-start admission")
            let disconnectHeld = await harness.driver.waitForHeldAudioConnection()
            XCTAssertTrue(disconnectHeld)
            guard disconnectHeld else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
            XCTAssertFalse(harness.graph.registry.startOutputSuspendOperation(suspend.task, owner: owner),
                "First-start admission must remain single-flight once the original runner starts")
            XCTAssertTrue(revoked.requestAutomaticSuspend(item: harness.item),
                "A duplicate status may recognize the exact in-flight owner without restarting it")
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertNotNil(harness.graph.registry.outputResourceContextSnapshot()?.interval,
                "A held physical disconnect cannot manufacture quiescence")
            XCTAssertEqual(harness.backend.suspendCallCount, 1)
            harness.driver.holdAudioConnectionCompletion = false
            harness.driver.releaseAudioConnection()
            guard case .succeeded = await harness.graph.registry.joinOutputBackendOperation(suspend.task) else {
                throw harness.backend.lastError ?? AVPlayerItemCoordinatorFailure.operationInFlight
            }
            let receipt = try XCTUnwrap(harness.backend.quiescenceReceipt)
            XCTAssertEqual(receipt.suspendTicket, suspend)
            XCTAssertTrue(harness.coordinator.accept(receipt))
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: receipt)?.time,
                prepared.identity.playerItemTime)
            XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertEqual(harness.driver.pauseCallCount, 1)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let resumed = try await harness.resumeThroughRegistry()
            XCTAssertNotEqual(resumed, .rejected)
            let successor = harness.graph.registry.outputResourceContextSnapshot()?.activation
            XCTAssertFalse(revoked.requestAutomaticSuspend(item: harness.item),
                "The old activation cannot acquire cleanup authority over its resumed successor")
            XCTAssertEqual(harness.graph.registry.outputResourceContextSnapshot()?.activation, successor)
            XCTAssertNil(harness.graph.registry.outputResourceContextSnapshot()?.suspend)
            XCTAssertEqual(harness.coordinator.invalidationCount, 0)
            XCTAssertEqual(harness.driver.installCount, 1)
        }
    }

    func testPauseIntentRevocationBeforeOwnerAdmissionJoinsAutomaticRunner() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            let registry = harness.graph.registry
            let invocation = try XCTUnwrap(harness.backend.lastActivationInvocation)
            XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .pause)),
                .acceptedWaiting)
            XCTAssertFalse(invocation.revalidateCurrentAuthority())
            XCTAssertNil(registry.outputResourceContextSnapshot()?.owner,
                "User intent revokes rate before the separate pause-owner transaction")
            harness.driver.holdAudioConnectionCompletion = true
            defer {
                harness.driver.holdAudioConnectionCompletion = false
                harness.driver.releaseAudioConnection()
            }
            XCTAssertTrue(invocation.requestAutomaticSuspend(item: harness.item))
            let automatic = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let stop = try XCTUnwrap(automatic.suspend)
            let owner = try XCTUnwrap(harness.graph.coordinator.begin(
                contextNonce: automatic.contextNonce, reason: .pause, at: registry.clock.nowNanoseconds))
            XCTAssertEqual(owner, automatic.owner)
            XCTAssertFalse(registry.startOutputSuspendOperation(stop.task, owner: owner),
                "The callback won admission, so the explicit caller must join the exact started runner")
            let disconnectHeld = await harness.driver.waitForHeldAudioConnection()
            XCTAssertTrue(disconnectHeld)
            guard disconnectHeld else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
            XCTAssertEqual(harness.backend.suspendCallCount, 1)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertNotNil(registry.outputResourceContextSnapshot()?.interval)
            harness.driver.holdAudioConnectionCompletion = false
            harness.driver.releaseAudioConnection()
            guard case .succeeded = await registry.joinOutputBackendOperation(stop.task) else {
                throw harness.backend.lastError ?? AVPlayerItemCoordinatorFailure.operationInFlight
            }
            let receipt = try XCTUnwrap(harness.backend.quiescenceReceipt)
            XCTAssertEqual(receipt.suspendTicket, stop)
            XCTAssertTrue(harness.coordinator.accept(receipt))
            XCTAssertEqual(harness.coordinator.capturedPausedCursor(for: receipt)?.time,
                prepared.identity.playerItemTime)
            XCTAssertEqual(harness.driver.pauseCallCount, 1)
            XCTAssertTrue(registry.finishOutputPause(owner: owner))
            XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)),
                .acceptedWaiting)
            let resumed = try await harness.resumeThroughRegistry()
            XCTAssertNotEqual(resumed, .rejected)
            XCTAssertEqual(harness.driver.installCount, 1)
            XCTAssertEqual(harness.driver.playCallCount, 2)
        }
    }

    func testTVOS27NativePrepareActivateSuspendResumeSuspendPreservesItem() async throws {
        try await withFinalEOSFixture { fixture in
            try await fixture.verifyNativePauseResumeConnections()
        }
    }

    /// Actual native control/callback liveness, separate from audio-output proof.
    func testTVOS27NativeProgressedPauseResumeReusesPrepaidCallbacksAndRetiresOriginalPool() async throws {
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0,
                       "Run this native gate alone in a fresh nonparallel process")
        guard AVPlayerSDKCallbackLease.occupiedCount == 0 else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        AVPlayerSDKCallbackLease.setDiagnosticsEnabled(true)
        addTeardownBlock { AVPlayerSDKCallbackLease.setDiagnosticsEnabled(false) }
        let fixture = try await Task21RealIntegrationFixture.make(endList: false)
        let owner = Task21RealIntegrationFixture.Owner(fixture)
        addTeardownBlock { try await owner.tearDown() }
        _ = try await fixture.primeCompletedSocketBodies()
        _ = try await fixture.prepare()
        try await fixture.verifyNativeProgressedPauseResumeWithPrepaidCallbacks()
    }

    func testStorageTimelineRetryTransfersWakeToSuccessorWithoutParallelAttempt() {
        var retry = TimelineMappingRetryState()
        XCTAssertTrue(retry.begin()) // A 已离锁计算。
        retry.cancelPending() // A 取消，B 安装后请求唯一唤醒。
        XCTAssertFalse(retry.begin())
        XCTAssertTrue(retry.finish(hasPending: true, matchesAttempt: false, waiting: false))
        XCTAssertFalse(retry.begin()) // 已排队授权不能被新事件抢先制造第二个计算。
        XCTAssertTrue(retry.beginQueued(hasPending: true)) // 原唤醒在 A 结束后计算 B。
        XCTAssertFalse(retry.begin())
        XCTAssertTrue(retry.finish(hasPending: true, matchesAttempt: true, waiting: true))

        for iteration in 0..<2 { // B 取消与 terminal 均在同一锁内清 pending/requested。
            XCTAssertTrue(iteration == 0 ? retry.beginQueued(hasPending: true) : retry.begin())
            retry.cancelPending()
            XCTAssertFalse(retry.begin()) // A 尚未结束，B 请求不能并行运行。
            retry.cancelPending()
            XCTAssertFalse(retry.finish(hasPending: false, matchesAttempt: false, waiting: false))
        }
        XCTAssertTrue(retry.begin())
        XCTAssertFalse(retry.begin())
        XCTAssertFalse(retry.finish(hasPending: false, matchesAttempt: true, waiting: false))
        XCTAssertTrue(retry.begin())
        XCTAssertFalse(retry.finish(hasPending: true, matchesAttempt: true, waiting: true))
    }

    func testTimelineRetryKeepsSingleQueuedAuthorizationAcrossCancellationAndSuccessor() {
        for hasSuccessor in [false, true] {
            var retry = TimelineMappingRetryState()
            XCTAssertTrue(retry.begin())
            XCTAssertFalse(retry.begin())
            XCTAssertTrue(retry.finish(hasPending: true, matchesAttempt: true, waiting: true))
            for _ in 0..<256 { XCTAssertFalse(retry.begin()) }
            XCTAssertTrue(retry.isInFlight, "已排队期间历史域仍然繁忙")
            retry.cancelPending()
            XCTAssertTrue(retry.isInFlight, "取消 pending 不得丢失原 queued 授权")
            if hasSuccessor { XCTAssertFalse(retry.begin()) }
            XCTAssertEqual(retry.beginQueued(hasPending: hasSuccessor), hasSuccessor)
            if hasSuccessor {
                XCTAssertTrue(retry.isInFlight)
                XCTAssertFalse(retry.finish(hasPending: false, matchesAttempt: true, waiting: false))
            }
            XCTAssertFalse(retry.isInFlight)
            XCTAssertFalse(retry.beginQueued(hasPending: true), "原队列授权只能消费一次")
            XCTAssertTrue(retry.begin(), "无 pending 出队或后继完成后可以准确复用")
            XCTAssertFalse(retry.finish(hasPending: false, matchesAttempt: true, waiting: false))
        }
    }

    func testSuccessfulTimelineIdentitySurvivesDroppedReceiptsAndOwnedPauseUntilCleanup() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let original = try await self.prepareWithoutRetainingTimelineObservations(harness)
            XCTAssertNotNil(original.value,
                            "Production discards its returned PreparedAVPlayerItem")
            XCTAssertEqual(original.value.map(ObjectIdentifier.init), original.identity)
            // The successful prepare already verified this exact SDK seek.
            // Keep only the scalar so this lifetime test does not add a mapping alias.
            harness.driver.observedPausedTime = try XCTUnwrap(harness.driver.requestedSeekTime).cmTime
            let beforePause = PlaybackResourceContextLedger.shared.chargedBytes
            _ = try await harness.activate()
            let first = try await harness.stop()
            XCTAssertNotNil(original.value)
            XCTAssertEqual(original.value.map(ObjectIdentifier.init), original.identity)
            let owner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
            let resumed = try await harness.resumeThroughRegistry()
            XCTAssertEqual(resumed, .armed(harness.activation))
            // The resumed seek/loaded/preroll observations are test-owned aliases.
            // Drop them so only the production mapping owner determines lifetime.
            harness.driver.observedPlayheads.removeAll()
            harness.evidence.discardObservedPlayheads()
            harness.backend.discardPreparedObservation()
            XCTAssertNotNil(original.value)
            XCTAssertEqual(original.value.map(ObjectIdentifier.init), original.identity)
            XCTAssertFalse(harness.coordinator.accept(first))
            let second = try await harness.stop()
            XCTAssertNotNil(original.value)
            print("PREPARED_TIMELINE_ALLOCATION coordinator=\(malloc_size(Unmanaged.passUnretained(harness.coordinator).toOpaque())) "
                + "contextBeforePause=\(beforePause) contextPaused=\(PlaybackResourceContextLedger.shared.chargedBytes)")
            try harness.coordinator.completeLifecycleCleanup(second)
            XCTAssertNil(original.value,
                "Physical cleanup must release the mapping while the coordinator remains alive")
        }
    }

    func testFailedPreparationNeverRetainsAnUncommittedTimeline() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
                                    prepareMutation: .prerollTimeout)
        } body: { harness in
            await XCTAssertThrowsErrorAsync(try await harness.prepare())
            let original = try self.releaseObservedTimeline(harness)
            XCTAssertNil(original.value,
                "A mapping seen by seek/coverage is not a successful preparation")
            XCTAssertNotEqual(harness.coordinator.phase, .prepared)
        }
    }

    func testCurrentTimelineFailureClearsOnlyItsOwnSuccessfulMapping() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            let original = try await self.prepareWithoutRetainingTimelineObservations(harness)
            let malformed = try harness.malformedCurrentAuthorityURL()
            let priorItem = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: harness.item.outputLifecycleEpoch,
                itemGeneration: harness.item.itemGeneration - 1)
            harness.coordinator.observeAccessLogURI(malformed, item: priorItem)
            XCTAssertNotNil(original.value,
                            "A late predecessor failure cannot erase the current mapping")
            XCTAssertEqual(original.value.map(ObjectIdentifier.init), original.identity)
            XCTAssertEqual(harness.coordinator.phase, .prepared)
            harness.coordinator.observeAccessLogURI(malformed, item: harness.item)
            XCTAssertNil(original.value,
                         "Current failure retires resume metadata without waiting for cleanup")
            XCTAssertEqual(harness.coordinator.phase, .stopping)
        }
    }

    func testGenuineSourceAACCoordinatorNearEOFPauseUsesCurrentHTTPRootAndRejectsRetirement() async throws {
        for retireBeforeResume in [false, true] {
            let factory = WatchdogPlaybackFactory(sourceAAC: true, sourceAACAttempt: retireBeforeResume ? 2 : 1)
            try await withWatchdogController(factory: factory) { controller, registry, _, factory, _ in
                let driver = try XCTUnwrap(factory.driver)
                let source = try XCTUnwrap(factory.sourceAACBuilder?.fixture)
                let timeline = try XCTUnwrap(driver.observedPlayheads.last?.timelineMappingAuthority)
                XCTAssertTrue(timeline.sourceAACBinding === source.root)
                XCTAssertNil(timeline.aacEndpointReceipt)
                XCTAssertNil(timeline.aacPrefixReceipt)
                let final = try XCTUnwrap(source.root.finalSeal)
                XCTAssertEqual(timeline.sourceAACFinalEndpoint, final.writtenEnd)
                let endpoint = try timeline.playerItemTime(for: final.writtenEnd)
                XCTAssertEqual(driver.constrainedPlaybackEnd, endpoint)
                let remaining = ExactMediaTime(value: 1, timescale: 4)
                let cursor = try endpoint.subtracting(remaining)
                driver.observedPausedTime = cursor.cmTime
                await controller.setPaused(true)
                try await waitForWatchdogCondition { driver.systemAudioDisconnected && registry.outputResourceContextSnapshot()?.interval == nil }
                XCTAssertEqual(driver.playCallCount, 1)
                if retireBeforeResume {
                    source.timeline.retireCompressedGeneration()
                    XCTAssertNil(timeline.sourceAACFinalEndpoint)
                }
                let range = try FMP4PresentationRange(start: cursor, duration: remaining)
                driver.loadedRangesOverride = [range]
                driver.applySeekToObservedPausedTime = true
                driver.reconnectedPausedTime = try cursor.adding(ExactMediaTime(value: 1, timescale: 1_000_000)).cmTime
                await controller.setPaused(false)
                if retireBeforeResume {
                    XCTAssertFalse(source.root.isCurrent)
                    XCTAssertEqual(driver.playCallCount, 1, "Retired source callback authority cannot resume near EOF")
                } else {
                    try await waitForWatchdogCondition { driver.playCallCount == 2 }
                    XCTAssertEqual(driver.requestedSeekTime, cursor)
                    XCTAssertEqual(driver.lastPlayedPausedTime, cursor)
                    XCTAssertEqual(driver.lastRequestedLoadedRange, ExactMediaInterval(range))
                    XCTAssertEqual(driver.lastRequestedLoadedRange?.end, endpoint)
                    XCTAssertTrue(driver.observedPlayheads.allSatisfy { $0.timelineMappingAuthority === timeline })
                    XCTAssertEqual(driver.installCount, 1)
                }
            }
        }
    }

    func testRegistryPauseResumePauseReusesPreparedItemButRetiresOldReceipt() async throws {
        let harness = try await Task21Harness(
            directAudioOnlyRendition: .init(rawValue: 2))
        let prepared = try await harness.prepare()
        harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
        let sourceIdentity = harness.sourceIdentity
        let installedBeforeResume = harness.driver.operations.filter { $0 == .install }.count
        let seeksBeforeResume = harness.driver.operations.filter { $0 == .seek }.count
        let firstActivation = try await harness.activate()
        let firstReceipt = try await harness.stop()
        let firstInvocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
        let firstOwner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
        XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: firstOwner),
                      "只有正式 Registry 确认暂停后才能重新签发 activation")

        let secondActivation = try await harness.resumeThroughRegistry()
        XCTAssertEqual(secondActivation, .armed(harness.activation))
        XCTAssertNotEqual(firstActivation, secondActivation)
        XCTAssertEqual(harness.driver.playCallCount, 2)
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
        XCTAssertEqual(harness.driver.prerollCallCount, 2)
        XCTAssertEqual(harness.coordinator.currentItemIdentity, prepared.item)
        XCTAssertEqual(prepared.item, harness.item)
        XCTAssertEqual(harness.sourceIdentity, sourceIdentity)
        XCTAssertEqual(harness.driver.operations.filter { $0 == .install }.count,
                       installedBeforeResume)
        XCTAssertEqual(harness.driver.operations.filter { $0 == .seek }.count,
                       seeksBeforeResume + 1)
        XCTAssertFalse(harness.coordinator.accept(firstReceipt),
                       "恢复后旧静止回执不得保留卸载权")
        XCTAssertThrowsError(try harness.coordinator.completeLifecycleCleanup(firstReceipt))
        XCTAssertThrowsError(try harness.coordinator.attestQuiescence(
            firstReceipt, invocation: firstInvocation,
            backendIdentity: harness.graph.lifecycle.backendIdentity))

        harness.coordinator.observeTimeControlStatus(.playing, item: harness.item,
                                                      activation: firstReceipt.priorActivationEpoch!)
        XCTAssertNotEqual(harness.coordinator.phase, .playing,
                          "旧 playing 回调不得影响新 activation")

        let secondReceipt: AVPlayerQuiescenceReceipt
        do {
            secondReceipt = try await harness.stop()
        } catch {
            XCTFail("第二次真实 suspend 失败：\(error)")
            return
        }
        XCTAssertNotEqual(firstReceipt, secondReceipt)
        XCTAssertNotEqual(firstReceipt.suspendTicket, secondReceipt.suspendTicket)
        XCTAssertTrue(harness.coordinator.accept(secondReceipt))
        XCTAssertEqual(harness.driver.playCallCount, 2)
        XCTAssertEqual(harness.driver.pauseCallCount, 2)
        try harness.coordinator.completeLifecycleCleanup(secondReceipt)
    }

    func testRegistryRejectsResumeBeforePauseFinishesAndDoesNotRetireStop() async throws {
        let harness = try await Task21Harness(
            directAudioOnlyRendition: .init(rawValue: 2))
        _ = try await harness.prepare(); _ = try await harness.activate()
        let firstReceipt = try await harness.stop()

        let result = try await harness.resumeThroughRegistry()
        XCTAssertEqual(result, .rejected)
        XCTAssertTrue(harness.coordinator.accept(firstReceipt),
                      "未完成正式 pause 时不得提前退休仍有效 stop receipt")
        XCTAssertEqual(harness.driver.playCallCount, 1)
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
    }

    func testRegistryRejectsResumeWhileStopRunnerIsInFlight() async throws {
        let harness = try await Task21Harness(
            directAudioOnlyRendition: .init(rawValue: 2))
        _ = try await harness.prepare(); _ = try await harness.activate()
        harness.driver.holdDirectPausedRead = true
        let stop = Task { try await harness.stop() }
        let pauseObserved = await harness.driver.waitForPauseCall(timeout: .seconds(2))
        XCTAssertTrue(pauseObserved,
                      "stop runner 必须在有界时间内到达真实 pause")

        let result: BackendActivationResult
        do {
            result = try await harness.resumeThroughRegistry()
        } catch {
            harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
            _ = try? await stop.value
            throw error
        }
        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(harness.driver.playCallCount, 1)
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
        harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
        _ = try await stop.value
    }

    func testRegistryInvalidatedNewInvocationDoesNotRetireCompletedPauseReceipt() async throws {
        let harness = try await Task21Harness(
            directAudioOnlyRendition: .init(rawValue: 2))
        _ = try await harness.prepare(); _ = try await harness.activate()
        let receipt = try await harness.stop()
        let context = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(context.owner)
        XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: owner))
        harness.backend.beforeActivation = { [weak harness] _ in
            guard let harness else { return }
            _ = try? harness.graph.coordinator.begin(
                contextNonce: context.contextNonce, reason: .pause,
                at: harness.graph.registry.clock.nowNanoseconds)
        }
        let result: BackendActivationResult
        do { result = try await harness.resumeThroughRegistry() }
        catch {
            XCTFail("已交付 invocation 失效必须返回 rejected，而非抛错：\(error)")
            return
        }
        XCTAssertEqual(result, .rejected)
        XCTAssertTrue(harness.coordinator.accept(receipt))
        let invocation = try XCTUnwrap(harness.backend.lastActivationInvocation)
        let priorActivation = try XCTUnwrap(receipt.priorActivationEpoch)
        XCTAssertNotEqual(invocation.activation, priorActivation,
                          "钩子必须观察到恢复时新签发的 activation，而非首次 activation")
        XCTAssertEqual(harness.backend.activationResult, .rejected,
                       "必须由 coordinator 对已交付但随后失效的 invocation 返回 rejected")
        XCTAssertNoThrow(try harness.coordinator.attestQuiescence(
            receipt, invocation: try XCTUnwrap(harness.backend.lastSuspendInvocation),
            backendIdentity: harness.graph.lifecycle.backendIdentity))
        XCTAssertNil(invocation.currentSnapshot)
        XCTAssertEqual(harness.driver.playCallCount, 1)
        try await harness.shutdown()
    }

    func testRegistryRejectsResumeAfterStopFailureWithoutCleanupReceipt() async throws {
        let harness = try await Task21Harness(
            directAudioOnlyRendition: .init(rawValue: 2))
        _ = try await harness.prepare(); _ = try await harness.activate()
        harness.driver.directFailure = .directPauseNotConfirmed
        // 失败的 direct-state 验证会将同一个正式 suspend 转交给 Registry retirement。
        // runner 必须真实到达 pause/retire，再释放测试专用的有界 retirement gate；直接
        // await stop 会把测试 caller 与该 gate 互相等待，既不证明失败路径，也遗留任务。
        let stop = Task { try await harness.stop() }
        let pauseObserved = await harness.driver.waitForPauseCall(timeout: .seconds(2))
        XCTAssertTrue(pauseObserved,
                      "失败 stop runner 必须在有界时间内到达真实 pause")
        let retirementObserved = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
        XCTAssertTrue(retirementObserved,
                      "失败 suspend 必须在有界时间内到达真实 retirement")
        harness.backend.allowRetirementCompletion()
        await XCTAssertThrowsErrorAsync(try await stop.value)

        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
        let result = try await harness.resumeThroughRegistry()
        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(harness.driver.playCallCount, 1)
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
    }

    func testAuthorizedLivePlaybackUnexpectedPauseStartsSingleReplacement() async throws {
        // 这里只验证授权后的状态机；音频直出夹具可避免将 AV 边界
        // 合成的独立稳定性带进本用例。
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let live = try await Task21Harness(
            directAudioOnlyRendition: .init(rawValue: 2)
        )
        let owner = Task21OwnedTestHarness(live, resourceBaseline: resourceBaseline)
        addTeardownBlock { try await owner.tearDown() }
        _ = try await live.prepare()
        _ = try await live.activate()
        live.driver.emitTimeControlStatus(.playing)
        XCTAssertEqual(live.coordinator.phase, .playing)

        live.driver.emitTimeControlStatus(.paused)

        XCTAssertEqual(live.coordinator.phase, .stopping)
        XCTAssertEqual(live.coordinator.stopTaskCount, 1)
        XCTAssertNotNil(
            live.graph.registry.outputResourceContextSnapshot()?.suspend,
            "仍持有正速授权的 AVPlayer 意外暂停必须进入 Registry 单飞 replacement"
        )
        let retirementStarted = await live.backend.waitForRetirementCall(timeout: .seconds(2))
        if !retirementStarted {
            print("TASK21_OWNER_RETIREMENT_FAILURE phase=await_retirement "
                + "baseline=\(resourceBaseline) "
                + "actual=\(PlaybackResourceContextLedger.shared.chargedBytes) "
                + "retirementCalls=\(live.backend.retireCallCount)")
        }
        XCTAssertTrue(retirementStarted,
            "The test must exercise the real escaped runner held at its retirement gate")
        XCTAssertEqual(live.backend.retireCallCount, 1)
    }

    func testLoopbackTimelineTerminationFailsCurrentAndFutureCoordinatorWaiters()
        async throws {
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                outputNonce: 23_275),
            itemGeneration: 19)
        let pending = try await Task21RealAACSeed.makePending(
            outputLifecycleEpoch: item.outputLifecycleEpoch)
        let fixture = try await FinalWriterTerminalHTTPFixture.start(
            pending: pending, item: item)
        defer { fixture.shutdown() }
        let source = fixture.bundle.evidenceSource
        let waitSlot = AVPlayerPrepareWaitSlot()
        try source.bindPrepareWaitSlot(waitSlot)
        let current = Task {
            try await source.consumePlayerItemTimelineMapping(
                endpointAuthority: nil,
                itemURL: fixture.bundle.request.itemURL,
                item: item,
                publicationSequence: fixture.publicationSequence,
                selection: nil)
        }
        defer { current.cancel() }
        let waiterDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !waitSlot.isActive, ContinuousClock.now < waiterDeadline {
            await Task.yield()
        }
        guard waitSlot.isActive else {
            current.cancel()
            _ = try? await current.value
            return XCTFail("The original mapping waiter must occupy its fixed slot before server termination")
        }
        // This test exercises the server's terminal event, not source retirement.
        // Keep its handler alive until both waiters have observed the irreversible
        // server failure; full fixture cleanup retires the source afterward.
        _ = fixture.server.closeAdmission()

        do {
            _ = try await current.value
            XCTFail("server terminal 必须结束已安装的唯一 timeline waiter")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure,
                           .insufficientCoverage)
        }
        do {
            _ = try await source.consumePlayerItemTimelineMapping(
                endpointAuthority: nil,
                itemURL: fixture.bundle.request.itemURL,
                item: item,
                publicationSequence: fixture.publicationSequence,
                selection: nil)
            XCTFail("同一 source 的未来 waiter 必须读取不可逆 terminal")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure,
                           .insufficientCoverage)
        }
    }

    func testPendingMappingRejectsForeignItemAndURLBeforeInstallingWaiter() async throws {
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_275), itemGeneration: 19)
        let pending = try await Task21RealAACSeed.makePending(outputLifecycleEpoch: item.outputLifecycleEpoch)
        let fixture = try await FinalWriterTerminalHTTPFixture.start(pending: pending, item: item)
        defer { fixture.shutdown() }
        let source = fixture.bundle.evidenceSource
        let gate = AVPlayerPrepareWaitSlot()
        try source.bindPrepareWaitSlot(gate)
        let wrongGeneration = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: item.outputLifecycleEpoch, itemGeneration: 20)
        let wrongEpoch = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_274), itemGeneration: 19)
        let foreignURL = try XCTUnwrap(URL(string: "http://127.0.0.1:1/foreign.m3u8"))
        for (candidateItem, candidateURL) in [(wrongGeneration, fixture.bundle.request.itemURL),
                                             (wrongEpoch, fixture.bundle.request.itemURL),
                                             (item, foreignURL)] {
            let finished = FinalLockedFlag()
            let operation = Task {
                defer { finished.set() }
                return try await source.consumePlayerItemTimelineMapping(endpointAuthority: nil,
                    itemURL: candidateURL, item: candidateItem,
                    publicationSequence: fixture.publicationSequence, selection: nil)
            }
            for _ in 0..<128 where !finished.value && !gate.isActive { await Task.yield() }
            XCTAssertFalse(gate.isActive, "外源身份必须在制造 pending/gate 副作用前拒绝")
            operation.cancel()
            do { _ = try await operation.value; XCTFail("外源身份不得成功") }
            catch { XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .staleIdentity) }
            XCTAssertNoThrow(try source.bindPrepareWaitSlot(gate))
        }
    }
}
