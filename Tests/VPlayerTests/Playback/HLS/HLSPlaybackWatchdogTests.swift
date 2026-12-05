// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerPlayback

final class HLSPlaybackWatchdogTests: XCTestCase {

    // MARK: - Progress Watch

    func testExpiredProgressDeadlineNeverRequestsNanosecondPolling() {
        var watch = HLSPlaybackProgressWatch()
        XCTAssertFalse(watch.observe(mediaTime: 0, at: 0))
        XCTAssertFalse(watch.observe(mediaTime: 1, at: 250_000_000))
        XCTAssertEqual(watch.nextPollDelay(at: 3_250_000_000), 250_000_000,
            "An unavailable observation must never produce a one-nanosecond polling loop")
    }

    func testLiveProgressWatchNeedsStrictAdvanceAndLatchesOneStall() {
        var watch = HLSPlaybackProgressWatch()
        XCTAssertFalse(watch.observe(mediaTime: Double.nan, at: 0))
        XCTAssertFalse(watch.observe(mediaTime: 10, at: 0))
        XCTAssertFalse(watch.observe(mediaTime: 10, at: 90_000_000_000),
            "A startup waiting item has not yet made real progress")
        XCTAssertFalse(watch.hasObservedProgress)
        XCTAssertFalse(watch.observe(mediaTime: 10.5, at: 90_250_000_000))
        XCTAssertTrue(watch.hasObservedProgress)
        XCTAssertFalse(watch.observe(mediaTime: 10.5, at: 93_249_999_999))
        XCTAssertTrue(watch.observe(mediaTime: 10.5, at: 93_250_000_000))
        XCTAssertFalse(watch.observe(mediaTime: 100, at: 96_250_000_000),
            "A retired observation cannot reopen itself even if a late sample advances")
    }

    func testLiveProgressWatchFreshActivationRequiresFreshProgress() {
        var watch = HLSPlaybackProgressWatch()
        XCTAssertFalse(watch.observe(mediaTime: 0, at: 0))
        for sample in 1...280 {
            XCTAssertFalse(watch.observe(mediaTime: Double(sample) / 4,
                at: UInt64(sample) * 250_000_000))
        }
        XCTAssertTrue(watch.observe(mediaTime: 70, at: 73_000_000_000))
        watch = .init()
        XCTAssertFalse(watch.observe(mediaTime: 0, at: 74_000_000_000))
        XCTAssertFalse(watch.observe(mediaTime: 0, at: 90_000_000_000))
        XCTAssertFalse(watch.hasObservedProgress)
    }

    // MARK: - Recovery Fencing & Session Scoping

    func testHLSWatchdogCompletedRecoveryCannotLoopWithoutNewActivation() async {
        let recovery = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock()
        let calls = WatchdogTestRecoveryRecorder()
        recovery.setWatchdogRecoveryHandler { reason, _ in calls.record(reason) }
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recovery, now: { clock.now() })
        await watchdog.arm(activationEpoch: 1, hasObservedProgress: true)
        await watchdog.recordMediaProgress(mediaTimeSeconds: 10)
        clock.advance(by: 3)
        let first = await watchdog.pollAndEvaluate(currentTimeSeconds: 10, isPlaying: true)
        XCTAssertTrue(first)
        await recovery.waitForCurrentRecovery()

        // The completed transaction is not evidence that this item recovered.
        // Continue a minute of actual production polls at the same media clock.
        for _ in 0..<120 {
            clock.advance(by: 0.5)
            _ = await watchdog.pollAndEvaluate(currentTimeSeconds: 10, isPlaying: true)
            await recovery.waitForCurrentRecovery()
        }
        XCTAssertEqual(calls.reasons, [.playbackStalled],
            "A completed handler must not refill the stalled activation's recovery budget")
    }

    func testHLSWatchdogQueuedRecoveryIsRevokedByDisarmBeforeDelivery() async {
        let recovery = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock()
        let gate = WatchdogTestRecoveryGate()
        let calls = WatchdogTestRecoveryRecorder()
        recovery.setWatchdogRecoveryHandler { reason, _ in calls.record(reason) }
        // Own the scheduler's preceding transaction so the watchdog is queued,
        // then exercise the real disarm boundary before its handler can execute.
        recovery.scheduleRecoveryTransaction { _ in await gate.wait() }
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recovery, now: { clock.now() })
        await watchdog.arm(activationEpoch: 1, hasObservedProgress: true)
        await watchdog.recordMediaProgress(mediaTimeSeconds: 10)
        clock.advance(by: 3)
        let triggered = await watchdog.pollAndEvaluate(currentTimeSeconds: 10, isPlaying: true)
        XCTAssertTrue(triggered)
        await watchdog.disarm()
        gate.open()
        await recovery.waitForCurrentRecovery()
        XCTAssertTrue(calls.reasons.isEmpty,
            "A queued observation cannot restart output after pause, end, or replacement revoked it")
    }

    func testHLSWatchdogContinuousProgressBeyondSixtyFiveSecondsThenStall() async {
        let recovery = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock()
        let calls = WatchdogTestRecoveryRecorder()
        recovery.setWatchdogRecoveryHandler { reason, _ in calls.record(reason) }
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recovery, now: { clock.now() })
        await watchdog.arm(activationEpoch: 1, hasObservedProgress: true)
        await watchdog.recordMediaProgress(mediaTimeSeconds: 0)
        for sample in 1...140 {
            clock.advance(by: 0.5)
            let triggered = await watchdog.pollAndEvaluate(
                currentTimeSeconds: Double(sample) * 0.5, isPlaying: true)
            XCTAssertFalse(triggered, "Healthy live progress must not exhaust a duration-based budget")
        }
        clock.advance(by: 2.5)
        let early = await watchdog.pollAndEvaluate(currentTimeSeconds: 70, isPlaying: true)
        XCTAssertFalse(early)
        clock.advance(by: 0.5)
        let due = await watchdog.pollAndEvaluate(currentTimeSeconds: 70, isPlaying: true)
        XCTAssertTrue(due, "A real stall remains bounded to three seconds after prolonged live playback")
        await recovery.waitForCurrentRecovery()
        XCTAssertEqual(calls.reasons, [.playbackStalled])
    }

    func testReplacementDisarmRetiresOldArmsBeforeNewSessionActivation() async {
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: PlaybackRecoveryCoordinator())
        let old = PlaybackSessionIdentity(sessionID: 10, requestID: UUID())
        let current = PlaybackSessionIdentity(sessionID: 11, requestID: UUID())
        await watchdog.arm(activationEpoch: 100, hasObservedProgress: true, session: old, controlRevision: 7)
        await watchdog.beginReplacement(generation: 2, retiring: old)
        await watchdog.arm(activationEpoch: 100, hasObservedProgress: true, session: old, controlRevision: 7)
        let stillDisarmed = await watchdog.isArmed
        XCTAssertFalse(stillDisarmed)
        await watchdog.arm(activationEpoch: 200, hasObservedProgress: true, session: current, controlRevision: 0)
        await watchdog.beginReplacement(generation: 1, retiring: old)
        let replacementArmed = await watchdog.isArmed
        let currentEpoch = await watchdog.currentActivationEpoch
        XCTAssertTrue(replacementArmed, "An older replacement transition cannot disarm the new activation")
        XCTAssertEqual(currentEpoch, 200)
    }

    func testScopedWatchdogRejectsOldSessionAndOldSameSessionControlRevision() async {
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: PlaybackRecoveryCoordinator())
        let old = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let current = PlaybackSessionIdentity(sessionID: 2, requestID: UUID())
        await watchdog.arm(activationEpoch: 20, hasObservedProgress: true, session: current, controlRevision: 4)
        await watchdog.disarm(session: old, controlRevision: 99)
        await watchdog.disarm(session: current, controlRevision: 3)
        let preserved = await watchdog.isArmed
        XCTAssertTrue(preserved)
        await watchdog.disarm(session: current, controlRevision: 5)
        await watchdog.arm(activationEpoch: 10, hasObservedProgress: true, session: old, controlRevision: 100)
        await watchdog.arm(activationEpoch: 21, hasObservedProgress: true, session: current, controlRevision: 4)
        let stillPaused = await watchdog.isArmed
        XCTAssertFalse(stillPaused)
        await watchdog.arm(activationEpoch: 22, hasObservedProgress: true, session: current, controlRevision: 6)
        let resumed = await watchdog.isArmed
        XCTAssertTrue(resumed)
    }

    // MARK: - Stall, Starvation, Backlog & Pause Boundaries

    func testHLSPlaybackWatchdogStallTriggersUnifiedRecovery() async {
        let recoveryCoordinator = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock(100.0)
        let watchdog = HLSPlaybackWatchdog(
            recoveryCoordinator: recoveryCoordinator,
            now: { clock.now() }
        )

        await watchdog.arm(activationEpoch: 1, hasObservedProgress: true)

        // Advance time by 3.5s without progress (timeout is 3.0s)
        clock.advance(by: 3.5)
        let triggered = await watchdog.pollAndEvaluate(currentTimeSeconds: 10.0, isPlaying: true)

        XCTAssertTrue(triggered, "Watchdog should trigger on playback stall")
        let reason = await watchdog.lastTriggerReason
        XCTAssertEqual(reason, .playbackStalled)

        await recoveryCoordinator.waitForCurrentRecovery()
    }

    func testHLSPlaybackWatchdogBacklogTriggersUnifiedRecovery() async {
        let recoveryCoordinator = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock(100.0)
        let watchdog = HLSPlaybackWatchdog(
            recoveryCoordinator: recoveryCoordinator,
            now: { clock.now() }
        )

        // In prepare phase: soft cap backlog for 2.0s triggers recovery
        clock.advance(by: 0.5)
        _ = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: false, isPreparePhase: true)
        clock.advance(by: 2.1)
        let prepareTriggered = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: false, isPreparePhase: true)
        XCTAssertTrue(prepareTriggered, "Backlog during prepare exceeding 2.0s must trigger recovery")
        let prepareReason = await watchdog.lastTriggerReason
        XCTAssertEqual(prepareReason, .prepareBacklogExceeded)

        await recoveryCoordinator.waitForCurrentRecovery()

        // Hard cap exceeded immediately triggers recovery
        let hardTriggered = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: true, isPreparePhase: false)
        XCTAssertTrue(hardTriggered, "Hard cap exceeded must immediately trigger recovery")
        let hardReason = await watchdog.lastTriggerReason
        XCTAssertEqual(hardReason, .hardCapacityExceeded)

        await recoveryCoordinator.waitForCurrentRecovery()
    }

    func testHLSPlaybackWatchdogDisarmsOnPauseOrPermitRevocation() async {
        let recoveryCoordinator = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock(100.0)
        let watchdog = HLSPlaybackWatchdog(
            recoveryCoordinator: recoveryCoordinator,
            now: { clock.now() }
        )

        await watchdog.arm(activationEpoch: 1, hasObservedProgress: true)
        let armedBefore = await watchdog.isArmed
        XCTAssertTrue(armedBefore)

        // Disarm (e.g. pause or permit revoked)
        await watchdog.disarm()
        let armedAfter = await watchdog.isArmed
        XCTAssertFalse(armedAfter)

        // Advancing time should not trigger anything when disarmed
        clock.advance(by: 10.0)
        let triggered = await watchdog.pollAndEvaluate(currentTimeSeconds: 10.0, isPlaying: true)
        XCTAssertFalse(triggered)
        let reason = await watchdog.lastTriggerReason
        XCTAssertNil(reason)
    }

    func testRecordBufferStatusStarvationTriggersAfterThreeSecondsAndResetsWhenDataResumes() async {
        let recovery = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock(100.0)
        let calls = WatchdogTestRecoveryRecorder()
        recovery.setWatchdogRecoveryHandler { reason, _ in calls.record(reason) }
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recovery, now: { clock.now() })

        // Disarmed buffer starvation must not start or trigger starvation recovery.
        let disarmedStart = await watchdog.recordBufferStatus(hasData: false)
        XCTAssertFalse(disarmedStart)
        clock.advance(by: 5.0)
        let disarmedAfter = await watchdog.recordBufferStatus(hasData: false)
        XCTAssertFalse(disarmedAfter)

        // Arm and enter starvation, then recover before 3.0s -> resets timer.
        await watchdog.arm(activationEpoch: 1, hasObservedProgress: true)
        let firstEmpty = await watchdog.recordBufferStatus(hasData: false)
        XCTAssertFalse(firstEmpty)
        clock.advance(by: 2.5)
        let beforeThreshold = await watchdog.recordBufferStatus(hasData: false)
        XCTAssertFalse(beforeThreshold)
        let recovered = await watchdog.recordBufferStatus(hasData: true)
        XCTAssertFalse(recovered)

        // Starve again; timer must start fresh and fire exactly at >= 3.0s.
        let restartEmpty = await watchdog.recordBufferStatus(hasData: false)
        XCTAssertFalse(restartEmpty)
        clock.advance(by: 2.9)
        let stillShort = await watchdog.recordBufferStatus(hasData: false)
        XCTAssertFalse(stillShort)
        clock.advance(by: 0.1)
        let starved = await watchdog.recordBufferStatus(hasData: false)
        XCTAssertTrue(starved, "Sustained 3s buffer starvation must trigger recovery")

        await recovery.waitForCurrentRecovery()
        let reason = await watchdog.lastTriggerReason
        XCTAssertEqual(reason, .bufferStarvation)
        XCTAssertEqual(calls.reasons, [.bufferStarvation])
    }

    func testPlaybackPhaseSoftCapBacklogTriggersAfterThreeSecondsAndResetsWhenCleared() async {
        let recovery = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock(200.0)
        let calls = WatchdogTestRecoveryRecorder()
        recovery.setWatchdogRecoveryHandler { reason, _ in calls.record(reason) }
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recovery, now: { clock.now() })

        // Playback phase uses 3.0s timeout (not prepare phase's 2.0s).
        let started = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: false, isPreparePhase: false)
        XCTAssertFalse(started)
        clock.advance(by: 2.5)
        let atTwoPointFive = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: false, isPreparePhase: false)
        XCTAssertFalse(atTwoPointFive, "Playback backlog must not fire at prepare phase's 2.0s threshold")

        // Clearing soft cap resets the backlog timer.
        let cleared = await watchdog.recordBacklogState(isSoftCapExceeded: false, isHardCapExceeded: false, isPreparePhase: false)
        XCTAssertFalse(cleared)

        // Exceed again and cross 3.0s -> triggers .playbackBacklogExceeded.
        let restarted = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: false, isPreparePhase: false)
        XCTAssertFalse(restarted)
        clock.advance(by: 2.9)
        let notYet = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: false, isPreparePhase: false)
        XCTAssertFalse(notYet)
        clock.advance(by: 0.1)
        let triggered = await watchdog.recordBacklogState(isSoftCapExceeded: true, isHardCapExceeded: false, isPreparePhase: false)
        XCTAssertTrue(triggered, "Sustained 3s playback soft-cap backlog must trigger recovery")

        await recovery.waitForCurrentRecovery()
        let reason = await watchdog.lastTriggerReason
        XCTAssertEqual(reason, .playbackBacklogExceeded)
        XCTAssertEqual(calls.reasons, [.playbackBacklogExceeded])
    }

    func testArmRejectsActivationWithoutObservedProgress() async {
        let recovery = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock(300.0)
        let calls = WatchdogTestRecoveryRecorder()
        recovery.setWatchdogRecoveryHandler { reason, _ in calls.record(reason) }
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recovery, now: { clock.now() })
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())

        await watchdog.arm(activationEpoch: 1, hasObservedProgress: false)
        var armed = await watchdog.isArmed
        var epoch = await watchdog.currentActivationEpoch
        XCTAssertFalse(armed, "Unscoped arm must reject activation without observed progress")
        XCTAssertNil(epoch)

        await watchdog.arm(activationEpoch: 2, hasObservedProgress: false, session: session, controlRevision: 1)
        armed = await watchdog.isArmed
        epoch = await watchdog.currentActivationEpoch
        XCTAssertFalse(armed, "Scoped arm must reject activation without observed progress")
        XCTAssertNil(epoch)

        clock.advance(by: 10.0)
        let polled = await watchdog.pollAndEvaluate(currentTimeSeconds: 0.0, isPlaying: true)
        XCTAssertFalse(polled)
        XCTAssertTrue(calls.reasons.isEmpty)

        // Once armed with observed progress, duplicate arm on the same epoch does not reset the progress clock.
        await watchdog.arm(activationEpoch: 2, hasObservedProgress: true, session: session, controlRevision: 2)
        clock.advance(by: 2.0)
        await watchdog.arm(activationEpoch: 2, hasObservedProgress: true, session: session, controlRevision: 3)
        clock.advance(by: 1.0)
        let stalled = await watchdog.pollAndEvaluate(currentTimeSeconds: 0.0, isPlaying: true)
        XCTAssertTrue(stalled, "Redundant arm for the same epoch must not postpone an already-pending stall deadline")
        await recovery.waitForCurrentRecovery()
        XCTAssertEqual(calls.reasons, [.playbackStalled])
    }

    func testPausedStateNeverFalseStallsEvenAfterStallTimeout() async {
        let recovery = PlaybackRecoveryCoordinator()
        let clock = WatchdogTestClock(400.0)
        let calls = WatchdogTestRecoveryRecorder()
        recovery.setWatchdogRecoveryHandler { reason, _ in calls.record(reason) }
        let watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recovery, now: { clock.now() })

        await watchdog.arm(activationEpoch: 1, hasObservedProgress: true)
        await watchdog.recordMediaProgress(mediaTimeSeconds: 25.0)
        clock.advance(by: 15.0)

        let pausedPoll = await watchdog.pollAndEvaluate(currentTimeSeconds: 25.0, isPlaying: false)
        XCTAssertFalse(pausedPoll, "Paused state (isPlaying: false) must never report a playback stall")
        let reason = await watchdog.lastTriggerReason
        XCTAssertNil(reason)
        XCTAssertTrue(calls.reasons.isEmpty)
    }
}

private final class WatchdogTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(_ initial: TimeInterval = 100.0) {
        self.current = initial
    }

    func now() -> TimeInterval {
        lock.withLock { current }
    }

    func advance(by delta: TimeInterval) {
        lock.withLock { current += delta }
    }
}

private final class WatchdogTestRecoveryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [HLSPlaybackWatchdog.TriggerReason] = []
    var reasons: [HLSPlaybackWatchdog.TriggerReason] { lock.withLock { values } }
    func record(_ reason: HLSPlaybackWatchdog.TriggerReason) {
        lock.withLock { values.append(reason) }
    }
}

private final class WatchdogTestRecoveryGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { pending in
            let resume = lock.withLock {
                if opened { return true }
                continuation = pending
                return false
            }
            if resume { pending.resume() }
        }
    }

    func open() {
        let pending = lock.withLock {
            opened = true
            defer { continuation = nil }
            return continuation
        }
        pending?.resume()
    }
}
