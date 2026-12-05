// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerPlayback

final class PlaybackRecoveryCoordinatorTests: XCTestCase {
    func testScheduleRecoveryTransactionSerializesSingleSlotAndInvalidatesStaleNonces() async {
        let allocator = PlaybackIdentityAllocator()
        let coordinator = PlaybackRecoveryCoordinator(allocator: allocator)
        let firstEntered = RecoveryTestGate()
        let releaseFirst = RecoveryTestGate()
        let trace = RecoveryTraceRecorder()

        coordinator.scheduleRecoveryTransaction { nonce in
            trace.append("start-1:\(coordinator.isCurrentNonce(nonce))")
            firstEntered.signal()
            await releaseFirst.wait()
            trace.append("end-1:\(coordinator.isCurrentNonce(nonce))")
        }

        await firstEntered.wait()
        let firstNonce = coordinator.debugCurrentRecoveryNonce
        XCTAssertTrue(coordinator.isCurrentNonce(firstNonce))
        XCTAssertTrue(coordinator.debugHasActiveRecoveryTask)

        coordinator.scheduleRecoveryTransaction { nonce in
            trace.append("run-2:\(coordinator.isCurrentNonce(nonce))")
        }

        let secondNonce = coordinator.debugCurrentRecoveryNonce
        XCTAssertNotEqual(secondNonce, firstNonce)
        XCTAssertFalse(coordinator.isCurrentNonce(firstNonce), "新恢复事务排期后旧 nonce 必须立即失效")
        XCTAssertTrue(coordinator.isCurrentNonce(secondNonce))

        // Second operation must not begin until the first finishes.
        XCTAssertEqual(trace.snapshot, ["start-1:true"])

        releaseFirst.signal()
        await coordinator.waitForCurrentRecovery()

        XCTAssertEqual(trace.snapshot, ["start-1:true", "end-1:false", "run-2:true"])
        XCTAssertFalse(coordinator.debugHasActiveRecoveryTask)
    }

    func testCancelCurrentRecoveryCancelsInFlightAndQueuedWorkAndResetsMediaServicesRecovery() async {
        let allocator = PlaybackIdentityAllocator()
        let resetRecovery = MediaServicesResetRecovery()
        let coordinator = PlaybackRecoveryCoordinator(resetRecovery: resetRecovery, allocator: allocator)
        _ = resetRecovery.recordReset(at: 10_000_000_000, isHLS: true)
        XCTAssertEqual(resetRecovery.currentResetCount, 1)
        XCTAssertEqual(resetRecovery.currentAnchor, 10_000_000_000)

        // 1. Cancelling a single in-flight recovery task delivers cancellation and resets MediaServicesResetRecovery.
        let singleEntered = RecoveryTestGate()
        let singleCancelled = RecoveryTestGate()
        let releaseSingle = RecoveryTestGate()
        coordinator.scheduleRecoveryTransaction { _ in
            singleEntered.signal()
            await withTaskCancellationHandler {
                await releaseSingle.wait()
            } onCancel: {
                singleCancelled.signal()
                releaseSingle.signal()
            }
        }
        await singleEntered.wait()
        let singleNonce = coordinator.debugCurrentRecoveryNonce

        coordinator.cancelCurrentRecovery()

        XCTAssertFalse(coordinator.isCurrentNonce(singleNonce))
        XCTAssertFalse(coordinator.debugHasActiveRecoveryTask)
        XCTAssertNil(resetRecovery.currentAnchor, "cancelCurrentRecovery 必须复位 MediaServicesResetRecovery")
        XCTAssertEqual(resetRecovery.currentResetCount, 0)
        await singleCancelled.wait()
        await coordinator.waitForCurrentRecovery()

        // 2. When a second recovery is queued behind an in-flight one, cancelCurrentRecovery cancels the queued successor.
        let firstEntered = RecoveryTestGate()
        let releaseFirst = RecoveryTestGate()
        let queuedRan = RecoveryTraceRecorder()
        coordinator.scheduleRecoveryTransaction { _ in
            firstEntered.signal()
            await releaseFirst.wait()
        }
        await firstEntered.wait()
        let firstNonce = coordinator.debugCurrentRecoveryNonce

        coordinator.scheduleRecoveryTransaction { _ in
            queuedRan.append("queued-should-not-run")
        }
        let queuedNonce = coordinator.debugCurrentRecoveryNonce

        coordinator.cancelCurrentRecovery()

        XCTAssertFalse(coordinator.isCurrentNonce(firstNonce))
        XCTAssertFalse(coordinator.isCurrentNonce(queuedNonce))
        XCTAssertFalse(coordinator.debugHasActiveRecoveryTask)

        releaseFirst.signal()
        await coordinator.waitForCurrentRecovery()
        XCTAssertTrue(queuedRan.snapshot.isEmpty, "取消后排队中的后继恢复任务不得运行")
    }

    func testWaitForCurrentRecoveryDrainsChainedTransactionsScheduledDuringWait() async {
        let coordinator = PlaybackRecoveryCoordinator(allocator: PlaybackIdentityAllocator())
        let firstEntered = RecoveryTestGate()
        let releaseFirst = RecoveryTestGate()
        let releaseSecond = RecoveryTestGate()
        let trace = RecoveryTraceRecorder()

        coordinator.scheduleRecoveryTransaction { _ in
            trace.append("first-start")
            firstEntered.signal()
            await releaseFirst.wait()
            trace.append("first-end")
        }
        await firstEntered.wait()

        let waitTask = Task {
            await coordinator.waitForCurrentRecovery()
        }

        // Schedule a second recovery while waitForCurrentRecovery is awaiting the first.
        coordinator.scheduleRecoveryTransaction { _ in
            trace.append("second-start")
            await releaseSecond.wait()
            trace.append("second-end")
        }

        releaseFirst.signal()
        await requireControlCondition("等待器必须继续等待后续链式事务") {
            trace.snapshot.contains("second-start")
        }
        releaseSecond.signal()
        await waitTask.value

        XCTAssertEqual(trace.snapshot, ["first-start", "first-end", "second-start", "second-end"])
        XCTAssertFalse(coordinator.debugHasActiveRecoveryTask)
    }

    func testWatchdogHandlerInvocationAndReplacement() async {
        let coordinator = PlaybackRecoveryCoordinator(allocator: PlaybackIdentityAllocator())
        let trace = RecoveryTraceRecorder()

        // No-op when handler is unset.
        await coordinator.handleWatchdogTrigger(reason: .playbackStalled, nonce: 1)
        XCTAssertTrue(trace.snapshot.isEmpty)

        coordinator.setWatchdogRecoveryHandler { reason, nonce in
            trace.append("first:\(reason):\(nonce)")
        }
        await coordinator.handleWatchdogTrigger(reason: .playbackStalled, nonce: 42)
        XCTAssertEqual(trace.snapshot, ["first:playbackStalled:42"])

        coordinator.setWatchdogRecoveryHandler { reason, nonce in
            trace.append("second:\(reason):\(nonce)")
        }
        await coordinator.handleWatchdogTrigger(reason: .bufferStarvation, nonce: 99)
        XCTAssertEqual(trace.snapshot, ["first:playbackStalled:42", "second:bufferStarvation:99"])
    }

    func testHandleRouteUnavailableTimeoutCancellationAndStaleNonceInvalidationUseManualClock() async throws {
        let harness = PlaybackRecoveryTestHarness()
        await harness.playThroughHDMI()
        let request = try XCTUnwrap(harness.currentRequest)
        let backend = try XCTUnwrap(harness.createdBackends.first)
        let baselineState = harness.currentState
        XCTAssertEqual(backend.activationCallCount, 1)
        let coordinator = await harness.controller.recoveryCoordinator
        let runIdentity = PlaybackRunIdentity(sessionID: 1, requestID: request.id)

        // First timeout scheduled directly on coordinator; replacing it cancels and invalidates old nonce.
        coordinator.handleRouteUnavailable(controller: harness.controller, runIdentity: runIdentity, request: request)
        await harness.timeoutDriver.waitForWaiterCount(1)
        let firstNonce = coordinator.debugCurrentRouteUnavailableNonce
        XCTAssertTrue(coordinator.isCurrentRouteUnavailableNonce(firstNonce))
        XCTAssertEqual(harness.timeoutDriver.durations, [3_000_000_000])

        coordinator.handleRouteUnavailable(controller: harness.controller, runIdentity: runIdentity, request: request)
        await harness.timeoutDriver.waitForWaiterCount(2)
        let secondNonce = coordinator.debugCurrentRouteUnavailableNonce
        XCTAssertNotEqual(secondNonce, firstNonce)
        XCTAssertFalse(coordinator.isCurrentRouteUnavailableNonce(firstNonce), "新路由不可用窗口必须作废旧 nonce")
        XCTAssertTrue(coordinator.isCurrentRouteUnavailableNonce(secondNonce))
        XCTAssertEqual(harness.timeoutDriver.cancelledCount, 1)

        // Explicit cancelRouteUnavailableTimeout cancels active window and invalidates nonce.
        coordinator.cancelRouteUnavailableTimeout()
        XCTAssertFalse(coordinator.isCurrentRouteUnavailableNonce(secondNonce))
        XCTAssertFalse(coordinator.debugHasActiveRouteUnavailableTask)
        XCTAssertEqual(harness.timeoutDriver.cancelledCount, 2)

        // Advancing clock past 3.0s must NOT fail the session after cancellation.
        harness.timeoutDriver.advance(nanoseconds: 5_000_000_000)
        await harness.drainExecutor()
        XCTAssertEqual(harness.currentState, baselineState)
        XCTAssertFalse(backend.isRetiredSnapshot)

        // cancelCurrentRecovery must also cancel an active route-unavailable timeout.
        coordinator.handleRouteUnavailable(controller: harness.controller, runIdentity: runIdentity, request: request)
        await harness.timeoutDriver.waitForWaiterCount(3)
        let thirdNonce = coordinator.debugCurrentRouteUnavailableNonce
        coordinator.cancelCurrentRecovery()
        XCTAssertFalse(coordinator.isCurrentRouteUnavailableNonce(thirdNonce))
        XCTAssertEqual(harness.timeoutDriver.cancelledCount, 3)

        harness.timeoutDriver.advance(nanoseconds: 5_000_000_000)
        await harness.drainExecutor()
        XCTAssertEqual(harness.currentState, baselineState)
        XCTAssertFalse(backend.isRetiredSnapshot)

        await harness.stop()
    }

    func testAllocatorExhaustionSafelySkipsSchedulingWithoutCrashing() async {
        let exhaustedAllocator = PlaybackIdentityAllocator(initialIssuedValue: .max, initialNamespace: .nonce)
        let coordinator = PlaybackRecoveryCoordinator(allocator: exhaustedAllocator)
        let ran = RecoveryTraceRecorder()

        coordinator.scheduleRecoveryTransaction { _ in
            ran.append("should-not-run")
        }
        await coordinator.waitForCurrentRecovery()
        XCTAssertTrue(ran.snapshot.isEmpty)
        XCTAssertFalse(coordinator.debugHasActiveRecoveryTask)

        // Cancelling under exhausted allocator must still cleanly reset state.
        _ = coordinator.resetRecovery.recordReset(at: 1_000, isHLS: false)
        coordinator.cancelCurrentRecovery()
        XCTAssertEqual(coordinator.resetRecovery.currentResetCount, 0)
        XCTAssertNil(coordinator.resetRecovery.currentAnchor)
    }

    func testMediaServicesResetRecoveryRecordsStateAndComputesMonotonicSuffix() {
        let recovery = MediaServicesResetRecovery()
        XCTAssertEqual(recovery.currentResetCount, 0)
        XCTAssertNil(recovery.currentAnchor)

        let suffix0 = recovery.recordReset(at: 5_000_000_000, isHLS: false)
        XCTAssertEqual(suffix0, 2_000_000_000) // 2.0s for non-HLS
        XCTAssertEqual(recovery.currentResetCount, 1)
        XCTAssertEqual(recovery.currentAnchor, 5_000_000_000)

        let suffix1 = recovery.recordReset(at: 10_000_000_000, isHLS: true)
        XCTAssertEqual(recovery.currentResetCount, 2)
        XCTAssertEqual(suffix1, 3_000_000_000) // max(2.0s, 3.0s) = 3.0s
        XCTAssertEqual(recovery.currentAnchor, 5_000_000_000, "连续 reset 必须继承初始 parentAnchor")

        let suffix2 = recovery.recordReset(at: 15_000_000_000, isHLS: false)
        XCTAssertEqual(recovery.currentResetCount, 3)
        XCTAssertEqual(suffix2, 3_000_000_000, "suffix 必须单调不减")
        XCTAssertEqual(recovery.currentAnchor, 5_000_000_000)

        recovery.resetFinished()
        XCTAssertNil(recovery.currentAnchor)
        XCTAssertEqual(recovery.currentResetCount, 0)

        let suffix3 = recovery.recordReset(at: 25_000_000_000, isHLS: true)
        XCTAssertEqual(recovery.currentResetCount, 1)
        XCTAssertEqual(suffix3, 3_000_000_000)
        XCTAssertEqual(recovery.currentAnchor, 25_000_000_000)
    }

    func testRouteUnavailablePublishesRecoveringAndCancelRestoresState() async throws {
        let harness = PlaybackRecoveryTestHarness()
        await harness.playThroughHDMI()
        let initialBackend = try XCTUnwrap(harness.createdBackends.first)

        await harness.switchToEmptyRoute()
        guard case .recovering = harness.currentState else {
            return XCTFail("路由不可用时状态必须为 .recovering，实际=\(harness.currentState)")
        }
        XCTAssertTrue(initialBackend.isSuspendedSnapshot, "路由不可用时必须立即挂起活跃输出")
        XCTAssertEqual(harness.timeoutDriver.pendingCount, 1)

        // Restoring HDMI before the 3.0s deadline cancels the timeout and restores playback.
        await harness.switchToHDMI()
        XCTAssertEqual(harness.currentState, .playing(try XCTUnwrap(harness.currentRequest)))
        XCTAssertEqual(harness.backendHistory.last, .sampleBuffer)
        XCTAssertFalse(initialBackend.isSuspendedSnapshot)
        XCTAssertEqual(harness.timeoutDriver.pendingCount, 0)

        // Advancing manual clock past 3.0s after recovery must not terminate the restored session.
        harness.timeoutDriver.advance(nanoseconds: 4_000_000_000)
        await harness.drainExecutor()
        XCTAssertEqual(harness.currentState, .playing(try XCTUnwrap(harness.currentRequest)))
        await harness.stop()
    }

    func testRouteUnavailableTimeoutTerminatesSessionAtExactThreeSecondBoundary() async throws {
        let harness = PlaybackRecoveryTestHarness()
        await harness.playThroughHDMI()
        let initialBackend = try XCTUnwrap(harness.createdBackends.first)

        await harness.switchToEmptyRoute()
        XCTAssertEqual(harness.timeoutDriver.durations, [3_000_000_000])

        // 1ns before the 3.0s deadline must NOT terminate the session.
        harness.timeoutDriver.advance(nanoseconds: 2_999_999_999)
        await harness.drainExecutor()
        XCTAssertNotEqual(harness.currentState, .failed(PlaybackController.routeUnavailableFailure))
        XCTAssertFalse(initialBackend.isRetiredSnapshot)

        // Advancing the final 1ns fires the timeout and terminates & retires the backend.
        harness.timeoutDriver.advance(nanoseconds: 1)
        await requireControlCondition("3.0s 路由不可用超时必须进入失败态并退休旧后端", registry: harness.registry) {
            harness.currentState == .failed(PlaybackController.routeUnavailableFailure)
                && initialBackend.isRetiredSnapshot
        }
        XCTAssertEqual(harness.currentState, .failed(PlaybackController.routeUnavailableFailure))
        XCTAssertTrue(initialBackend.isRetiredSnapshot)
        await harness.stop()
    }
}

private final class RecoveryTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            signaled = true
            defer { waiters.removeAll(keepingCapacity: false) }
            return waiters
        }
        for continuation in toResume { continuation.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if signaled { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

private final class RecoveryTraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ entry: String) { lock.withLock { entries.append(entry) } }
    var snapshot: [String] { lock.withLock { entries } }
}
