// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFAudio
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class ControlDeadlineTimeoutTests: XCTestCase {
    func testStateSubscriptionInstallationCannotReplaySnapshotOlderThanAutomaticFailure() async throws {
        let fixture = try ControlRuntimeFixture()
        XCTAssertEqual(fixture.registry.playbackStateSnapshot(), .idle)
        let terminal = PlaybackState.failed(.init(code: "test.terminal", userMessage: "测试终态"))
        fixture.registry.publishState(terminal)
        // 旧snapshot之后、安装之前发生终态；新API不再接收窗口外的initial。
        let stream = await fixture.controller.events()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial, terminal, "安装必须读取同一Authority当前值，不能接受窗口外的旧snapshot")
    }

    func testReadOnlyRuntimeProjectionsDoNotConsumePendingSafetyIngress() throws {
        let fixture = try ControlRuntimeFixture()
        let session = PlaybackSessionIdentity(sessionID: 701, requestID: UUID())
        let group = try fixture.registry.createGroup(resource: .session(session))
        let ticket = try fixture.registry.enqueue(group: group, slot: .accounting, policy: .routeNeutral)
        let owner = OutputTransitionOwnerTicket(identity: group.ownerTicket, reason: .stop)
        let observations: [(String, () -> Void)] = [
            ("state", { _ = fixture.registry.playbackStateSnapshot() }),
            ("deadline", { _ = fixture.registry.playbackDeadlineScheduleSnapshot() }),
            ("context", { _ = fixture.registry.outputResourceContextSnapshot() }),
            ("resource", { _ = fixture.registry.ownedResourceSnapshot() }),
            ("reservation", { _ = fixture.registry.cleanupReservationSnapshot() }),
            ("occupancy", { _ = fixture.registry.occupancy }),
            ("deactivation", { _ = fixture.registry.ownedDeactivationDisposition() }),
            ("lease", { _ = fixture.registry.audioSessionLease(session: session) }),
            ("metrics", { _ = fixture.registry.metricsProjection(window: .seconds(1)) }),
            ("terminalMetrics", { _ = fixture.registry.terminalMetricsProjection(backendIdentity: nil) }),
            ("taskPhase", { _ = fixture.registry.phase(of: ticket) }),
            ("groupTerminal", { _ = fixture.registry.isTerminal(group) }),
            ("audioPhase", { _ = fixture.registry.registeredAudioSessionPhase() }),
            ("activationOutcome", { _ = fixture.registry.activationOutcome(of: ticket) }),
            ("activationDisposition", { _ = fixture.registry.activationDeactivationDisposition(of: ticket) }),
            ("registration", { _ = fixture.registry.audioSessionRegistration(for: ticket) }),
            ("cleanupTask", { _ = fixture.registry.outputCleanupOwnerTask(owner) }),
            ("drainProof", { _ = fixture.registry.registeredOutputDrainProof() })
        ]
        var before: PlaybackSafetySnapshot?
        var after: PlaybackSafetySnapshot?
        fixture.registry.executor.sync {
            for (index, observation) in observations.enumerated() {
                let (name, observe) = observation
                before = fixture.registry.debugAuthoritySafetySnapshot
                let event: PlaybackSystemSafetyEvent = index.isMultiple(of: 2)
                    ? .interruptionBegan : .interruptionEnded(shouldResume: false)
                _ = fixture.registry.executor.safetyIngress.performSyncIngress(event)
                let pending = fixture.registry.executor.safetyIngress.snapshot
                XCTAssertGreaterThan(pending.throughRevision, before?.throughRevision ?? 0,
                    "\(name)之前必须有尚未被Authority消费的准确新事件")
                XCTAssertTrue(pending.safetyIngressPending)
                observe()
                after = fixture.registry.debugAuthoritySafetySnapshot
                XCTAssertEqual(after?.throughRevision, before?.throughRevision,
                    "\(name)只读投影不能抢先消费pending ingress并替原source驱动自动终态")
            }
        }
    }

    func testRejectedSecondProgressWaitEndsReentrantPlayInsteadOfBusyRetrying() async throws {
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        let sdkGate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "真实SDK进入，play等待其准确acquisition")
        fixture.sdk.lock.withLock { fixture.sdk.onActivate = { entered.fulfill(); sdkGate.wait() } }
        let returned = ControlCompletionObservation()
        let play = Task { await fixture.controller.play(fixture.request()); returned.complete() }
        await fulfillment(of: [entered], timeout: 2)
        await settle {
            return fixture.registry.progressSignal.debugWaiterKey != nil
        }
        let acquisition = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.sourceTask)
        let parked = expectation(description: "相同准确ticket的竞争caller占有唯一固定槽")
        let competing = Task {
            await withCheckedContinuation { continuation in
                fixture.registry.executor.sync {
                    // 唤醒原play但仍占住executor，确定性地让第二caller先登记同一个固定槽。
                    fixture.registry.progressSignal.signal()
                    let result = fixture.registry.progressSignal.register(continuation,
                        key: .init(phase: 0, nonce: acquisition.nonce))
                    if case .parked = result { parked.fulfill() }
                    else { XCTFail("测试gate必须占有唯一槽"); continuation.resume(returning: false) }
                }
            }
        }
        await fulfillment(of: [parked], timeout: 2)
        let rejected = await fixture.registry.waitForPlaybackProgress(.acquisition(acquisition))
        XCTAssertFalse(rejected, "同Authority的第二等待不能替换原continuation")
        await settle { returned.value }
        XCTAssertTrue(returned.value, "controller丢失等待权后必须退出，不能即时重试忙循环")
        fixture.registry.progressSignal.signal()
        _ = await competing.value
        sdkGate.signal()
        fixture.sdk.lock.withLock { fixture.sdk.onActivate = nil }
        await fixture.controller.stop()
        await play.value
    }

    func testParkedRecoveryTailDoesNotRetainControllerOrRegistryAfterRuntimeRelease() async throws {
        let references = try await makeParkedRecoveryWeakReferences()
        await settle { references.controller == nil && references.registry == nil && references.runner == nil }
        XCTAssertNil(references.controller, "disposition等待期间不得强持receiver/controller")
        XCTAssertNil(references.registry, "原Task不能跨无限等待强持Registry形成环")
        XCTAssertNil(references.runner, "runtime释放必须唤醒原单waiter，释放runner↔Task尾")
        if let runner = references.runner {
            let attachment = XCTAttachment(string: "弱尾诊断：task=\(String(describing: runner.task))；waiter=\(String(describing: runner.dispositionWaiter))；join=\(runner.joinRequested)；terminal=\(runner.terminalRequested)")
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        // RED失败也不遗留测试runtime；这不是正式成功路径的一部分。
        await references.controller?.stop()
    }

    private func makeParkedRecoveryWeakReferences() async throws -> ControlWeakRuntime {
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        let play = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await play.value
        fixture.owner.monitor.emit(.interruptionBegan)
        await settle {
            controlOwnedRecords(fixture.registry).contains {
                if case .controllerCleanup(let runner) = $0.payload { return runner.dispositionWaiter != nil }
                return false
            }
        }
        let record = try XCTUnwrap(controlOwnedRecords(fixture.registry).first {
            if case .controllerCleanup(let runner) = $0.payload { return runner.dispositionWaiter != nil }
            return false
        })
        guard case .controllerCleanup(let runner) = record.payload else { throw ControlTaskRegistry.Failure.invalidGroup }
        let references = ControlWeakRuntime()
        references.controller = fixture.controller
        references.registry = fixture.registry
        references.runner = runner
        return references
    }

    func testProductionReadyConsumesExactParentAndLaterBufferingReadySurvivesFortySeconds() async throws {
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        let request = fixture.request()
        let play = Task { await fixture.controller.play(request) }
        await establishStableRoute(fixture, clock: clock)
        await play.value
        let backend = try XCTUnwrap(fixture.factory.backends.first)
        XCTAssertNotNil(fixture.registry.playbackDeadlineScheduleSnapshot().playbackOperation)
        backend.emit(.ready(readinessCycle: 0))
        await settle { await fixture.controller.currentStateForTesting == .playing(request) }
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot()?.parentDeadline,
            "SampleBuffer实际readiness观察由Authority消费当前准确interval，不能留下40秒parent")
        XCTAssertNil(fixture.registry.playbackDeadlineScheduleSnapshot().playbackOperation)
        clock.advance(nanoseconds: 40_000_000_000)
        fixture.registry.executor.sync {}
        await assertFailed(fixture.controller, expected: false)
        backend.emit(.phase(.buffering, readinessCycle: 0))
        await settle { await fixture.controller.currentStateForTesting == .buffering(request) }
        backend.emit(.ready(readinessCycle: 0))
        await settle { await fixture.controller.currentStateForTesting == .playing(request) }
        let state = await fixture.controller.currentStateForTesting
        XCTAssertEqual(state, .playing(request), "parent已消费不应吞掉同interval的后续合法ready")
        if state != .playing(request) {
            let attachment = XCTAttachment(string: "ready后继诊断：context=\(String(describing: fixture.registry.outputResourceContextSnapshot()))；safety=\(fixture.registry.executor.safetyIngress.snapshot)；route=\(String(describing: fixture.registry.stableRouteCommitSnapshot()))；records=\(controlOwnedRecords(fixture.registry))")
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 1)
        await fixture.controller.stop()
    }

    func testPlayingPublicationCannotOverwriteSafetyFailureConsumedByItsOwnBarrier() async throws {
        let clock = ManualPlaybackClock(100)
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max, initialNamespace: .systemEvent)
        let fixture = try ControlRuntimeFixture(allocator: allocator, clock: clock)
        let request = fixture.request()
        let play = Task { await fixture.controller.play(request) }
        await establishStableRoute(fixture, clock: clock)
        await play.value
        var state: PlaybackState = .idle
        fixture.registry.executor.sync {
            fixture.owner.monitor.emit(.interruptionBegan)
            // source尚不能进入；publication自身的barrier先看到sticky failure。
            fixture.registry.publishState(.playing(request))
            state = fixture.registry.playbackStateSnapshot()
        }
        XCTAssertNotEqual(state, .playing(request), "安全失败不能被同transaction尾部无条件playing覆盖")
        await settle { fixture.registry.cleanupReservationSnapshot() == nil }
        await fixture.controller.stop()
    }

    func testRuntimeOwnsExactlyEightBudgetSlotsAndOneIndependentStabilitySource() async throws {
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, 2, "预算和120ms稳定源各一个，不能有第三个")
        let play = Task { await fixture.controller.play(fixture.request()) }
        await waitForStabilityArm(fixture)
        let original = try XCTUnwrap(fixture.registry.playbackDeadlineScheduleSnapshot().ordinaryRoute)
        clock.fireDeadlineTimerEarly()
        fixture.registry.executor.sync {}
        fixture.registry.executor.sync {}
        let rearmed = try XCTUnwrap(fixture.registry.playbackDeadlineScheduleSnapshot().ordinaryRoute)
        XCTAssertEqual(rearmed.armNonce, original.armNonce + 1,
            "生产早醒只能执行一次budget CAS；deliver在途不得递归reconcile并再次签票")
        await establishStableRoute(fixture, clock: clock)
        await play.value
        await fixture.controller.stop()
    }

    func testBlockedFactoryAutomaticallyFailsAtExactParentBoundaryAndRetainsOriginalRunner() async throws {
        try await checkBlockedStage(.factory)
    }
    func testBlockedPrepareAutomaticallyFailsAtExactParentBoundaryAndRetainsOriginalRunner() async throws {
        try await checkBlockedStage(.prepare)
    }
    func testBlockedBackendActivationAutomaticallyFailsWithoutAuthorizingSuccessor() async throws {
        try await checkBlockedStage(.activation)
    }
    func testBlockedSuspendAutomaticallyFailsAtExactOneSecondBoundaryWithoutSecondCleanup() async throws {
        try await checkBlockedStage(.suspend)
    }
    func testBlockedRetirementAutomaticallyFailsAtOriginalFiveSecondCleanupBoundary() async throws {
        try await checkBlockedStage(.retirement)
    }

    func testBlockedSDKActivationAutomaticallyFailsAtExactAcquisitionBoundaryAndKeepsPermit() async throws {
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        let gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "真实SDK activation已进入")
        fixture.sdk.lock.withLock { fixture.sdk.onActivate = { entered.fulfill(); gate.wait() } }
        let play = Task { await fixture.controller.play(fixture.request()) }
        await fulfillment(of: [entered], timeout: 2)
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let deadline = try XCTUnwrap(context.acquisitionDeadline)
        clock.set(deadline.anchorInstant + 5_000_000_000 - 1)
        fixture.registry.executor.sync {}
        await assertFailed(fixture.controller, expected: false)
        clock.advance(nanoseconds: 1)
        fixture.registry.executor.sync {}
        await settle { await self.failed(fixture.controller) }
        await assertFailed(fixture.controller, expected: true)
        XCTAssertNotNil(fixture.registry.cleanupReservationSnapshot())
        XCTAssertNotNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertEqual(fixture.factory.backends.count, 0)
        gate.signal()
        fixture.sdk.lock.withLock { fixture.sdk.onActivate = nil }
        await play.value
        await settle { fixture.registry.cleanupReservationSnapshot() == nil }
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot(), "迟到SDK completion必须自动接回原terminal owner")
        await fixture.controller.stop()
    }

    func testSystemIdentityExhaustionAutomaticallyStartsReservedTerminalOwner() async throws {
        try await checkExhaustion(callback: true)
        // 非callback的applyUserControl fail-closed必须使用同一原owner入口，而非play catch补丁。
        try await checkExhaustion(callback: true, userControl: true)
    }
    func testNonCallbackIdentityExhaustionUsesSameStickyWakeWithoutAnotherInput() async throws {
        try await checkExhaustion(callback: false)
    }

    func testRecoveryRunnerFailClosedUpgradesWithinOriginalTaskAndReleasesLease() async throws {
        let clock = ManualPlaybackClock(100)
        let gate = ControlOperationGate()
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max - 1, initialNamespace: .systemEvent)
        let fixture = try ControlRuntimeFixture(factory: .init(retirementGate: gate), allocator: allocator, clock: clock)
        let play = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await play.value
        fixture.owner.monitor.emit(.interruptionBegan)
        await settle { await gate.hasEntered }
        let entered = await gate.hasEntered
        XCTAssertTrue(entered)
        let original = try XCTUnwrap(controlOwnedRecords(fixture.registry).first {
            if case .controllerCleanup = $0.payload { return true }; return false
        })
        guard case .controllerCleanup(let runner) = original.payload else { return XCTFail("缺原runner") }
        let originalTask = runner.task
        fixture.owner.monitor.emit(.mediaServicesWereReset)
        await settle { await self.failed(fixture.controller) }
        await assertFailed(fixture.controller, expected: true)
        XCTAssertEqual(runner.task, originalTask, "fail-closed不能替换已运行的recovery Task")
        XCTAssertEqual(controlOwnedRecords(fixture.registry).filter {
            if case .controllerCleanup = $0.payload { return true }; return false
        }.count, 1)
        await gate.release()
        await settle { fixture.registry.cleanupReservationSnapshot() == nil }
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot(), "原recovery body须在同Task内继续terminal release")
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertEqual(fixture.factory.backends.first?.retirementEpochs.count, 1)
        XCTAssertLessThanOrEqual(fixture.factory.outputConcurrency.maximum, 1)
        await fixture.controller.stop()
    }

    func testCancelledPlayWaitingForCleanupCannotAcquireAfterEarlyScopedClose() async throws {
        let gate = ControlOperationGate()
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        let initial = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await initial.value
        let previous = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let receiver = ControlOrphanCleanupReceiver(controller: fixture.controller, gate: gate)
        XCTAssertTrue(fixture.registry.cancelPlaybackRequest(previous.sessionIdentity))
        let owner = try XCTUnwrap(fixture.registry.beginOutputTransition(contextNonce: previous.contextNonce,
            reason: .stop, anchorInstant: clock.nowNanoseconds, teardown: true))
        XCTAssertTrue(fixture.registry.startOwnedTerminalCleanup(owner: owner,
            receiver: receiver, terminalState: .stopped))
        await gate.waitUntilEntered()
        let request = fixture.request()
        let play = Task { await fixture.controller.play(request) }
        func joinedCleanup() -> Bool {
            fixture.registry.executor.sync {
                controlOwnedRecords(fixture.registry).contains {
                    guard case .controllerCleanup(let runner) = $0.payload else { return false }
                    return runner.joinRequested
                }
            }
        }
        await settle { joinedCleanup() }
        XCTAssertTrue(joinedCleanup())
        play.cancel()
        await fixture.controller.stop(requestID: request.id)
        fixture.owner.monitor.emit(.mediaServicesWereReset)
        await gate.release()
        await play.value
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot())
        XCTAssertNil(fixture.registry.playbackRequestAdmissionSnapshot())
        XCTAssertEqual(fixture.factory.backends.count, 1)
        await fixture.controller.stop()
    }

    func testPlayWaitingForRealCleanupCannotConsumeANewerResetGate() async throws {
        let gate = ControlOperationGate()
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        let initial = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await initial.value
        let previous = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let receiver = ControlOrphanCleanupReceiver(controller: fixture.controller, gate: gate)
        XCTAssertTrue(fixture.registry.cancelPlaybackRequest(previous.sessionIdentity))
        let cleanupOwner = try XCTUnwrap(fixture.registry.beginOutputTransition(contextNonce: previous.contextNonce,
            reason: .stop, anchorInstant: fixture.registry.clock.nowNanoseconds, teardown: true))
        XCTAssertTrue(fixture.registry.startOwnedTerminalCleanup(owner: cleanupOwner,
            receiver: receiver, terminalState: .stopped))
        await gate.waitUntilEntered()
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot())
        let replacementRequest = fixture.request()
        let replacement = Task { await fixture.controller.play(replacementRequest) }
        func joinedOriginalCleanup() -> Bool {
            var joined = false
            fixture.registry.executor.sync {
                joined = controlOwnedRecords(fixture.registry).contains {
                    guard case .controllerCleanup(let runner) = $0.payload else { return false }
                    return runner.joinRequested
                }
            }
            return joined
        }
        await settle { joinedOriginalCleanup() }
        XCTAssertTrue(joinedOriginalCleanup(), "B must reach the real pre-admission cleanup await before reset")
        XCTAssertNil(fixture.registry.playbackRequestAdmissionSnapshot())
        fixture.owner.monitor.emit(.mediaServicesWereReset)
        let resetEpoch = fixture.registry.executor.safetyIngress.snapshot.mediaServicesEpoch
        await gate.release()
        await settle {
            fixture.registry.outputResourceContextSnapshot()?.sessionIdentity.requestID == replacementRequest.id &&
                fixture.registry.registeredAudioSessionPhase()?.processReceipt?.identity.mediaServicesEpoch == resetEpoch
        }
        let pending = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertEqual(pending.sessionIdentity.requestID, replacementRequest.id, "The latest request must remain retained")
        XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.interruptionVeto)
        guard case .coldStart(let budget) = pending.parentDeadline else {
            await fixture.controller.stop()
            await replacement.value
            return XCTFail("The pending replacement must retain its original cold-start budget")
        }
        XCTAssertNil(budget.runningSince)
        XCTAssertEqual(try budget.effectiveElapsed(at: budget.originInstant + 120_000_000_000), 0)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 1)
        XCTAssertEqual(fixture.factory.backends.count, 1)
        await settle { await fixture.controller.currentStateForTesting == .paused(replacementRequest) }
        let remaining = try XCTUnwrap(pending.acquisitionDeadline).remainingNanoseconds(at: clock.nowNanoseconds)
        XCTAssertNil(fixture.registry.playbackDeadlineScheduleSnapshot().acquisition)
        clock.advance(nanoseconds: 120_000_000_000)
        fixture.registry.executor.sync {}
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.acquisitionDeadline?
            .remainingNanoseconds(at: clock.nowNanoseconds), remaining,
            "Manual user waiting cannot consume or refill the remaining physical-call allowance")
        await assertFailed(fixture.controller, expected: false)
        await fixture.controller.setPaused(true)
        await fixture.controller.setPaused(true)
        clock.advance(nanoseconds: 60_000_000_000)
        fixture.registry.executor.sync {}
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.acquisitionDeadline?
            .remainingNanoseconds(at: clock.nowNanoseconds), remaining,
            "Repeated pause while physically parked cannot refill the acquisition allowance")
        let activationEntered = expectation(description: "Manual resume claimed its exact physical activation")
        let activationGate = DispatchSemaphore(value: 0)
        fixture.sdk.lock.withLock {
            fixture.sdk.onActivate = { activationEntered.fulfill(); activationGate.wait() }
        }
        defer { activationGate.signal() }
        await fixture.controller.setPaused(false)
        await fulfillment(of: [activationEntered], timeout: 2)
        let resumedDeadline = try XCTUnwrap(fixture.registry.playbackDeadlineScheduleSnapshot().acquisition)
        XCTAssertFalse(resumedDeadline.isParked)
        XCTAssertEqual(resumedDeadline.remainingNanoseconds(at: clock.nowNanoseconds), remaining)
        let scheduler = try XCTUnwrap(fixture.registry.debugDeadlineScheduler)
        XCTAssertEqual(scheduler.acquisitionDeadlineSnapshot(), resumedDeadline,
            "The real physical claim must rearm the original scheduler with the unspent allowance")
        fixture.sdk.lock.withLock { fixture.sdk.onActivate = nil }
        activationGate.signal()
        await establishStableRoute(fixture, clock: clock)
        await replacement.value
        XCTAssertFalse(fixture.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 2)
        XCTAssertEqual(fixture.factory.backends.last?.activationCount, 1)
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.sessionIdentity.requestID, replacementRequest.id)
        await fixture.controller.stop()
    }

    func testPauseAndResumeDuringPhysicalAcquisitionDoNotCreateBackendCleanupOwner() async throws {
        let categoryEntered = expectation(description: "Original acquisition configuration is physically in flight")
        let sdk = ControlSDKGate(categoryOrdinal: 1, entered: { categoryEntered.fulfill() })
        defer { sdk.gate.signal() }
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "pause-acquisition",
            streamURL: URL(string: "http://localhost/pause-acquisition.m3u8")!, title: "Pending acquisition")
        let play = Task { await controller.play(request) }
        await fulfillment(of: [categoryEntered], timeout: 2)
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(original.phase, .pendingLeaseAcquisition)
        XCTAssertNil(original.owner)
        let configuration = try XCTUnwrap(controlOwnedRecords(registry).first {
            $0.slot == .audioSessionRecovery && $0.phase == .running
        }?.controlTaskTicket)
        func physicalPermitNonce() -> UInt64? {
            registry.debugAudioSessionPermitInfo?.recordNonce
        }
        XCTAssertEqual(physicalPermitNonce(), configuration.nonce)
        for paused in [true, true, false] {
            await controller.setPaused(paused)
            let pending = try XCTUnwrap(registry.outputResourceContextSnapshot())
            XCTAssertEqual(pending.sessionIdentity, original.sessionIdentity)
            XCTAssertEqual(pending.sourceTask, original.sourceTask)
            XCTAssertEqual(pending.phase, .pendingLeaseAcquisition)
            XCTAssertNil(pending.owner, "Pending intent cannot leave a phantom pause owner for cold-start preparation")
            XCTAssertNil(pending.suspend)
            XCTAssertEqual(registry.executor.safetyIngress.snapshot.userPaused, paused)
            XCTAssertFalse(try XCTUnwrap(pending.acquisitionDeadline).isParked,
                "User pause cannot freeze an in-flight physical configuration call")
            XCTAssertEqual(registry.phase(of: configuration), .running)
            XCTAssertEqual(physicalPermitNonce(), configuration.nonce,
                "Intent updates cannot fabricate completion of the original physical call")
            XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 0)
            XCTAssertTrue(factory.backends.isEmpty)
        }
        sdk.gate.signal()
        await play.value
        XCTAssertEqual(factory.backends.count, 1)
        XCTAssertEqual(factory.backends.first?.activationCount, 1)
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 1)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionIdentity, original.sessionIdentity)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.owner)
        await controller.stop()
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
    }

    func testPostResetNewPlayRebuildsConfigurationOnlyAfterOriginalCleanupReturns() async throws {
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture()
        await fixture.controller.play(fixture.request())
        let previous = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let receiver = ControlOrphanCleanupReceiver(controller: fixture.controller, gate: gate)
        XCTAssertTrue(fixture.registry.cancelPlaybackRequest(previous.sessionIdentity))
        let cleanupOwner = try XCTUnwrap(fixture.registry.beginOutputTransition(contextNonce: previous.contextNonce,
            reason: .stop, anchorInstant: fixture.registry.clock.nowNanoseconds, teardown: true))
        XCTAssertTrue(fixture.registry.startOwnedTerminalCleanup(owner: cleanupOwner,
            receiver: receiver, terminalState: .stopped))
        await gate.waitUntilEntered()
        fixture.owner.monitor.emit(.mediaServicesWereReset)
        let next = fixture.request()
        let replacement = Task { await fixture.controller.play(next) }
        await settle {
            fixture.registry.executor.sync {
                controlOwnedRecords(fixture.registry).contains {
                    guard case .controllerCleanup(let runner) = $0.payload else { return false }
                    return runner.joinRequested
                }
            }
        }
        XCTAssertNil(fixture.registry.playbackRequestAdmissionSnapshot())
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 1)
        await gate.release()
        await replacement.value
        XCTAssertFalse(fixture.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.sessionIdentity.requestID, next.id)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 2)
        XCTAssertEqual(fixture.factory.backends.last?.activationCount, 1)
        await fixture.controller.stop()
    }

    func testSecondResetDuringNewPlayConfigurationCannotBeClearedByOldCompletion() async throws {
        let entered = expectation(description: "Fresh post-reset configuration entered the physical SDK")
        let sdk = ControlSDKGate(categoryOrdinal: 1, entered: { entered.fulfill() })
        let registry = ControlTaskRegistry()
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        owner.monitor.emit(.mediaServicesWereReset)
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "reset-configuration",
            streamURL: URL(string: "http://localhost/reset.m3u8")!, title: "Reset configuration")
        let play = Task { await controller.play(request) }
        await fulfillment(of: [entered], timeout: 2)
        defer { sdk.gate.signal() }
        let stale = try XCTUnwrap(controlOwnedRecords(registry).first {
            $0.slot == .audioSessionRecovery && $0.phase == .running
        }?.controlTaskTicket)
        owner.monitor.emit(.mediaServicesWereReset)
        let latestEpoch = registry.executor.safetyIngress.snapshot.mediaServicesEpoch
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        sdk.gate.signal()
        await settle {
            guard let phase = registry.phase(of: stale) else { return true }
            if case .terminal = phase { return true }
            return false
        }
        if let phase = registry.phase(of: stale) {
            guard case .terminal = phase else {
                await controller.stop()
                await play.value
                return XCTFail("The old physical configuration completion must settle its original record")
            }
        }
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.mediaServicesEpoch, latestEpoch)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 0)
        await controller.stop()
        await play.value
    }

    func testFreshPostResetPhysicalConfigurationStillTimesOutAtItsOriginalDeadline() async throws {
        let entered = expectation(description: "Physical configuration remains in flight")
        let sdk = ControlSDKGate(categoryOrdinal: 1, entered: { entered.fulfill() })
        let clock = ManualPlaybackClock(100)
        let registry = ControlTaskRegistry(clock: clock)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        owner.monitor.emit(.mediaServicesWereReset)
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "reset-timeout",
            streamURL: URL(string: "http://localhost/reset.m3u8")!, title: "Reset timeout")
        let play = Task { await controller.play(request) }
        await fulfillment(of: [entered], timeout: 2)
        defer { sdk.gate.signal() }
        let deadline = try XCTUnwrap(registry.outputResourceContextSnapshot()?.acquisitionDeadline)
        XCTAssertFalse(deadline.isParked)
        clock.set(deadline.deadlineInstant)
        registry.executor.sync {}
        await settle { await self.failed(controller) }
        await assertFailed(controller, expected: true)
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 0)
        sdk.gate.signal()
        await play.value
        await controller.stop()
    }

    func testAcquisitionPhysicalAllowanceDoesNotRefillAcrossRepeatedManualWaits() throws {
        let registry = ControlTaskRegistry()
        let admission = try registry.admitPlaybackRequest(requestID: UUID())
        let acquisition = try XCTUnwrap(registry.beginOutputAcquisition(admission: admission,
            resetRecoveryMandatorySuffix: 3_000_000_000))
        var deadline = try AudioSessionAcquisitionDeadline(acquisitionTicket: acquisition, anchorInstant: 100)
        deadline.park(at: 2_000_000_100)
        deadline.park(at: 100_000_000_100)
        XCTAssertEqual(deadline.remainingNanoseconds(at: 100_000_000_100), 3_000_000_000)
        XCTAssertFalse(deadline.isExpired(at: 100_000_000_100))
        try deadline.resume(at: 100_000_000_100)
        deadline.park(at: 101_000_000_100)
        XCTAssertEqual(deadline.remainingNanoseconds(at: 200_000_000_100), 2_000_000_000)
        try deadline.resume(at: 200_000_000_100)
        XCTAssertEqual(deadline.remainingNanoseconds(at: 201_000_000_100), 1_000_000_000)
        XCTAssertTrue(deadline.isExpired(at: 202_000_000_100))
    }

    func testAdmissionKeepsResetGateAndBudgetFrozenWhenOriginalActionEpochIsObsolete() throws {
        for newerBegan in [false, true] {
            let registry = ControlTaskRegistry()
            let ingress = registry.executor.safetyIngress
            let monitor = SystemAudioEventMonitor(safetyIngress: ingress)
            if newerBegan { monitor.emit(.mediaServicesWereReset) }
            let original = AudioSessionLifecycleEpoch(ingress.snapshot)
            monitor.emit(newerBegan ? .interruptionBegan : .mediaServicesWereReset)
            let admission = try registry.admitPlaybackRequest(requestID: UUID(), expectedEpoch: original)
            XCTAssertEqual(registry.playbackRequestAdmissionSnapshot(), admission)
            XCTAssertTrue(ingress.snapshot.mediaServicesResumeRequired)
            XCTAssertTrue(ingress.snapshot.interruptionVeto)
            guard case .coldStart(let budget) = admission else { return XCTFail("Missing pending admission") }
            XCTAssertNil(budget.runningSince)
            XCTAssertEqual(try budget.effectiveElapsed(at: budget.originInstant + 120_000_000_000), 0)
        }
    }

    func testNewPlayAfterResetCanConsumeOnlyItsMatchingManualResumeGate() throws {
        let registry = ControlTaskRegistry()
        let ingress = registry.executor.safetyIngress
        let monitor = SystemAudioEventMonitor(safetyIngress: ingress)
        monitor.emit(.mediaServicesWereReset)
        let original = AudioSessionLifecycleEpoch(ingress.snapshot)
        let admission = try registry.admitPlaybackRequest(requestID: UUID(), expectedEpoch: original)
        XCTAssertFalse(ingress.snapshot.mediaServicesResumeRequired)
        XCTAssertFalse(ingress.snapshot.interruptionVeto)
        guard case .coldStart(let budget) = admission else { return XCTFail("Missing current admission") }
        XCTAssertNotNil(budget.runningSince)
    }

    func testAdmissionCASRejectsTailInstalledAfterJoinWithoutAllocatingAnotherIdentity() async throws {
        let clock = ManualPlaybackClock(100)
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(clock: clock)
        let play = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await play.value
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let oldSession = context.sessionIdentity
        await fixture.registry.joinAutomaticCleanupTailBeforeAdmission()
        let receiver = ControlOrphanCleanupReceiver(controller: fixture.controller, gate: gate)
        XCTAssertTrue(fixture.registry.cancelPlaybackRequest(oldSession))
        let owner = try XCTUnwrap(fixture.registry.beginOutputTransition(contextNonce: context.contextNonce,
            reason: .stop, anchorInstant: clock.nowNanoseconds, teardown: true))
        XCTAssertTrue(fixture.registry.startOwnedTerminalCleanup(owner: owner, receiver: receiver, terminalState: .stopped))
        await gate.waitUntilEntered()
        let entered = await gate.hasEntered
        XCTAssertTrue(entered)
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot(), "必须是真实资源CAS已清空的孤儿尾")
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot())
        XCTAssertEqual(fixture.registry.occupancy.groups, 0)
        let orphan = try XCTUnwrap(controlOwnedRecords(fixture.registry).first {
            if case .controllerCleanup = $0.payload { return true }; return false
        })
        XCTAssertTrue(controlOwnedRecordHasActiveTask(orphan), "receiver尚未返回，原Task仍由固定record持有")
        XCTAssertThrowsError(try fixture.registry.admitPlaybackRequest(requestID: UUID()),
            "孤儿tail必须在同Cell、分配新身份前拒绝admission")
        XCTAssertNil(fixture.registry.playbackRequestAdmissionSnapshot())
        await gate.release()
        await fixture.registry.joinAutomaticCleanupTailBeforeAdmission()
        XCTAssertFalse(controlOwnedRecords(fixture.registry).contains { $0.controlTaskTicket == orphan.controlTaskTicket })
        let admitted = try fixture.registry.admitPlaybackRequest(requestID: UUID())
        guard case .coldStart(let value) = admitted else { return XCTFail("缺准确admission") }
        XCTAssertEqual(value.identity.sessionIdentity.sessionID, oldSession.sessionID + 1,
            "被tail拒绝的尝试不能分配session/deadline身份")
        _ = fixture.registry.cancelPlaybackRequest(value.identity.sessionIdentity)
    }

    func testOwnerGroupRelayIsJoinedBeforeStopReleasesTheOriginalLease() async throws {
        let fixture = try ControlRuntimeFixture()
        await fixture.controller.play(fixture.request())
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let gate = ControlOperationGate()
        let ticket = try fixture.registry.enqueue(group: context.reservation.ownerGroup,
            slot: .systemEventRelay, policy: .safetyBypass)
        let relay = PlaybackSessionEventRelay(identity: .init(sessionID: context.sessionIdentity.sessionID,
            requestID: context.sessionIdentity.requestID)) { _, _ in await gate.enter() }
        XCTAssertTrue(fixture.registry.bindEventRelay(relay, to: ticket))
        relay.send(.ready(readinessCycle: 0))
        await gate.waitUntilEntered()
        let finished = ControlCompletionObservation()
        let stop = Task { await fixture.controller.stop(); finished.complete() }
        await settle {
            controlOwnedRecords(fixture.registry).contains {
                guard $0.controlTaskTicket == ticket, case .eventDrain(let runner) = $0.payload else { return false }
                return runner.joining
            }
        }
        XCTAssertFalse(finished.value, "同组relay的真实receiver未退出，stop不能归还lease")
        XCTAssertNotNil(fixture.registry.ownedResourceSnapshot())
        await gate.release()
        await stop.value
        XCTAssertFalse(controlOwnedRecords(fixture.registry).contains { $0.controlTaskTicket == ticket })
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot())
        XCTAssertEqual(fixture.registry.occupancy.groups, 0)
    }

    func testCleanupRejectsLateRelayBindingAcrossOwnerSiblingAndDescendantSlots() async throws {
        let suspension = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(suspensionGate: suspension))
        await fixture.controller.play(fixture.request())
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let registry = fixture.registry
        let sibling = try registry.createGroup(resource: .context(session: context.sessionIdentity, nonce: 901),
            parent: context.reservation.ownerGroup)
        let descendant = try registry.createGroup(resource: .context(session: context.sessionIdentity, nonce: 902), parent: sibling)
        let spare = try registry.createGroup(resource: .context(session: context.sessionIdentity, nonce: 903),
            parent: context.reservation.ownerGroup)
        let groups = [context.reservation.ownerGroup, sibling, descendant]
        let tickets = try groups.map { try registry.enqueue(group: $0, slot: .systemEventRelay, policy: .safetyBypass) }
        let gate = ControlOperationGate()
        let blocking = PlaybackSessionEventRelay(identity: .init(sessionID: context.sessionIdentity.sessionID,
            requestID: context.sessionIdentity.requestID)) { _, _ in await gate.enter() }
        // 最后一个槽的receiver阻塞，确保前两个未绑定槽已经被清理游标越过。
        XCTAssertTrue(registry.bindEventRelay(blocking, to: tickets[2]))
        blocking.send(.ready(readinessCycle: 0))
        await gate.waitUntilEntered()
        let pause = Task { await fixture.controller.setPaused(true) }
        await suspension.waitUntilEntered()
        let stop = Task { await fixture.controller.stop() }
        await settle { registry.outputResourceContextSnapshot()?.owner?.reason == .stop }
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner?.reason, .stop)
        // pause原调用尚未退出，cleanup已取得owner但relay游标尚未启动，组仍未被扫描封口。
        for ticket in tickets.prefix(2) {
            let late = PlaybackSessionEventRelay(identity: .init(sessionID: context.sessionIdentity.sessionID,
                requestID: context.sessionIdentity.requestID)) { _, _ in XCTFail("游标开始前也不能补绑") }
            XCTAssertFalse(registry.bindEventRelay(late, to: ticket))
        }
        XCTAssertThrowsError(try registry.enqueue(group: spare, slot: .accounting, policy: .routeNeutral),
            "空的兄弟组不能在cleanup owner产生之后新分配relay record")
        await suspension.release()
        await pause.value
        let joined = expectation(description: "cleanup游标进入原后代relay的真实join")
        let observation = Task {
            while !Task.isCancelled {
                if controlOwnedRecords(registry).contains(where: {
                    guard $0.controlTaskTicket == tickets[2], case .eventDrain(let runner) = $0.payload else { return false }
                    return runner.joining
                }) { joined.fulfill(); return }
                await Task.yield()
            }
        }
        await fulfillment(of: [joined], timeout: 2)
        observation.cancel()
        await observation.value
        XCTAssertTrue(controlOwnedRecords(registry).contains {
            guard $0.controlTaskTicket == tickets[2], case .eventDrain(let runner) = $0.payload else { return false }
            return runner.joining
        }, "真实游标必须已越过前面的未bind槽，并阻塞在后代receiver")
        XCTAssertEqual(registry.phase(of: tickets[0]), .terminal(.canceled),
            "未绑定的准确旧票必须被游标取消，仍属当前输出图时由原cleanup统一释放")
        for (group, ticket) in zip(groups, tickets) {
            let late = PlaybackSessionEventRelay(identity: .init(sessionID: context.sessionIdentity.sessionID,
                requestID: context.sessionIdentity.requestID)) { _, _ in XCTFail("已撤权的late relay不得运行") }
            XCTAssertFalse(registry.bindEventRelay(late, to: ticket), "准确旧票不得在游标后补绑/替换")
            XCTAssertThrowsError(try registry.enqueue(group: group, slot: .systemEventRelay, policy: .safetyBypass))
        }
        await gate.release()
        await stop.value
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testSecondAdmissionExhaustionAutomaticallyCleansAlreadyAudibleOriginalOutput() async throws {
        let clock = ManualPlaybackClock(100)
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max - 1, initialNamespace: .session)
        let fixture = try ControlRuntimeFixture(allocator: allocator, clock: clock)
        let first = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await first.value
        XCTAssertEqual(fixture.factory.outputConcurrency.current, 1)
        let backend = try XCTUnwrap(fixture.factory.backends.first)
        await fixture.controller.play(fixture.request())
        await assertFailed(fixture.controller, expected: true)
        await settle { fixture.registry.cleanupReservationSnapshot() == nil }
        XCTAssertEqual(backend.suspensionEpochs.count, 1, "admission分配失败不能仅发布failed而留下旧正rate输出")
        XCTAssertEqual(backend.retirementEpochs.count, 1)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.deactivateCallCount }, 1)
        XCTAssertEqual(fixture.factory.outputConcurrency.current, 0)
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot())
        await fixture.controller.stop()
    }

    func testNewSessionInheritsPhysicalResumeVetoAndExplicitResumeUsesItsRealLease() async throws {
        let clock = ManualPlaybackClock(100)
        let fixture = try ControlRuntimeFixture(clock: clock)
        let first = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await first.value
        fixture.owner.monitor.emit(.interruptionBegan)
        fixture.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        await settle {
            if case .paused = await fixture.controller.currentStateForTesting { return true }; return false
        }
        let request = fixture.request()
        let next = Task { await fixture.controller.play(request) }
        await settle {
            guard let context = fixture.registry.outputResourceContextSnapshot(), context.sessionIdentity.requestID == request.id,
                  let source = context.sourceTask, let registration = fixture.registry.audioSessionRegistration(for: source)
            else { return false }
            return fixture.registry.acquisitionIsParkedForPhysicalResume(registration)
        }
        XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.interruptionVeto)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 1,
            "新admission不得清除ended(false)的物理veto")
        let current = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        if current.sessionIdentity.requestID != request.id {
            let state = await fixture.controller.currentStateForTesting
            let records = controlOwnedRecords(fixture.registry).map {
                "\($0.slot):\($0.phase):task=\($0.controlTaskTicket.nonce):group=\($0.groupTicket.nonce):payload=\(String(describing: $0.payload))"
            }
            let diagnostic = XCTAttachment(string: "新lease尚未建立：state=\(state)；admission=\(String(describing: fixture.registry.playbackRequestAdmissionSnapshot()))；context=\(current)；records=\(records)")
            diagnostic.lifetime = .keepAlways
            add(diagnostic)
        }
        XCTAssertEqual(current.sessionIdentity.requestID, request.id)
        XCTAssertNil(current.interruptionProof, "fresh acquisition不伪造已有输出的drain proof")
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        XCTAssertEqual(phase.acquisitionOwnershipProof?.sessionIdentity, current.sessionIdentity)
        XCTAssertEqual(phase.acquisitionOwnershipProof?.contextNonce, current.contextNonce)
        XCTAssertNotNil(phase.configuredReceipt)
        let safety = fixture.registry.executor.safetyIngress.snapshot
        let callsBeforeWaitingResume = fixture.sdk.lock.withLock { fixture.sdk.calls }
        XCTAssertEqual(fixture.registry.performOutputUserControl(.init(kind: .resume,
            sessionIdentity: current.sessionIdentity, expectedOwner: current.owner, contextNonce: current.contextNonce,
            interruptionEpoch: safety.interruptionEpoch, mediaServicesEpoch: safety.mediaServicesEpoch,
            resetPreRouteBinding: current.resetPreRouteBinding)), .acceptedWaiting,
            "无lease/proof的普通resume只能登记等待，不能清除物理veto")
        XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.interruptionVeto)
        XCTAssertTrue(try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()).userResumeRequested)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.calls }, callsBeforeWaitingResume,
            "等待中的resume不能产生任何SDK副作用")
        await fixture.controller.setPaused(false)
        await settle { fixture.sdk.lock.withLock { fixture.sdk.activateCallCount == 2 } }
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 2,
            "用户resume必须验证新lease的proof并进入真实SDK，不能只改门面标志")
        XCTAssertFalse(try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()).userResumeRequested,
            "真实lease/proof开始消费恢复后必须清除已登记意图")
        if fixture.sdk.lock.withLock({ fixture.sdk.activateCallCount == 2 }) {
            await establishStableRoute(fixture, clock: clock)
            // play会join原factory/prepare/activation runner；backend被追加本身不是activation完成证明。
            await next.value
        }
        XCTAssertEqual(fixture.factory.backends.count, 2)
        XCTAssertEqual(fixture.factory.backends.last?.activationCount, 1)
        XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 1)
        // RED也准确取消当前admission，让测试本身不留下阻塞任务。
        await fixture.controller.stop()
        await next.value
    }

    private enum Stage { case factory, prepare, activation, suspend, retirement }

    private func checkBlockedStage(_ stage: Stage) async throws {
        let clock = ManualPlaybackClock(100)
        let gate = ControlOperationGate()
        let factory = ControlPreparedFactory(prepareGate: stage == .prepare ? gate : nil,
            retirementGate: stage == .retirement ? gate : nil,
            factoryGate: stage == .factory ? gate : nil,
            activationGate: stage == .activation ? gate : nil,
            suspensionGate: stage == .suspend ? gate : nil)
        let fixture = try ControlRuntimeFixture(factory: factory, clock: clock)
        let play = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        var cleanup: Task<Void, Never>?
        if stage == .suspend || stage == .retirement {
            await play.value
            cleanup = Task {
                if stage == .suspend { await fixture.controller.setPaused(true) }
                else { await fixture.controller.stop() }
            }
        }
        await settle { await gate.hasEntered }
        let entered = await gate.hasEntered
        XCTAssertTrue(entered, "先证明真实目标调用进入，再移动时钟")
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let reservation = context.reservation
        let boundary: UInt64
        switch stage {
        case .suspend: boundary = try XCTUnwrap(context.suspend).anchorInstant + 1_000_000_000
        case .retirement: boundary = try XCTUnwrap(context.budget).deadlineInstant
        default:
            let parent = try XCTUnwrap(context.parentDeadline)
            let value: PlaybackProgressBudgetTicket
            switch parent { case .coldStart(let p), .outputRecovery(let p): value = p }
            boundary = try XCTUnwrap(value.runningSince) + value.cap - value.accumulatedEffectiveTime
        }
        clock.set(boundary - 1)
        fixture.registry.executor.sync {}
        await assertFailed(fixture.controller, expected: false)
        clock.advance(nanoseconds: 1)
        fixture.registry.executor.sync {}
        await settle { await self.failed(fixture.controller) }
        await assertFailed(fixture.controller, expected: true)
        XCTAssertEqual(fixture.registry.cleanupReservationSnapshot()?.ticket, reservation)
        XCTAssertTrue(controlOwnedRecords(fixture.registry).contains { controlOwnedRecordHasActiveTask($0) }, "原Task尾不能到界时丢弃")
        XCTAssertLessThanOrEqual(controlOwnedRecords(fixture.registry).filter {
            if case .controllerCleanup = $0.payload { return true }; return false
        }.count, 1)
        await gate.release()
        await play.value
        await cleanup?.value
        await settle { fixture.registry.cleanupReservationSnapshot() == nil }
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot(), "原late completion须自动排空，无需stop补救")
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        let tails = controlOwnedRecords(fixture.registry).filter {
            if case .controllerCleanup = $0.payload { return true }; return false
        }
        XCTAssertLessThanOrEqual(tails.count, 1, "资源终态后仍诚实保留至多一个未join原Task尾")
        let groupCount = fixture.registry.debugActiveGroupCount
        XCTAssertEqual(groupCount, 0, "释放业务group不等于伪造Task尾已退出")
        XCTAssertLessThanOrEqual(factory.outputConcurrency.maximum, 1)
        XCTAssertLessThanOrEqual(factory.backends.first?.retirementEpochs.count ?? 0, 1)
        if stage == .factory {
            let oldTickets = tails.map(\.controlTaskTicket)
            let next = Task { await fixture.controller.play(fixture.request()) }
            await establishStableRoute(fixture, clock: clock)
            await next.value
            XCTAssertFalse(controlOwnedRecords(fixture.registry).contains { oldTickets.contains($0.controlTaskTicket) },
                "后继准入之前必须join并移除无reservation的原tail，不能永久占槽")
        }
        await fixture.controller.stop()
    }

    private func checkExhaustion(callback: Bool, userControl: Bool = false) async throws {
        let clock = ManualPlaybackClock(100)
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: callback ? .max : .max - 1,
            initialNamespace: callback ? .systemEvent : .subscription)
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(prepareGate: gate), allocator: allocator, clock: clock)
        let play = Task { await fixture.controller.play(fixture.request()) }
        await establishStableRoute(fixture, clock: clock)
        await settle { await gate.hasEntered }
        let entered = await gate.hasEntered
        XCTAssertTrue(entered)
        let original = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let stream = await fixture.controller.events()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertNotNil(initial)
        let observedFailure = ControlCompletionObservation()
        let observer = Task {
            while let event = await iterator.next() {
                if case .failed = event { observedFailure.complete(); return }
            }
        }
        if userControl {
            clock.set(0)
            await fixture.controller.setPaused(true)
        } else if callback { fixture.owner.monitor.emit(.interruptionBegan) }
        else {
            // 真实Registry非callback入口发生checked分配失败；不直接测试allocator私用路径。
            let rejected = fixture.registry.makeStateStream()
            withExtendedLifetime(rejected) {}
        }
        // 此后不发stop/resume，也不通过snapshot主动触发耗尽检查；只等原source与actor。
        await settle { observedFailure.value }
        XCTAssertTrue(observedFailure.value, "只能由真实公开stream观察failed，不能用getter替原source推进耗尽")
        observer.cancel()
        await observer.value
        if userControl { XCTAssertEqual(fixture.registry.executor.safetyIngress.snapshot.failure, .clockOverflow) }
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.owner?.identity, original.terminalOwner)
        XCTAssertEqual(fixture.registry.cleanupReservationSnapshot()?.ticket, original.ticket)
        await gate.release()
        await play.value
        await settle { fixture.registry.cleanupReservationSnapshot() == nil }
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot())
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertEqual(fixture.factory.backends.first?.activationCount, 0)
        await fixture.controller.stop()
    }

    private func establishStableRoute(_ fixture: ControlRuntimeFixture, clock: ManualPlaybackClock) async {
        await waitForStabilityArm(fixture)
        fixture.registry.executor.sync {}
        clock.advance(nanoseconds: 120_000_000)
        fixture.registry.executor.sync {}
        await settle { fixture.registry.stableRouteCommitSnapshot() != nil }
        XCTAssertNotNil(fixture.registry.stableRouteCommitSnapshot())
    }

    private func waitForStabilityArm(_ fixture: ControlRuntimeFixture) async {
        await settle {
            fixture.registry.debugHasArmedRouteStabilityCandidate
        }
    }
    private func failed(_ controller: PlaybackController) async -> Bool {
        if case .failed = await controller.currentStateForTesting { return true }; return false
    }
    private func assertFailed(_ controller: PlaybackController, expected: Bool,
        file: StaticString = #filePath, line: UInt = #line) async {
        let value = await failed(controller)
        XCTAssertEqual(value, expected, "公开failed必须在准确边界自动发布", file: file, line: line)
    }
    private func settle(_ condition: () async -> Bool) async {
        for _ in 0..<10_000 { if await condition() { return }; await Task.yield() }
    }
}
