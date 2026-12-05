// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFAudio
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class ControlSafetyIngressRegressionTests: XCTestCase {
    func testSystemRouteNotificationsDriveBackendHandoffsWithoutManualResampling() async throws {
        let center = NotificationCenter()
        let fixture = try ControlRuntimeFixture(notificationCenter: center)
        let request = fixture.request()
        await fixture.controller.play(request)
        XCTAssertEqual(fixture.factory.backends.count, 1)
        for (index, ports, kind) in [(2, PlaybackRoutePorts.airPlay, PlaybackBackendKind.hlsAVPlayer),
                                     (3, .bluetooth, .sampleBuffer)] {
            fixture.sdk.lock.withLock { fixture.sdk.initialPorts = ports }
            center.post(name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue])
            _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
                if fixture.factory.backends.count == index,
                   fixture.factory.backends.last?.activationCount == 1,
                   fixture.registry.outputResourceContextSnapshot()?.desiredBackendKind == kind { return true }
                return false
            }
            XCTAssertEqual(fixture.factory.backends.count, index, "系统通知必须自动启动新后端")
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.desiredBackendKind, kind)
            XCTAssertEqual(fixture.factory.backends.last?.activationCount, 1)
            XCTAssertEqual(fixture.factory.outputConcurrency.current, 1)
            XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 1, "路由交接不能让两个输出同时发声")
        }
        await fixture.controller.stop()
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
    }

    func testConcurrentSystemFoldCannotDeliverEndedBeforeEarlierBeganToProduction() async throws {
        let retirement = ControlOperationGate()
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry,
            sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory(retirementGate: retirement))
        await controller.play(request())

        let beganFolded = expectation(description: "began已经完成同步fold")
        let beganReturned = expectation(description: "began已经投递")
        let endedAttempted = expectation(description: "ended已从并发线程进入emit")
        let endedReturned = expectation(description: "ended已经投递")
        let releaseBegan = DispatchSemaphore(value: 0)
        let endedReachedDeliverySeam = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            owner.monitor.emit(.interruptionBegan, beforeProductionDelivery: {
                beganFolded.fulfill()
                releaseBegan.wait()
            })
            beganReturned.fulfill()
        }
        await fulfillment(of: [beganFolded], timeout: 1)
        DispatchQueue.global().async {
            endedAttempted.fulfill()
            owner.monitor.emit(.interruptionEnded(shouldResume: false), beforeProductionDelivery: {
                endedReachedDeliverySeam.signal()
            })
            endedReturned.fulfill()
        }
        await fulfillment(of: [endedAttempted], timeout: 1)
        _ = controlWaitSemaphore(endedReachedDeliverySeam, timeout: .now() + 0.2)
        releaseBegan.signal()
        await fulfillment(of: [beganReturned, endedReturned], timeout: 1)

        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if await retirement.hasEntered { return true }
            return false
        }
        let retirementEntered = await retirement.hasEntered
        XCTAssertTrue(retirementEntered,
            "更晚fold的ended不能先进入production relay并使原began被revision游标丢弃")
        await retirement.release()
        await controller.stop()
    }

    func testCurrentRouteCompletionAutomaticallyStartsReplacementSampler() async throws {
        let firstRouteEntered = expectation(description: "首个真实route getter在途")
        let sdk = ControlRouteGetterGateSDK(firstRouteEntered: { firstRouteEntered.fulfill() })
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        let playbackRequest = request()
        let play = Task { await controller.play(playbackRequest) }
        await fulfillment(of: [firstRouteEntered], timeout: 2)
        service.resample(reason: .unknown)
        sdk.releaseFirstRoute()

        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if sdk.routeCallCount >= 2 { return true }
            return false
        }
        XCTAssertEqual(sdk.routeCallCount, 2,
            "旧getter完成后安装的replacement sampler必须由同一receiver自动领取")
        await controller.stop()
        await play.value
    }

    func testPreboundAudioRingKeepsThirtyTwoExactKeysUntilBinding() async throws {
        try await assertPreboundAudioTransport(count: 32, competingWakes: false)
    }

    func testPreboundAudioThirtyThirdKeySynchronouslyRevokesOriginalAuthority() async throws {
        try await assertPreboundAudioTransport(count: 33, competingWakes: false)
    }

    func testPreboundAudioDrainRequestRacingBindingLaunchesExactlyOnce() async throws {
        try await assertPreboundAudioTransport(count: 2, competingWakes: true)
    }

    private func assertPreboundAudioTransport(count: Int, competingWakes: Bool) async throws {
        let category = expectation(description: "原lease真实SDK配置在途")
        let sdk = ControlSDKGate(categoryOrdinal: 1, entered: { category.fulfill() })
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        // 仅用于测试退出调用生产cleanup；资源仍由下方真实acquisition登记。
        let cleanupController = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        let admission = try registry.admitPlaybackRequest(requestID: UUID())
        let acquisition = try XCTUnwrap(registry.beginOutputAcquisition(admission: admission,
            resetRecoveryMandatorySuffix: 3_000_000_000))
        XCTAssertTrue(try owner.startAcquisition(acquisition, receiver: service))
        await fulfillment(of: [category], timeout: 2)
        let registration = try XCTUnwrap(owner.registration(for: acquisition))
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let run = PlaybackRunIdentity(sessionID: original.sessionIdentity.sessionID,
            requestID: original.sessionIdentity.requestID)
        let lease = PlaybackAudioSessionLease(id: registration.identity.leaseID,
            generation: registration.identity.leaseID)
        let group = try registry.createGroup(resource: .monitor(session: original.sessionIdentity,
            lifecycle: registration.identity.monitorLifecycle), parent: original.reservation.ownerGroup)
        let drain = try registry.enqueue(group: group, slot: .systemEventRelay, policy: .safetyBypass)
        let delivered = PlaybackStreamRecorder<PlaybackAudioSessionEventKey>()
        let consumed = PlaybackStreamRecorder<PlaybackAudioSessionEvent>()
        let received = expectation(description: "原owned receiver完整交付且无重放")
        received.expectedFulfillmentCount = count == 33 ? 1 : count
        received.assertForOverFulfill = true
        let receiverExitGate = count == 33 ? ControlOperationGate() : nil
        let relay = PlaybackAudioSessionEventRelay(identity: run, lease: lease) { identity, lease, key, ticket in
            XCTAssertEqual(ticket, drain)
            delivered.append(key)
            if let envelope = registry.consumeAudioSessionEvent(key, run: identity, lease: lease, drain: ticket) {
                consumed.append(envelope.event)
            }
            if count != 33 {
                XCTAssertNil(registry.consumeAudioSessionEvent(key, run: identity, lease: lease, drain: ticket),
                    "系统key必须由原cursor严格一次消费")
            }
            received.fulfill()
            if let receiverExitGate { await receiverExitGate.enter() }
        }
        XCTAssertTrue(registry.prepareAudioEventRelayBinding(relay, to: drain))
        let owned = try eventDrainRunner(registry, ticket: drain)
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        let expected = PlaybackStreamRecorder<PlaybackAudioSessionEventKey>()
        registry.executor.sync {
            for index in 0..<count {
                let event: PlaybackAudioSessionEvent = index % 2 == 0 ? .interruptionBegan :
                    .interruptionEnded(shouldResume: false)
                guard let envelope = monitor.emit(event), let key = PlaybackAudioSessionEventKey(envelope: envelope)
                else { return XCTFail("必须由真实Cell签发原历史key") }
                expected.append(key)
                relay.send(lease: lease, event: envelope)
                if competingWakes { registry.executor.signalOwnedEventDrain(); registry.drainOwnedEventRelays() }
            }
            registry.drainOwnedEventRelays()
            XCTAssertNil(owned.task, "登记owner不能提前分配排空Task；receiver在最终bind前不可运行")
            XCTAssertEqual(registry.phase(of: drain), .queued)
            XCTAssertTrue(delivered.snapshot.isEmpty)
            XCTAssertEqual(PlaybackAudioSessionEventRelay.maximumCapacity, 32)
            if count == 33 {
                let snapshot = registry.outputResourceContextSnapshot()
                XCTAssertEqual(snapshot?.contextNonce, original.contextNonce)
                XCTAssertTrue(snapshot?.poisoned == true, "第33条返回前必须同步撤权原准确Authority")
                XCTAssertEqual(snapshot?.disposition, .releaseAfterTeardown)
                XCTAssertTrue(snapshot?.relayClosing == true)
                XCTAssertTrue(snapshot?.teardownRequested == true)
                XCTAssertNil(registry.registeredOutputDrainProof())
                let output = registry.executor.safetyIngress.snapshot.output
                XCTAssertFalse(output.outputPermitPresent)
                XCTAssertFalse(output.readinessOpen)
            }
            XCTAssertTrue(registry.bindEventRelay(relay, to: drain))
            registry.drainOwnedEventRelays()
            let firstTask = owned.task
            XCTAssertNotNil(firstTask)
            for _ in 0..<3 {
                registry.executor.signalOwnedEventDrain()
                registry.drainOwnedEventRelays()
                XCTAssertEqual(owned.task, firstTask, "bind前后的重复source唤醒不能重复领取原请求")
            }
        }
        await fulfillment(of: [received], timeout: 2)
        if count == 33 {
            XCTAssertEqual(delivered.snapshot.map(\.event), [.recoveryFailed(stage: .eventRelayCapacity)])
        } else {
            XCTAssertEqual(delivered.snapshot, expected.snapshot)
            XCTAssertEqual(consumed.snapshot, expected.snapshot.map(\.event))
        }
        if let receiverExitGate {
            await receiverExitGate.waitUntilEntered()
            // 同步撤权已在bind前验证；receiver进入不代表异步cleanup已经领取join。
            // 保持receiver阻塞，等原cleanup真正请求取消后再验证它不能提前退休。
            _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
                if registry.executor.sync({ owned.joining }) { return true }
                return false
            }
            registry.executor.sync {
                XCTAssertTrue(eventDrainRunnerIsolated(registry, ticket: drain) === owned,
                    "receiver返回前原record必须仍强持同一runner")
                XCTAssertTrue(owned.joining, "原生产cleanup必须开始join仍被阻塞的receiver")
                XCTAssertNotNil(owned.task, "真实receiver返回前不得丢弃原Task")
                XCTAssertEqual(registry.phase(of: drain), .cancelRequested,
                    "终态cleanup可先请求取消，但receiver返回前不得冒充已退休")
                XCTAssertFalse(registry.complete(drain), "通用complete不能冒充真实receiver返回")
            }
            await receiverExitGate.release()
        } else {
            // 非终态路径没有自动cleanup，原Task退出尾仍由同一record强持。
            XCTAssertTrue(try eventDrainRunner(registry, ticket: drain) === owned)
        }
        sdk.gate.signal()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            !registry.debugHasAudioSessionPermitInFlight
        }
        await cleanupController.stop()
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.phase(of: drain), "生产cleanup完成后必须退休原drain record")
    }

    private func eventDrainRunner(_ registry: ControlTaskRegistry, ticket: ControlTaskTicket) throws
        -> OwnedPlaybackEventDrain {
        var result: OwnedPlaybackEventDrain?
        registry.executor.sync { result = eventDrainRunnerIsolated(registry, ticket: ticket) }
        return try XCTUnwrap(result)
    }

    private func eventDrainRunnerIsolated(_ registry: ControlTaskRegistry, ticket: ControlTaskTicket)
        -> OwnedPlaybackEventDrain? {
        precondition(registry.executor.isIsolated)
        guard let record = registry.debugActiveCommandRecords.first(where: { $0.controlTaskTicket == ticket }),
              case .eventDrain(let runner) = record.payload else { return nil }
        return runner
    }

    func testAudioRelayPreservesCellKeysAcrossOwnedBindingWithoutASecondMailbox() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let session = PlaybackSessionIdentity(sessionID: 21, requestID: UUID())
        let run = PlaybackRunIdentity(sessionID: session.sessionID, requestID: session.requestID)
        let lease = PlaybackAudioSessionLease(id: 1, generation: 1)
        let parent = try registry.createGroup(resource: .session(session))
        let group = try registry.createGroup(resource: .monitor(session: session, lifecycle: 1), parent: parent)
        let drain = try registry.enqueue(group: group, slot: .systemEventRelay, policy: .safetyBypass)
        let cleanup = try registry.enqueue(group: parent, slot: .cancel, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(cleanup))
        let delivered = PlaybackStreamRecorder<PlaybackAudioSessionEventKey>()
        let relay = PlaybackAudioSessionEventRelay(identity: run, lease: lease) { _, _, key, _ in delivered.append(key) }
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        let before = try XCTUnwrap(monitor.emit(.interruptionBegan))
        relay.send(lease: lease, event: before)
        XCTAssertTrue(delivered.snapshot.isEmpty, "未绑定前不能启动无主Task")
        XCTAssertTrue(registry.bindEventRelay(relay, to: drain))
        let after = try XCTUnwrap(monitor.emit(.interruptionEnded(shouldResume: false)))
        relay.send(lease: lease, event: after)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if delivered.snapshot.count == 2 { return true }
            return false
        }
        XCTAssertEqual(delivered.snapshot, try [before, after].map { try XCTUnwrap(PlaybackAudioSessionEventKey(envelope: $0)) },
            "Cell原key必须跨过bind保存FIFO；不能因无executor丢掉或用latest替代")
        XCTAssertTrue(registry.seal(group))
        let joined = await registry.joinEventRelay(drain, from: cleanup)
        XCTAssertTrue(joined)
        XCTAssertTrue(registry.retire(drain))
        XCTAssertTrue(registry.complete(cleanup))
        XCTAssertTrue(registry.retire(cleanup))
        XCTAssertTrue(registry.releaseGroup(group))
        XCTAssertTrue(registry.seal(parent))
        XCTAssertTrue(registry.releaseGroup(parent))
    }

    func testPendingAcquisitionAudioKeysKeepAdmissionBoundaryAndHistoricalOrder() async throws {
        let category = expectation(description: "原acquisition真实category在途")
        let sdk = ControlSDKGate(categoryOrdinal: 1, entered: { category.fulfill() })
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try ControlBeforeBindingOwner(registry: registry, sdk: sdk, monitor: nil)
        _ = owner.monitor.emit(.interruptionEnded(shouldResume: true))
        let observed = PlaybackStreamRecorder<PlaybackAudioSessionEvent>()
        owner.monitor.setEventHandler { observed.append($0.event) }
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        let request = request()
        let play = Task { await controller.play(request) }
        await fulfillment(of: [category], timeout: 2)
        _ = await controller.audioSessionInterruptedForTesting
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(context.phase, .pendingLeaseAcquisition)
        let drain = try actualAudioDrain(registry)
        _ = owner.monitor.emit(.interruptionBegan)
        _ = owner.monitor.emit(.interruptionEnded(shouldResume: false))
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if observed.snapshot.count == 3, registry.phase(of: drain.ticket) == .running { return true }
            return false
        }
        XCTAssertEqual(observed.snapshot, [
            .interruptionEnded(shouldResume: true), .interruptionBegan,
            .interruptionEnded(shouldResume: false)
        ], "observer只观察生产事件，不能替代relay transport或再次消费原key")
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 0)
        XCTAssertTrue(factory.backends.isEmpty)
        let beforeStop = controlCleanupBoundaryDiagnostic(registry)
        let stop = Task {
            await controller.stop()
            return controlCleanupBoundaryDiagnostic(registry)
        }
        sdk.gate.signal()
        await play.value
        let afterStopReturn = await stop.value
        let afterBothCallers = controlCleanupBoundaryDiagnostic(registry)
        let calls = sdk.base.lock.withLock {
            "category=\(sdk.base.categoryCallCount),activate=\(sdk.base.activateCallCount),deactivate=\(sdk.base.deactivateCallCount)"
        }
        XCTAssertNil(registry.cleanupReservationSnapshot(),
            "Original session=\(context.sessionIdentity.sessionID),reservation=\(context.reservation.nonce); " +
            "beforeStop={\(beforeStop)}; stopReturned={\(afterStopReturn)}; " +
            "bothCallersReturned={\(afterBothCallers)}; SDK={\(calls)}")
    }

    func testStopSuspendedAtWatchdogStillJoinsSameSessionTerminalCleanup() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let deactivationEntered = expectation(description: "Same-session terminal cleanup reached the SDK")
        let deactivationGate = DispatchSemaphore(value: 0)
        defer { deactivationGate.signal() }
        sdk.lock.withLock {
            sdk.onDeactivate = { deactivationEntered.fulfill(); deactivationGate.wait() }
        }
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        let requested = request()
        await controller.play(requested)
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let stopGate = ControlOperationGate()
        addTeardownBlock { await stopGate.release() }
        await controller.setRequestScopedControlCheckpointForTesting { checkpoint in
            if checkpoint == .stopAfterWatchdog { await stopGate.enter() }
        }
        let stopReturned = ControlCompletionObservation()
        let stop = Task {
            await controller.stop(requestID: requested.id)
            stopReturned.complete()
        }
        await stopGate.waitUntilEntered()
        owner.monitor.emit(.recoveryFailed(stage: .eventRelayCapacity))
        await fulfillment(of: [deactivationEntered], timeout: 2)
        XCTAssertNil(registry.playbackRequestAdmissionSnapshot())
        XCTAssertEqual(registry.cleanupReservationSnapshot()?.ticket, original.reservation)
        XCTAssertNotNil(registry.ownedResourceSnapshot())
        let cleanupRecord = try XCTUnwrap(controlOwnedRecords(registry).first {
            if case .controllerCleanup = $0.payload { return true }
            return false
        })
        guard case .controllerCleanup(let runner) = cleanupRecord.payload else {
            return XCTFail("The same session must retain its original physical cleanup task")
        }
        let originalCleanup = try XCTUnwrap(registry.executor.sync { runner.task })
        XCTAssertFalse(registry.executor.sync { runner.joinRequested },
            "The completed play caller cannot supply Stop's required join")
        let decision = expectation(description: "Stop either joins its original cleanup or returns")
        let observer = Task {
            while !Task.isCancelled {
                if stopReturned.value || registry.executor.sync({ runner.joinRequested }) {
                    decision.fulfill()
                    return
                }
                await Task.yield()
            }
        }
        await stopGate.release()
        await fulfillment(of: [decision], timeout: 2)
        observer.cancel()
        await observer.value
        XCTAssertFalse(stopReturned.value,
            "Same-session invalidation during watchdog disarm cannot let Stop return before physical cleanup")
        XCTAssertTrue(registry.executor.sync { runner.joinRequested },
            "Stop must join the exact original session task without adopting a replacement")
        XCTAssertEqual(registry.cleanupReservationSnapshot()?.ticket, original.reservation)
        deactivationGate.signal()
        await stop.value
        await originalCleanup.value
        await registry.joinOwnedTerminalCleanup(session: original.sessionIdentity)
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(sdk.lock.withLock { sdk.deactivateCallCount }, 1)
    }

    func testObsoleteStopCannotJoinReplacementSessionTerminalCleanup() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        let first = request()
        await controller.play(first)
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let stopGate = ControlOperationGate()
        addTeardownBlock { await stopGate.release() }
        await controller.setRequestScopedControlCheckpointForTesting { checkpoint in
            if checkpoint == .stopAfterWatchdog { await stopGate.enter() }
        }
        let stopReturned = expectation(description: "Old Stop returns without joining replacement cleanup")
        let obsoleteStop = Task {
            await controller.stop(requestID: first.id)
            stopReturned.fulfill()
        }
        await stopGate.waitUntilEntered()
        await controller.play(request())
        let replacement = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertNotEqual(replacement.sessionIdentity, original.sessionIdentity)
        XCTAssertNotEqual(replacement.reservation, original.reservation)
        let deactivationEntered = expectation(description: "Replacement cleanup reached its own SDK call")
        let deactivationGate = DispatchSemaphore(value: 0)
        defer { deactivationGate.signal() }
        sdk.lock.withLock {
            sdk.onDeactivate = { deactivationEntered.fulfill(); deactivationGate.wait() }
        }
        owner.monitor.emit(.recoveryFailed(stage: .eventRelayCapacity))
        await fulfillment(of: [deactivationEntered], timeout: 2)
        let cleanupRecord = try XCTUnwrap(controlOwnedRecords(registry).first {
            if case .controllerCleanup = $0.payload { return true }
            return false
        })
        guard case .controllerCleanup(let runner) = cleanupRecord.payload else {
            return XCTFail("Replacement must retain its own physical cleanup task")
        }
        let replacementCleanup = try XCTUnwrap(registry.executor.sync { runner.task })
        let replacementOwner = registry.outputResourceContextSnapshot()?.owner
        let replacementFailure = registry.playbackStateSnapshot()
        await stopGate.release()
        await fulfillment(of: [stopReturned], timeout: 2)
        XCTAssertFalse(registry.executor.sync { runner.joinRequested },
            "An obsolete Stop cannot wait on a newer session's cleanup task")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionIdentity, replacement.sessionIdentity)
        XCTAssertEqual(registry.cleanupReservationSnapshot()?.ticket, replacement.reservation)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner, replacementOwner)
        XCTAssertEqual(registry.playbackStateSnapshot(), replacementFailure)
        deactivationGate.signal()
        await replacementCleanup.value
        await obsoleteStop.value
        await registry.joinOwnedTerminalCleanup(session: replacement.sessionIdentity)
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(sdk.lock.withLock { sdk.deactivateCallCount }, 2)
    }

    func testPlayDuringResetConfigurationIsRetainedUntilExactlyThatConfigurationCompletes() async throws {
        try await assertPlayDuringResetConfiguration(invalidation: nil)
    }

    func testSecondResetInvalidatesPlayWaitingForResetConfiguration() async throws {
        try await assertPlayDuringResetConfiguration(invalidation: .mediaServicesWereReset)
    }

    func testNewInterruptionInvalidatesPlayWaitingForResetConfiguration() async throws {
        try await assertPlayDuringResetConfiguration(invalidation: .interruptionBegan)
    }

    func testUserPauseInvalidatesPlayWaitingForResetConfiguration() async throws {
        try await assertPlayDuringResetConfiguration(invalidation: nil, userPauses: true)
    }

    private func assertPlayDuringResetConfiguration(invalidation: PlaybackAudioSessionEvent?,
        userPauses: Bool = false) async throws {
        let entered = expectation(description: "Reset category call is physically in flight")
        let sdk = ControlSDKGate(categoryOrdinal: 2, entered: { entered.fulfill() })
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        owner.monitor.emit(.mediaServicesWereReset)
        await fulfillment(of: [entered], timeout: 2)
        defer { sdk.gate.signal() }
        XCTAssertNil(registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt)
        await controller.setPaused(false) // Deliberately before inactive configuration is ready.
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 1)
        if userPauses { await controller.setPaused(true) }
        if let invalidation {
            owner.monitor.emit(invalidation)
            if invalidation == .interruptionBegan { owner.monitor.emit(.interruptionEnded(shouldResume: true)) }
        }
        sdk.gate.signal()
        let canceled = userPauses || invalidation != nil
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if canceled {
                if registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt != nil { return true }
            } else if factory.backends.count == 2, factory.backends.last?.activationCount == 1 { return true }
            return false
        }
        if canceled {
            XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
            XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 1)
            XCTAssertEqual(factory.backends.count, 1)
            await controller.setPaused(false)
            _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
                if factory.backends.count == 2, factory.backends.last?.activationCount == 1 { return true }
                return false
            }
        }
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, 2)
        XCTAssertEqual(factory.backends.count, 2)
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        await controller.stop()
    }

    func testResumeSuspendedAcrossCleanupCannotAdoptANewerResetEpoch() async throws {
        let retirement = ControlOperationGate()
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory(retirementGate: retirement)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        let currentRequest = request()
        await controller.play(currentRequest)
        owner.monitor.emit(.interruptionBegan)
        owner.monitor.emit(.interruptionEnded(shouldResume: false))
        await retirement.waitUntilEntered()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            let state = await controller.currentStateForTesting
            let interrupted = await controller.audioSessionInterruptedForTesting
            return state == .paused(currentRequest) && !interrupted
        }
        let oldResumeEntered = expectation(description: "Old resume entered controller actor before reset")
        await controller.setRequestScopedControlCheckpointForTesting { checkpoint in
            if checkpoint == .pauseIngress { oldResumeEntered.fulfill() }
        }
        let oldResume = Task { await controller.setPausedAcknowledged(false, requestID: currentRequest.id) }
        await fulfillment(of: [oldResumeEntered], timeout: 2)
        await controller.setRequestScopedControlCheckpointForTesting(nil)
        _ = await controller.currentStateForTesting
        owner.monitor.emit(.mediaServicesWereReset)
        let resetEpoch = registry.executor.safetyIngress.snapshot.mediaServicesEpoch
        await retirement.release()
        let oldResult = await oldResume.value
        XCTAssertEqual(oldResult, .superseded, "reset 发生后挂起中的旧 resume 不得采纳新 reset epoch")
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt != nil
        }
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.mediaServicesEpoch, resetEpoch)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1)
        XCTAssertEqual(factory.backends.count, 1)
        await controller.setPaused(false)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            factory.backends.count == 2 && factory.backends.last?.activationCount == 1
        }
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 2)
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        await controller.stop()
    }

    func testNewResetScopeReplacesOldResumeWaiterBeforeResetActorDelivery() async throws {
        let retirement = ControlOperationGate()
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory(retirementGate: retirement)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        let current = request()
        await controller.play(current)
        owner.monitor.emit(.interruptionBegan)
        owner.monitor.emit(.interruptionEnded(shouldResume: false))
        await retirement.waitUntilEntered()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            let state = await controller.currentStateForTesting
            let interrupted = await controller.audioSessionInterruptedForTesting
            return state == .paused(current) && !interrupted
        }
        let oldResumeEntered = expectation(description: "Old resume entered controller actor before reset")
        await controller.setRequestScopedControlCheckpointForTesting { checkpoint in
            if checkpoint == .pauseIngress { oldResumeEntered.fulfill() }
        }
        let oldResume = Task { await controller.setPausedAcknowledged(false, requestID: current.id) }
        await fulfillment(of: [oldResumeEntered], timeout: 2)
        await controller.setRequestScopedControlCheckpointForTesting(nil)
        _ = await controller.currentStateForTesting
        let folded = expectation(description: "New reset folded while old resume joins retirement")
        let delivered = expectation(description: "Delayed reset delivered")
        let activated = expectation(description: "Only the new user action reaches activation")
        let deliveryGate = DispatchSemaphore(value: 0)
        let activationGate = DispatchSemaphore(value: 0)
        defer { deliveryGate.signal(); activationGate.signal() }
        sdk.lock.withLock { sdk.onActivate = { activated.fulfill(); activationGate.wait() } }
        DispatchQueue.global().async {
            owner.monitor.emit(.mediaServicesWereReset,
                beforeProductionDelivery: { folded.fulfill(); deliveryGate.wait() })
            delivered.fulfill()
        }
        await fulfillment(of: [folded], timeout: 2)
        let newEpoch = AudioSessionLifecycleEpoch(registry.executor.safetyIngress.snapshot)
        let newResumeEntered = expectation(description: "New post-reset resume entered controller actor")
        await controller.setRequestScopedControlCheckpointForTesting { checkpoint in
            if checkpoint == .pauseIngress { newResumeEntered.fulfill() }
        }
        let newResume = Task { await controller.setPausedAcknowledged(false, requestID: current.id) }
        await fulfillment(of: [newResumeEntered], timeout: 2)
        await controller.setRequestScopedControlCheckpointForTesting(nil)
        _ = await controller.currentStateForTesting
        await retirement.release()
        let oldOutcome = await oldResume.value
        let newOutcome = await newResume.value
        XCTAssertEqual(oldOutcome, .superseded, "旧 waiter 不得取代 post-reset 新用户动作")
        XCTAssertEqual(newOutcome, .accepted, "post-reset 新用户动作必须被接纳并保留其 epoch")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.pendingResetResumeIntent?.epoch, newEpoch)
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1)
        deliveryGate.signal()
        await fulfillment(of: [delivered, activated], timeout: 2)
        sdk.lock.withLock { sdk.onActivate = nil }
        activationGate.signal()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            factory.backends.count == 2 && factory.backends.last?.activationCount == 1
        }
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 2)
        XCTAssertEqual(factory.backends.count, 2)
        await controller.stop()
    }

    func testBeganDuringResetConfigurationKeepsSafeConfigurationAndResumesOnce() async throws {
        try await assertBeganDuringResetSDK(activationInFlight: false)
    }

    func testBeganDuringResetActivationRejectsOldCompletionAndResumesOnce() async throws {
        try await assertBeganDuringResetSDK(activationInFlight: true)
    }

    private func assertBeganDuringResetSDK(activationInFlight: Bool) async throws {
        let entered = expectation(description: "真实reset SDK步骤在途")
        let sdk = ControlSDKGate(categoryOrdinal: activationInFlight ? -1 : 2, entered: { entered.fulfill() })
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        let original = try XCTUnwrap(factory.backends.first)
        let successes = PlaybackStreamRecorder<PlaybackAudioSessionEventEnvelope>()
        owner.monitor.setEventHandler { envelope in
            if envelope.event == .resetConfigurationSucceeded { successes.append(envelope) }
        }
        if activationInFlight {
            sdk.base.lock.withLock {
                sdk.base.onActivate = {
                    if sdk.base.lock.withLock({ sdk.base.activateCallCount == 2 }) { entered.fulfill(); sdk.gate.wait() }
                }
            }
        }
        owner.monitor.emit(.mediaServicesWereReset)
        if activationInFlight { try await resumeResetAfterReconfiguration(controller, registry: registry) }
        await fulfillment(of: [entered], timeout: 2)
        let originalPhase = try XCTUnwrap(registry.registeredAudioSessionPhase())
        let originalEpoch = registry.executor.safetyIngress.snapshot.interruptionEpoch
        let proof = try XCTUnwrap(registry.registeredOutputDrainProof())
        owner.monitor.emit(.interruptionBegan)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if await controller.audioSessionInterruptedForTesting { return true }
            return false
        }
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        XCTAssertEqual(factory.backends.count, 1)
        sdk.gate.signal()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt != nil,
               registry.outputResourceContextSnapshot()?.pendingActivationCall == nil { return true }
            return false
        }
        XCTAssertNotNil(registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt,
            "began不能误封口安全配置而遗失原reset后继责任")
        XCTAssertTrue(successes.snapshot.isEmpty, "旧SDK返回不能越过新began发布reset success")
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        XCTAssertEqual(registry.registeredOutputDrainProof(), proof)
        owner.monitor.emit(.interruptionEnded(shouldResume: true))
        if !activationInFlight { try await resumeResetAfterReconfiguration(controller, registry: registry) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if factory.backends.count == 2, factory.backends.last?.activationCount == 1 { return true }
            return false
        }
        XCTAssertEqual(factory.backends.count, 2, "准确新epoch必须继续同reset root，且后继唯一")
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        XCTAssertEqual(original.retirementEpochs.count, 1)
        XCTAssertEqual(factory.outputConcurrency.maximum, 1)
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.categoryCallCount }, 2)
        XCTAssertEqual(sdk.base.lock.withLock { sdk.base.activateCallCount }, activationInFlight ? 3 : 2)
        XCTAssertEqual(successes.snapshot.count, 1)
        if let receipt = successes.snapshot.first?.reactivationReceipt {
            XCTAssertGreaterThan(receipt.interruptionEpoch, originalEpoch)
            XCTAssertNotEqual(registry.registeredAudioSessionPhase()?.policy, originalPhase.policy)
        }
        sdk.base.lock.withLock { sdk.base.onActivate = nil }
        await controller.stop()
        XCTAssertNil(registry.cleanupReservationSnapshot())
    }
    func testStoppedAudioRelayTailCannotPoisonNewPlayAndIsReleasedAfterJoin() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        weak var oldRelay: PlaybackAudioSessionEventRelay?
        do {
            await controller.play(request())
            let oldDrain = try actualAudioDrain(registry)
            oldRelay = oldDrain.relay
            await controller.stop()
            XCTAssertNil(registry.phase(of: oldDrain.ticket))
            await controller.play(request())
            let next = try XCTUnwrap(registry.outputResourceContextSnapshot())
            for _ in 0..<33 {
                oldDrain.relay.send(lease: oldDrain.relay.lease,
                    event: .init(event: .recoveryFailed(stage: .eventRelayCapacity), systemReceipt: nil))
            }
            registry.executor.safetyIngress.receiveAudioRelayOverflow(recordNonce: oldDrain.ticket.nonce)
            let afterTail = try XCTUnwrap(registry.outputResourceContextSnapshot())
            XCTAssertEqual(afterTail.contextNonce, next.contextNonce)
            XCTAssertEqual(afterTail.sessionIdentity, next.sessionIdentity)
            XCTAssertFalse(afterTail.poisoned)
            XCTAssertEqual(factory.backends.count, 2)
            XCTAssertEqual(factory.outputConcurrency.maximum, 1)
        }
        XCTAssertNil(oldRelay, "原record join后不得被新session或最后Task尾部继续强持有")
        await controller.stop()
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testAudioSystemKeyRejectsZeroAndFutureEpochWithoutConsumingOriginalCursor() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        await controller.play(request())
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let run = PlaybackRunIdentity(sessionID: context.sessionIdentity.sessionID, requestID: context.sessionIdentity.requestID)
        let drain = try actualAudioDrain(registry)
        // 精确key测试使用未绑定monitor；production monitor不被替换为测试transport。
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        let envelope = try XCTUnwrap(monitor.emit(.interruptionBegan))
        let receipt = try XCTUnwrap(envelope.systemReceipt)
        drain.relay.send(lease: drain.relay.lease, event: .init(event: .explicitResumeSucceeded, systemReceipt: nil))
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.phase(of: drain.ticket) == .running { return true }
            return false
        }
        XCTAssertEqual(registry.phase(of: drain.ticket), .running)
        for epoch in [UInt64(0), UInt64.max] {
            let invalid = PlaybackSystemSafetyReceipt(event: receipt.event, revision: receipt.revision,
                mediaServicesEpoch: receipt.mediaServicesEpoch, interruptionEpoch: epoch,
                audioAdmissionFenceRevision: receipt.audioAdmissionFenceRevision)
            let key = try XCTUnwrap(PlaybackAudioSessionEventKey(envelope: .init(
                event: .interruptionBegan, systemReceipt: invalid)))
            XCTAssertNil(registry.consumeAudioSessionEvent(key, run: run, lease: drain.relay.lease, drain: drain.ticket))
        }
        let original = try XCTUnwrap(PlaybackAudioSessionEventKey(envelope: envelope))
        XCTAssertEqual(registry.consumeAudioSessionEvent(original, run: run, lease: drain.relay.lease,
            drain: drain.ticket)?.event, .interruptionBegan)
        XCTAssertNil(registry.consumeAudioSessionEvent(original, run: run, lease: drain.relay.lease, drain: drain.ticket))
        await controller.stop()
        XCTAssertNil(registry.cleanupReservationSnapshot())
    }

    func testSystemIdentityExhaustionRetainsOriginalCleanupAndRejectsRecovery() async throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max, initialNamespace: .systemEvent)
        let registry = ControlTaskRegistry(allocator: allocator)
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        await controller.play(request())
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertNil(owner.monitor.emit(.interruptionBegan))
        let failed = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(allocator.isExhausted)
        XCTAssertTrue(failed.poisoned)
        XCTAssertEqual(failed.disposition, .releaseAfterTeardown)
        XCTAssertEqual(failed.reservation, original.reservation)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .identitySpaceExhausted)
        XCTAssertNil(registry.registeredOutputDrainProof())
        XCTAssertNil(owner.monitor.emit(.interruptionEnded(shouldResume: true)))
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1)
        await controller.stop()
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testProductionResetCompletionKeyConsumesOriginalProofOnce() async throws {
        try await assertProductionResetCompletionConsumption(newBeganWins: false)
    }

    func testNewBeganRejectsOriginalProductionResetCompletionKey() async throws {
        try await assertProductionResetCompletionConsumption(newBeganWins: true)
    }

    private func assertProductionResetCompletionConsumption(newBeganWins: Bool) async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        let activationCountBeforeReset = sdk.lock.withLock { sdk.activateCallCount }
        let completed = expectation(description: "原reset SDK completion携原proof到达")
        completed.assertForOverFulfill = true
        let receiptLock = NSLock()
        nonisolated(unsafe) var returned: PlaybackAudioSessionEventEnvelope?
        nonisolated(unsafe) var completionCount = 0
        owner.monitor.setEventHandler { envelope in
            if envelope.event == .resetConfigurationSucceeded {
                receiptLock.withLock {
                    returned = envelope
                    completionCount += 1
                }
                if newBeganWins { owner.monitor.emit(.interruptionBegan) }
                completed.fulfill()
            }
        }
        owner.monitor.emit(.mediaServicesWereReset)
        try await resumeResetAfterReconfiguration(controller, registry: registry)
        await fulfillment(of: [completed], timeout: 2)
        let envelope = try XCTUnwrap(receiptLock.withLock { returned })
        let receipt = try XCTUnwrap(envelope.reactivationReceipt)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            let proofConsumed = !registry.acceptsReactivationCompletion(receipt)
            let resetSettled = newBeganWins || registry.outputResourceContextSnapshot()?.pendingReset == nil
            let backendGenerationSettled = factory.backends.count == (newBeganWins ? 1 : 2)
            let activatedOnce = sdk.lock.withLock { sdk.activateCallCount } == activationCountBeforeReset + 1
            if proofConsumed, resetSettled, backendGenerationSettled, activatedOnce { return true }
            return false
        }
        XCTAssertFalse(registry.acceptsReactivationCompletion(receipt),
            "production owned drain必须消费或由更新物理epoch撤销原reset proof")
        XCTAssertEqual(receiptLock.withLock { completionCount }, 1,
            "production direct transport必须只交付一次reset completion")
        if newBeganWins {
            XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active,
                "observer中先折叠的新began必须胜过已排队的旧activation completion")
            XCTAssertEqual(factory.backends.count, 1)
        } else {
            XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, activationCountBeforeReset + 1,
                "reset recovery必须只追加一次SDK activation")
            XCTAssertNil(registry.outputResourceContextSnapshot()?.pendingReset)
            XCTAssertEqual(factory.backends.count, 2)
        }
        await controller.stop()
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
    }

    private func resumeResetAfterReconfiguration(_ controller: PlaybackController,
        registry: ControlTaskRegistry) async throws {
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt != nil { return true }
            return false
        }
        _ = try XCTUnwrap(registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        await controller.setPaused(false)
    }

    func testPlayAfterResetFoldIsRetainedBeforeControllerReceivesReset() async throws {
        try await assertPlayAfterSafetyFoldBeforeControllerDelivery(resetDelivery: true)
    }

    func testPlayAfterEndedFoldUsesCurrentPhysicalStateBeforeControllerDelivery() async throws {
        try await assertPlayAfterSafetyFoldBeforeControllerDelivery(resetDelivery: false)
    }

    private func assertPlayAfterSafetyFoldBeforeControllerDelivery(resetDelivery: Bool) async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        if !resetDelivery {
            owner.monitor.emit(.mediaServicesWereReset)
            owner.monitor.emit(.interruptionBegan)
            _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
                if registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt != nil,
                   await controller.audioSessionInterruptedForTesting { return true }
                return false
            }
            _ = try XCTUnwrap(registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt)
            let interrupted = await controller.audioSessionInterruptedForTesting
            XCTAssertTrue(interrupted)
        }
        let folded = expectation(description: "Safety state folded before actor delivery")
        let delivered = expectation(description: "Held system event delivered")
        let activated = expectation(description: "Current user action reaches physical activation")
        let deliveryGate = DispatchSemaphore(value: 0)
        let activationGate = DispatchSemaphore(value: 0)
        defer { deliveryGate.signal(); activationGate.signal() }
        sdk.lock.withLock { sdk.onActivate = { activated.fulfill(); activationGate.wait() } }
        DispatchQueue.global().async {
            owner.monitor.emit(resetDelivery ? .mediaServicesWereReset : .interruptionEnded(shouldResume: true),
                beforeProductionDelivery: { folded.fulfill(); deliveryGate.wait() })
            delivered.fulfill()
        }
        await fulfillment(of: [folded], timeout: 2)
        let userEpoch = AudioSessionLifecycleEpoch(registry.executor.safetyIngress.snapshot)
        XCTAssertNotEqual(registry.executor.safetyIngress.snapshot.interruptionState, .began)
        await controller.setPaused(false)
        if resetDelivery {
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.pendingResetResumeIntent?.epoch, userEpoch)
            XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired,
                "Early user intent must wait for real reset configuration instead of clearing its gate")
            XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1)
        }
        deliveryGate.signal()
        await fulfillment(of: [delivered, activated], timeout: 2)
        sdk.lock.withLock { sdk.onActivate = nil }
        activationGate.signal()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if factory.backends.count == 2, factory.backends.last?.activationCount == 1 { return true }
            return false
        }
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 2)
        XCTAssertEqual(factory.backends.count, 2)
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.pendingReset)
        await controller.stop()
    }

    func testProductionBeganEndedResetDrainsOnceAndCreatesOneResetSuccessor() async throws {
        try await assertProductionMixedResetRecovery(resetBeforeBegan: false)
    }

    func testProductionResetBeganDefersActivationUntilEndedAndCreatesOneSuccessor() async throws {
        try await assertProductionMixedResetRecovery(resetBeforeBegan: true)
    }

    private func assertProductionMixedResetRecovery(resetBeforeBegan: Bool) async throws {
        let retirement = ControlOperationGate()
        let factory = ControlPreparedFactory(retirementGate: retirement)
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        let original = try XCTUnwrap(factory.backends.first)
        let activationGate = DispatchSemaphore(value: 0)
        sdk.lock.withLock { sdk.onActivate = { activationGate.wait() } }
        registry.executor.sync {
            if resetBeforeBegan {
                owner.monitor.emit(.mediaServicesWereReset)
                owner.monitor.emit(.interruptionBegan)
            } else {
                owner.monitor.emit(.interruptionBegan)
                owner.monitor.emit(.interruptionEnded(shouldResume: true))
                owner.monitor.emit(.mediaServicesWereReset)
            }
        }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if await retirement.hasEntered { return true }
            return false
        }
        let entered = await retirement.hasEntered
        XCTAssertTrue(entered, "真实历史事件必须使原backend进入owned retirement")
        XCTAssertNil(registry.registeredOutputDrainProof())
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1,
            "原backend尚未退休时不能配置后恢复激活")
        await retirement.release()
        if resetBeforeBegan {
            _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
                if case .reset = registry.registeredOutputDrainProof() { return true }
                return false
            }
            guard case .reset = registry.registeredOutputDrainProof() else {
                activationGate.signal()
                await controller.stop()
                return XCTFail("reset→began必须先建立原reset drain proof，不能退回interruption proof")
            }
            XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1)
            XCTAssertEqual(factory.backends.count, 1)
            owner.monitor.emit(.interruptionEnded(shouldResume: true))
        }
        try await resumeResetAfterReconfiguration(controller, registry: registry)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if sdk.lock.withLock({ sdk.activateCallCount == 2 }) { return true }
            return false
        }
        XCTAssertEqual(sdk.lock.withLock { sdk.categoryCallCount }, 2,
            "reset必须沿原SDK lane重新配置，不能把旧configured generation当作新证明")
        XCTAssertEqual(factory.backends.count, 1, "真实SDK activation仍被阻塞，不得发布成功或创建后继")
        XCTAssertEqual(factory.outputConcurrency.maximum, 1)
        activationGate.signal()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if factory.backends.count == 2 && factory.backends.last?.activationCount == 1 { return true }
            return false
        }
        XCTAssertEqual(original.retirementEpochs.count, 1)
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 2,
            "必须消费真实reset activation completion，而非仅调用pipeline恢复")
        XCTAssertEqual(factory.backends.count, 2, "同一reset root只允许一个后继")
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        XCTAssertEqual(factory.outputConcurrency.maximum, 1)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.pendingReset)
        await controller.stop()
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
    }

    func testAudioOverflowRevokesAuthorityBeforeBlockedReceiverReturns() async throws {
        let retirement = ControlOperationGate()
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory(retirementGate: retirement))
        await controller.play(request())
        owner.monitor.emit(.interruptionBegan)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if await retirement.hasEntered { return true }
            return false
        }
        let retirementEntered = await retirement.hasEntered
        XCTAssertTrue(retirementEntered)
        owner.monitor.emit(.interruptionEnded(shouldResume: false))
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if case .paused = await controller.currentStateForTesting { return true }
            return false
        }
        let drain = try actualAudioDrain(registry)
        let originalOwner = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
        // ended receiver正在join原retirement；31 pending加1 in-flight后下一条溢出。
        for _ in 0..<32 {
            drain.relay.send(lease: drain.relay.lease,
                event: .init(event: .explicitResumeSucceeded, systemReceipt: nil))
        }
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.poisoned, "send返回前必须同锁撤销原Authority，不能等被阻塞receiver取到failure")
        XCTAssertEqual(context.disposition, .releaseAfterTeardown)
        XCTAssertEqual(context.owner, originalOwner, "溢出撤权不能夺走仍在retirement内的原owner")
        XCTAssertNil(registry.registeredOutputDrainProof())
        await retirement.release()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if case .failed = await controller.currentStateForTesting { return true }
            return false
        }
        guard case .failed = await controller.currentStateForTesting else {
            return XCTFail("原retirement尾部之后，唯一overflow终态必须完成owned cleanup")
        }
        // failed只证明软件撤权；不再输入stop，等待原owner自行完成真实lease清理。
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.ownedResourceSnapshot() == nil { return true }
            return false
        }
        XCTAssertNil(registry.ownedResourceSnapshot())
        await controller.stop()
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testAudioFailureReceiverUsesOwnedTerminalCleanupWithoutJoiningItself() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let deactivationEntered = expectation(description: "Original cleanup reached physical deactivation")
        let entered = ControlCompletionObservation()
        let deactivationGate = DispatchSemaphore(value: 0)
        defer { deactivationGate.signal() }
        sdk.lock.withLock {
            sdk.onDeactivate = {
                entered.complete()
                deactivationEntered.fulfill()
                deactivationGate.wait()
            }
        }
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        await controller.play(request())
        let session = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sessionIdentity)
        let audioDrain = try actualAudioDrain(registry)
        owner.monitor.emit(.recoveryFailed(stage: .eventRelayCapacity))
        await fulfillment(of: [deactivationEntered], timeout: 2)
        guard entered.value else {
            // A receiver that joins itself never reaches deactivation. Do not
            // follow a failed entry barrier by joining that same deadlocked tail.
            return XCTFail("Audio failure must return from its receiver so owned cleanup can join it")
        }
        guard case .failed = registry.playbackStateSnapshot() else {
            return XCTFail("The first failure must be visible before physical cleanup finishes")
        }
        XCTAssertNotNil(registry.ownedResourceSnapshot(), "Early failure publication is not physical lease release")
        XCTAssertEqual(registry.phase(of: audioDrain.ticket), .terminal(.canceled),
            "Deactivation follows the original audio receiver's actual return and join")
        let cleanupRecord = try XCTUnwrap(controlOwnedRecords(registry).first {
            if case .controllerCleanup = $0.payload { return true }
            return false
        })
        guard case .controllerCleanup(let cleanupRunner) = cleanupRecord.payload else {
            return XCTFail("The original cleanup record must retain its running task")
        }
        let cleanupTask = try XCTUnwrap(registry.executor.sync { cleanupRunner.task })
        deactivationGate.signal()
        await cleanupTask.value
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertEqual(sdk.lock.withLock { sdk.deactivateCallCount }, 1)
        await registry.joinOwnedTerminalCleanup(session: session)
        XCTAssertNil(registry.phase(of: cleanupRecord.controlTaskTicket))
        await controller.stop()
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testProductionOwnedDrainConsumesReactivationKeyExactlyOnce() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        await controller.play(request())
        owner.monitor.emit(.interruptionBegan)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.registeredOutputDrainProof() != nil { return true }
            return false
        }
        XCTAssertNotNil(registry.registeredOutputDrainProof())
        owner.monitor.emit(.interruptionEnded(shouldResume: false))
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if case .paused = await controller.currentStateForTesting { return true }
            return false
        }
        let completed = expectation(description: "真实SDK回执到达原monitor")
        let receiptLock = NSLock()
        nonisolated(unsafe) var completedEnvelope: PlaybackAudioSessionEventEnvelope?
        owner.monitor.setEventHandler { envelope in
            guard envelope.reactivationReceipt != nil else { return }
            receiptLock.withLock { completedEnvelope = envelope }
            completed.fulfill()
        }
        await controller.setPaused(false)
        await fulfillment(of: [completed], timeout: 1)
        let envelope = try XCTUnwrap(receiptLock.withLock { completedEnvelope })
        let receipt = try XCTUnwrap(envelope.reactivationReceipt)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if !registry.acceptsReactivationCompletion(receipt) { return true }
            return false
        }
        XCTAssertFalse(registry.acceptsReactivationCompletion(receipt),
            "准确completion只能由生产owned drain消费一次，observer不能成为第二transport")
        await controller.stop()
    }

    private func actualAudioDrain(_ registry: ControlTaskRegistry) throws
        -> (ticket: ControlTaskTicket, relay: PlaybackAudioSessionEventRelay) {
        var result: (ControlTaskTicket, PlaybackAudioSessionEventRelay)?
        for record in registry.debugActiveCommandRecords {
            guard record.slot == .systemEventRelay, case .eventDrain(let runner) = record.payload,
                  case .audio(let relay) = runner.relay else { continue }
            result = (record.controlTaskTicket, relay)
        }
        return try XCTUnwrap(result)
    }

    func testAudioKeyObservedBeforeAdmissionCannotBeReboundToTheNewSession() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        let oldEvent = try XCTUnwrap(monitor.emit(.interruptionBegan))
        monitor.emit(.interruptionEnded(shouldResume: true))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        await controller.play(request())
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let drain = try actualAudioDrain(registry)
        drain.relay.send(lease: drain.relay.lease, event: .init(event: .explicitResumeSucceeded, systemReceipt: nil))
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.phase(of: drain.ticket) == .running { return true }
            return false
        }
        XCTAssertEqual(registry.phase(of: drain.ticket), .running)
        let run = PlaybackRunIdentity(sessionID: context.sessionIdentity.sessionID,
            requestID: context.sessionIdentity.requestID)
        let key = try XCTUnwrap(PlaybackAudioSessionEventKey(envelope: oldEvent))
        XCTAssertNil(registry.consumeAudioSessionEvent(key, run: run, lease: drain.relay.lease, drain: drain.ticket),
            "即使误投到新relay，admission已吸收的旧物理key也不能获得新session动作权")
        await controller.stop()
    }

    func testOwnedAudioDrainAcceptsThirtyTwoSystemKeysBeforeReceiverStarts() async throws {
        try await assertOwnedAudioBurst(count: 32)
    }

    func testOwnedAudioDrainThirtyThirdKeyProducesExactlyOneTerminal() async throws {
        try await assertOwnedAudioBurst(count: 33)
    }

    private func assertOwnedAudioBurst(count: Int) async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let identity = PlaybackRunIdentity(sessionID: 41, requestID: UUID())
        let session = PlaybackSessionIdentity(sessionID: identity.sessionID, requestID: identity.requestID)
        let parent = try registry.createGroup(resource: .context(session: session, nonce: 1))
        let group = try registry.createGroup(resource: .session(session), parent: parent)
        let drain = try registry.enqueue(group: group, slot: .systemEventRelay, policy: .safetyBypass)
        let cleanup = try registry.enqueue(group: parent, slot: .cancel, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(cleanup))
        let received = expectation(description: "原owned receiver按序接收全部32条")
        received.expectedFulfillmentCount = count == 32 ? 32 : 1
        let resultLock = NSLock()
        nonisolated(unsafe) var delivered: [PlaybackAudioSessionEvent] = []
        let lease = PlaybackAudioSessionLease(id: 41, generation: 41)
        let relay = PlaybackAudioSessionEventRelay(identity: identity, lease: lease) { _, _, key, ticket in
            XCTAssertEqual(ticket, drain)
            resultLock.withLock { delivered.append(key.event) }
            received.fulfill()
        }
        XCTAssertTrue(registry.bindEventRelay(relay, to: drain))
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        let pattern: [PlaybackAudioSessionEvent] = [
            .interruptionBegan, .interruptionEnded(shouldResume: false), .mediaServicesWereReset,
            .mediaServicesWereReset, .interruptionBegan, .interruptionEnded(shouldResume: true),
            .interruptionBegan, .interruptionEnded(shouldResume: false)
        ]
        let events = (0..<count).map { pattern[$0 % pattern.count] }
        let authoritativeEvents = registry.executor.sync { () -> [PlaybackAudioSessionEvent] in
            var values: [PlaybackAudioSessionEvent] = []
            for event in events {
                guard let envelope = monitor.emit(event) else { XCTFail("原Cell应签发事件key"); continue }
                // A legacy recommendation after reset cannot authorize automatic
                // resumption. FIFO preserves the monitor's canonical system key.
                let expectedEvent: PlaybackAudioSessionEvent = event == .interruptionEnded(shouldResume: true)
                    ? .interruptionEnded(shouldResume: false) : event
                XCTAssertEqual(envelope.event, expectedEvent,
                    "reset后的自动恢复建议必须被manual-resume gate拒绝，其余事件保持原值")
                values.append(envelope.event)
                relay.send(lease: lease, event: envelope)
            }
            return values
        }
        XCTAssertEqual(authoritativeEvents.count, count)
        let expected: [PlaybackAudioSessionEvent] = count == 32 ? authoritativeEvents
            : [.recoveryFailed(stage: .eventRelayCapacity)]
        await fulfillment(of: [received], timeout: 1)
        XCTAssertEqual(resultLock.withLock { delivered }, expected,
            "只排队尚未进入receiver不能虚占一个in-flight槽；两种reset/interruption次序都须保留")
        relay.deactivate()
        XCTAssertTrue(registry.seal(group))
        let joined = await registry.joinEventRelay(drain, from: cleanup)
        XCTAssertTrue(joined)
        XCTAssertTrue(registry.retire(drain))
        XCTAssertTrue(registry.releaseGroup(group))
        XCTAssertTrue(registry.complete(cleanup))
        XCTAssertTrue(registry.retire(cleanup))
        XCTAssertTrue(registry.seal(parent))
        XCTAssertTrue(registry.releaseGroup(parent))
    }

    func testBlockedExecutorBeganThenEndedCannotSkipOriginalInterruptionCleanup() async throws {
        for shouldResume in [false, true] {
            let retirement = ControlOperationGate()
            let factory = ControlPreparedFactory(retirementGate: retirement)
            let registry = ControlTaskRegistry(allocator: .init())
            let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
            let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
            let service = PlaybackAudioRouteService(registry: registry, owner: owner)
            let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
                routeService: service, backendFactory: factory)
            await controller.play(request())
            registry.executor.sync {
                owner.monitor.emit(.interruptionBegan)
                owner.monitor.emit(.interruptionEnded(shouldResume: shouldResume))
            }
            _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
                if await retirement.hasEntered { return true }
                return false
            }
            guard await retirement.hasEntered else {
                await retirement.release()
                await controller.stop()
                XCTFail("更晚ended不能把原began丢弃；原owner必须进入真实retirement")
                continue
            }
            XCTAssertNil(registry.registeredOutputDrainProof())
            XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1,
                "即使ended(true)已入队，真实排空前也不准激活")
            await retirement.release()
            _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
                if shouldResume {
                    if factory.backends.count == 2 && factory.backends.last?.activationCount == 1 { return true }
                } else if registry.registeredOutputDrainProof() != nil { return true }
                return false
            }
            XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, shouldResume ? 2 : 1)
            XCTAssertEqual(factory.backends.count, shouldResume ? 2 : 1)
            await controller.stop()
        }
    }

    func testReactivationReceiptRejectsAnUnregisteredSourceRecordNonce() throws {
        let fixture = try ControlExplicitResumeFixture()
        let success = expectation(description: "真实SDK完成后取得原receipt")
        let receiptLock = NSLock()
        nonisolated(unsafe) var saved: AudioSessionReactivationCompletionReceipt?
        fixture.owner.monitor.setEventHandler { envelope in
            guard let receipt = envelope.reactivationReceipt else { return }
            receiptLock.withLock { saved = receipt }
            success.fulfill()
        }
        XCTAssertTrue(fixture.owner.requestResume(for: fixture.lease))
        wait(for: [success], timeout: 1)
        let original = try XCTUnwrap(receiptLock.withLock { saved })
        let foreign = AudioSessionReactivationCompletionReceipt(sourceRecordNonce: .max,
            contextNonce: original.contextNonce, proofNonce: original.proofNonce,
            leaseID: original.leaseID, activationNonce: original.activationNonce,
            interruptionEpoch: original.interruptionEpoch, mediaServicesEpoch: original.mediaServicesEpoch,
            audioAdmissionFenceRevision: original.audioAdmissionFenceRevision)
        XCTAssertTrue(fixture.registry.acceptsReactivationCompletion(original))
        XCTAssertFalse(fixture.registry.acceptsReactivationCompletion(foreign),
            "当前active/proof匹配也不能补造从未登记过的source record")
    }

    func testAcquisitionCancellationCannotDiscardARegisteredLeaseOrItsSDKRecord() throws {
        let fixture = try AcquiringOutputFixture()
        let activation = try fixture.prepareActivation()
        let before = fixture.registry.ownedResourceSnapshot()
        XCTAssertNotNil(before)
        XCTAssertFalse(fixture.registry.cancelAcquisitionSession(),
            "旧acquisition便捷清理不得抹掉真实lease和原SDK命令责任")
        XCTAssertNotNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertEqual(fixture.registry.phase(of: activation), .queued)
        XCTAssertNotNil(fixture.registry.cleanupReservationSnapshot())
    }

    func testUserPauseClosesTheExactRegistryIntervalAndResumeUsesItsLifecycle() async throws {
        let registry = ControlTaskRegistry(allocator: .init())
        let factory = ControlPreparedFactory()
        let controller = try routedController(registry: registry, factory: factory)
        await controller.play(request())
        let backend = try XCTUnwrap(factory.backends.first)
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot()?.activation)
        XCTAssertNotNil(registry.outputResourceContextSnapshot()?.interval)
        await controller.setPaused(true)
        XCTAssertEqual(backend.suspensionEpochs, [original.outputLifecycleEpoch])
        XCTAssertNil(registry.outputResourceContextSnapshot()?.interval,
            "真实suspend回执必须关闭原潜在可出声区间")
        XCTAssertNil(registry.outputResourceContextSnapshot()?.activation)
        await controller.setPaused(false)
        XCTAssertEqual(backend.activationCount, 2)
        XCTAssertEqual(backend.activationEpoch?.outputLifecycleEpoch, original.outputLifecycleEpoch,
            "pause保留prepared时不能伪造新lifecycle")
        XCTAssertEqual(backend.activationEpoch, registry.outputResourceContextSnapshot()?.activation)
        XCTAssertNotNil(registry.outputResourceContextSnapshot()?.interval)
        await controller.stop()
    }

    func testProductionEndedTrueUsesRealActivationBeforeSuccessor() async throws {
        let factory = ControlPreparedFactory()
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        owner.monitor.emit(.interruptionBegan)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.registeredOutputDrainProof() != nil { return true }
            return false
        }
        XCTAssertNotNil(registry.registeredOutputDrainProof())
        owner.monitor.emit(.interruptionEnded(shouldResume: true))
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if factory.backends.count == 2 && factory.backends.last?.activationCount == 1 { return true }
            return false
        }
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 2)
        XCTAssertEqual(factory.backends.count, 2)
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        await controller.stop()
    }

    func testStopJoinsProductionInterruptionRetirementWithoutReactivation() async throws {
        let retirement = ControlOperationGate()
        let factory = ControlPreparedFactory(retirementGate: retirement)
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        owner.monitor.emit(.interruptionBegan)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if await retirement.hasEntered { return true }
            return false
        }
        guard await retirement.hasEntered else {
            await retirement.release()
            await controller.stop()
            return XCTFail("必须实际进入原retirement")
        }
        let stop = Task { await controller.stop() }
        await Task.yield()
        XCTAssertNotNil(registry.ownedResourceSnapshot())
        await retirement.release()
        await stop.value
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1)
        XCTAssertEqual(sdk.lock.withLock { sdk.deactivateCallCount }, 1)
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testProductionInterruptionDrainWaitsForOwnedTailBeforeExplicitResume() async throws {
        let retirement = ControlOperationGate()
        let factory = ControlPreparedFactory(retirementGate: retirement)
        let registry = ControlTaskRegistry(allocator: .init())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        owner.monitor.emit(.interruptionBegan)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if await retirement.hasEntered { return true }
            return false
        }
        guard await retirement.hasEntered else {
            await retirement.release()
            await controller.stop()
            return XCTFail("生产began必须进入原owned cleanup的真实retirement")
        }
        XCTAssertNil(registry.registeredOutputDrainProof(), "真实retirement未返回不得发行proof")
        owner.monitor.emit(.interruptionEnded(shouldResume: false))
        await retirement.release()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if registry.registeredOutputDrainProof() != nil { return true }
            return false
        }
        XCTAssertNotNil(registry.registeredOutputDrainProof())
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 1, "ended(false)本身不能恢复")
        let activationEntered = expectation(description: "生产显式恢复进入真实SDK")
        let activationGate = DispatchSemaphore(value: 0)
        sdk.lock.withLock { sdk.onActivate = { activationEntered.fulfill(); activationGate.wait() } }
        await controller.setPaused(false)
        await fulfillment(of: [activationEntered], timeout: 1)
        XCTAssertEqual(factory.backends.count, 1, "SDK返回前不能创建后继出声对象")
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        activationGate.signal()
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if factory.backends.count == 2 && factory.backends.last?.activationCount == 1 { return true }
            return false
        }
        XCTAssertEqual(factory.backends.count, 2)
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.activation, factory.backends.last?.activationEpoch)
        XCTAssertEqual(factory.backends.first?.retirementEpochs.count, 1)
        await controller.stop()
    }

    func testExplicitResumeWaitsForRealActivationCompletion() throws {
        let fixture = try ControlExplicitResumeFixture()
        let entered = expectation(description: "真实恢复activation已进入")
        let success = expectation(description: "准确completion后才恢复")
        let completionGate = DispatchSemaphore(value: 0)
        let successLock = NSLock()
        nonisolated(unsafe) var successes = 0
        fixture.sdk.onActivate = { entered.fulfill(); completionGate.wait() }
        fixture.owner.monitor.setEventHandler { event in
            if event.event == .explicitResumeSucceeded {
                XCTAssertNotNil(event.reactivationReceipt)
                successLock.withLock { successes += 1 }
                success.fulfill()
            }
        }
        XCTAssertTrue(fixture.owner.requestResume(for: fixture.lease))
        wait(for: [entered], timeout: 1)
        XCTAssertFalse(fixture.owner.requestResume(for: fixture.lease), "原activation运行期间不得重复签发")
        XCTAssertEqual(successLock.withLock { successes }, 0, "SDK尚未返回不能伪造成功")
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        completionGate.signal()
        wait(for: [success], timeout: 1)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 1)
        XCTAssertNotNil(fixture.registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
    }

    func testNewInterruptionWinsAgainstExplicitResumeActivationCompletion() throws {
        try assertPhysicalEventWinsAgainstExplicitResume(.interruptionBegan)
    }

    func testMediaResetWinsAgainstExplicitResumeActivationCompletion() throws {
        try assertPhysicalEventWinsAgainstExplicitResume(.mediaServicesWereReset)
    }

    private func assertPhysicalEventWinsAgainstExplicitResume(_ physicalEvent: PlaybackAudioSessionEvent) throws {
        let fixture = try ControlExplicitResumeFixture()
        let entered = expectation(description: "真实恢复activation已进入")
        let returned = expectation(description: "真实SDK调用允许返回")
        let staleSuccess = expectation(description: "新began之后旧completion不能成功")
        staleSuccess.isInverted = true
        let completionGate = DispatchSemaphore(value: 0)
        fixture.sdk.onActivate = { entered.fulfill(); completionGate.wait(); returned.fulfill() }
        fixture.owner.monitor.setEventHandler { event in
            if event.event == .explicitResumeSucceeded { staleSuccess.fulfill() }
        }
        let originalActionEpoch = AudioSessionLifecycleEpoch(fixture.registry.executor.safetyIngress.snapshot)
        XCTAssertTrue(fixture.owner.requestResume(for: fixture.lease, expectedEpoch: originalActionEpoch))
        wait(for: [entered], timeout: 1)
        fixture.owner.monitor.emit(physicalEvent)
        completionGate.signal()
        wait(for: [returned, staleSuccess], timeout: 0.1)
        XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 1)
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        XCTAssertFalse(fixture.owner.requestResume(for: fixture.lease, expectedEpoch: originalActionEpoch),
            "The pre-event user action cannot adopt the new physical epoch")
        if physicalEvent == .mediaServicesWereReset {
            XCTAssertTrue(fixture.owner.requestResume(for: fixture.lease),
                "A fresh post-reset action may be retained while current configuration is pending")
            XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
            XCTAssertEqual(fixture.sdk.lock.withLock { fixture.sdk.activateCallCount }, 1,
                "Fresh intent cannot activate before the new physical drain/configuration proof exists")
            XCTAssertNil(fixture.registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        } else {
            XCTAssertFalse(fixture.owner.requestResume(for: fixture.lease),
                "A real current interruption still vetoes even a fresh user action")
        }
    }

    func testSupersededRequestAdmissionCannotAcquireOrCancelItsReplacement() throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let first = try registry.admitPlaybackRequest(requestID: UUID())
        let replacement = try registry.admitPlaybackRequest(requestID: UUID())
        guard case .coldStart(let firstBudget) = first else { return XCTFail("必须为cold-start准入") }
        XCTAssertFalse(registry.cancelPlaybackRequest(firstBudget.identity.sessionIdentity))
        XCTAssertEqual(registry.playbackRequestAdmissionSnapshot(), replacement)
        XCTAssertNil(try registry.beginOutputAcquisition(admission: first,
            resetRecoveryMandatorySuffix: 3_000_000_000))
        XCTAssertNotNil(try registry.beginOutputAcquisition(admission: replacement,
            resetRecoveryMandatorySuffix: 3_000_000_000))
    }

    func testColdStartWaitingForPredecessorCannotRefillItsBudget() throws {
        let clock = ManualPlaybackClock(8_000_000_000)
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator(), clock: clock)
        let admission = try registry.admitPlaybackRequest(requestID: UUID())
        clock.advance(nanoseconds: 60_000_000_000)
        XCTAssertNil(try registry.beginOutputAcquisition(admission: admission,
            resetRecoveryMandatorySuffix: 3_000_000_000), "原60秒已到，不能从acquire重新计时")
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testExhaustedRequestIdentityFailsClosedWithoutAnAcquisition() throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator(
            initialIssuedValue: .max, initialNamespace: .session))
        XCTAssertThrowsError(try registry.admitPlaybackRequest(requestID: UUID()))
        XCTAssertNil(registry.playbackRequestAdmissionSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testUnboundRelaysCannotStartReceiverTasks() async {
        let identity = PlaybackRunIdentity(sessionID: 37, requestID: UUID())
        let unexpected = expectation(description: "没有owned record的relay不能启动receiver")
        unexpected.isInverted = true
        let pipeline = PlaybackSessionEventRelay(identity: identity) { _, _ in unexpected.fulfill() }
        let audio = PlaybackAudioSessionEventRelay(identity: identity, lease: .init(id: 37, generation: 37)) {
            _, _, _, _ in unexpected.fulfill()
        }
        pipeline.send(.ready(readinessCycle: 0))
        audio.send(lease: .init(id: 37, generation: 37),
            event: .init(event: .explicitResumeSucceeded, systemReceipt: nil))
        await fulfillment(of: [unexpected], timeout: 0.05)
        pipeline.deactivate()
        audio.deactivate()
    }

    func testProductionControllerOwnsBothRelayRecordsDuringBackendPrepare() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let gate = ControlOperationGate()
        let factory = ControlPreparedFactory(prepareGate: gate)
        let controller = try routedController(registry: registry, factory: factory)
        let requested = request()
        let play = Task { await controller.play(requested) }
        await gate.waitUntilEntered()
        let count = registry.debugActiveCommandRecords.reduce(0) { count, record in
            guard case .eventDrain = record.payload else { return count }
            return count + 1
        }
        XCTAssertEqual(count, 2, "实际controller的pipeline/audio relay都必须由原Registry记录持有")
        await gate.release()
        await play.value
        await controller.stop()
    }

    func testPendingResetRejectsRelayTaskAllocationAtTheHandleHandoffBarrier() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let identity = PlaybackRunIdentity(sessionID: 36, requestID: UUID())
        let (group, ticket, cleanup) = try drainTickets(registry: registry, identity: identity)
        let unexpected = expectation(description: "旧epoch的receiver不能运行")
        unexpected.isInverted = true
        let relay = PlaybackSessionEventRelay(identity: identity) { _, _ in unexpected.fulfill() }
        XCTAssertTrue(registry.bindEventRelay(relay, to: ticket))
        registry.executor.sync {
            relay.send(.ready(readinessCycle: 0))
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            // 真实source的具名消费入口；固定执行顺序保证安全事件先赢，无sleep竞争。
            registry.drainOwnedEventRelays()
            if let record = registry.debugActiveCommandRecords.first(where: { $0.controlTaskTicket == ticket }),
               case .eventDrain(let runner) = record.payload {
                XCTAssertNil(runner.task, "先线性化的reset必须在分配/换手Task以前取消旧record")
            } else { XCTFail("原record必须继续保有待清理relay") }
        }
        await fulfillment(of: [unexpected], timeout: 0.05)
        XCTAssertTrue(registry.seal(group))
        let joined = await registry.joinEventRelay(ticket, from: cleanup)
        XCTAssertTrue(joined)
        XCTAssertTrue(registry.retire(ticket))
        XCTAssertTrue(registry.releaseGroup(group))
    }

    private func drainTickets(registry: ControlTaskRegistry, identity: PlaybackRunIdentity) throws
        -> (group: ControlTaskGroupTicket, ticket: ControlTaskTicket, cleanup: ControlTaskTicket) {
        let session = PlaybackSessionIdentity(sessionID: identity.sessionID, requestID: identity.requestID)
        let parent = try registry.createGroup(resource: .context(session: session, nonce: 1))
        let group = try registry.createGroup(resource: .session(session), parent: parent)
        let ticket = try registry.enqueue(group: group, slot: .accounting, policy: .routeNeutral)
        let cleanup = try registry.enqueue(group: parent, slot: .cancel, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(cleanup))
        return (group, ticket, cleanup)
    }

    func testForeignCleanupOwnerCannotJoinTheRelayRecord() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let identity = PlaybackRunIdentity(sessionID: 34, requestID: UUID())
        let (group, ticket, cleanup) = try drainTickets(registry: registry, identity: identity)
        let foreignGroup = try registry.createGroup(resource: .session(.init(sessionID: 35, requestID: UUID())))
        let foreign = try registry.enqueue(group: foreignGroup, slot: .cancel, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(foreign))
        let relay = PlaybackSessionEventRelay(identity: identity) { _, _ in }
        XCTAssertTrue(registry.bindEventRelay(relay, to: ticket))
        XCTAssertTrue(registry.seal(group))
        let rejected = await registry.joinEventRelay(ticket, from: foreign)
        XCTAssertFalse(rejected, "其他session的cleanup不得处置原relay")
        let accepted = await registry.joinEventRelay(ticket, from: cleanup)
        XCTAssertTrue(accepted)
        XCTAssertTrue(registry.retire(ticket))
        XCTAssertTrue(registry.releaseGroup(group))
    }

    func testAudioRelayUsesTheSameOwnedDrainAndCannotCompleteBeforeJoin() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let identity = PlaybackRunIdentity(sessionID: 32, requestID: UUID())
        let (group, ticket, cleanup) = try drainTickets(registry: registry, identity: identity)
        let gate = ControlOperationGate()
        let entered = expectation(description: "audio receiver已进入")
        let relay = PlaybackAudioSessionEventRelay(identity: identity, lease: .init(id: 32, generation: 32)) { _, _, _, _ in
            entered.fulfill()
            await gate.enter()
        }
        XCTAssertTrue(registry.bindEventRelay(relay, to: ticket))
        relay.send(lease: .init(id: 32, generation: 32),
            event: .init(event: .explicitResumeSucceeded, systemReceipt: nil))
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(registry.phase(of: ticket), .running)
        XCTAssertFalse(registry.complete(ticket), "通用completion不能绕过原Task的join")
        relay.deactivate()
        XCTAssertTrue(registry.seal(group))
        XCTAssertFalse(registry.isTerminal(group))
        await gate.release()
        let joined = await registry.joinEventRelay(ticket, from: cleanup)
        XCTAssertTrue(joined)
        XCTAssertTrue(registry.retire(ticket))
        XCTAssertTrue(registry.releaseGroup(group))
    }

    func testSealedOwnedDrainRejectsTheNextQueuedDelivery() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let identity = PlaybackRunIdentity(sessionID: 33, requestID: UUID())
        let (group, ticket, cleanup) = try drainTickets(registry: registry, identity: identity)
        let gate = ControlOperationGate()
        let entered = expectation(description: "第一个receiver已进入")
        let rejected = expectation(description: "seal后的第二个事件不能交付")
        rejected.isInverted = true
        let firstReturned = expectation(description: "第一个receiver已返回")
        let relay = PlaybackSessionEventRelay(identity: identity) { _, event in
            if event == .ready(readinessCycle: 0) {
                entered.fulfill()
                await gate.enter()
                firstReturned.fulfill()
            } else { rejected.fulfill() }
        }
        XCTAssertTrue(registry.bindEventRelay(relay, to: ticket))
        relay.send(.ready(readinessCycle: 0))
        await fulfillment(of: [entered], timeout: 3)
        relay.send(.ready(readinessCycle: 1))
        XCTAssertTrue(registry.seal(group))
        await gate.release()
        await fulfillment(of: [firstReturned], timeout: 3)
        await fulfillment(of: [rejected], timeout: 0.05)
        let joined = await registry.joinEventRelay(ticket, from: cleanup)
        XCTAssertTrue(joined)
        XCTAssertTrue(registry.retire(ticket))
        XCTAssertTrue(registry.releaseGroup(group))
    }

    func testRegistryOwnsTheRelayDrainUntilActualReceiverExit() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let identity = PlaybackRunIdentity(sessionID: 31, requestID: UUID())
        let (group, ticket, cleanup) = try drainTickets(registry: registry, identity: identity)
        let gate = ControlOperationGate()
        let entered = expectation(description: "原record的receiver已进入")
        let relay = PlaybackSessionEventRelay(identity: identity) { _, _ in
            entered.fulfill()
            await gate.enter()
        }
        XCTAssertTrue(registry.bindEventRelay(relay, to: ticket))
        relay.send(.ready(readinessCycle: 0))
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(registry.phase(of: ticket), .running,
            "receiver必须由同一Registry已claim的原record持有")
        relay.deactivate()
        XCTAssertTrue(registry.seal(group))
        XCTAssertFalse(registry.isTerminal(group), "deactivate不能把尚未返回的receiver冒充terminal")
        await gate.release()
        let joined = await registry.joinEventRelay(ticket, from: cleanup)
        XCTAssertTrue(joined, "必须等待原Task真实退出才可确认join")
        XCTAssertEqual(registry.phase(of: ticket), .terminal(.canceled))
        XCTAssertTrue(registry.retire(ticket))
        XCTAssertTrue(registry.releaseGroup(group))
    }

    private func request(_ channel: String = "local") -> PlaybackRequest {
        PlaybackRequest(sourceProfileID: UUID(), channelID: channel,
            streamURL: URL(string: "http://localhost/fixture.m3u8")!, title: "本地测试")
    }

    private func routedController(registry: ControlTaskRegistry,
        factory: ControlPreparedFactory) throws -> PlaybackController {
        let owner = try PlaybackAudioSessionOwner(registry: registry,
            sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        return PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
    }

    @MainActor
    func testPublicInitializerCreatesCleanlyStoppableController() async {
        let controller = PlaybackController()
        let initial = await controller.currentStateForTesting
        XCTAssertEqual(initial, .idle)
        await controller.stop()
        let afterStop = await controller.currentStateForTesting
        XCTAssertEqual(afterStop, .idle)
    }

    func testUnregisteredExplicitResumeCannotFabricateActivationSuccess() throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let success = expectation(description: "错误的恢复成功不能发布")
        success.isInverted = true
        owner.monitor.setEventHandler { event in
            if event.event == .explicitResumeSucceeded { success.fulfill() }
        }
        let accepted = owner.requestResume(for: .init(id: 999, generation: 999))
        XCTAssertFalse(accepted, "未经登记的lease没有任何恢复调用权")
        XCTAssertEqual(sdk.lock.withLock { sdk.activateCallCount }, 0)
        wait(for: [success], timeout: 0.01)
    }

    func testInstalledBackendIsOwnedByTheRegistryContext() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let factory = ControlPreparedFactory()
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        await controller.play(request())
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .installed,
            "完成prepare的实际backend必须安装在唯一Registry资源形态内")
        guard case .backend(let identity, let lifecycle, _, _, _) = registry.ownedResourceSnapshot()?.payload else {
            XCTFail("Registry仅持有lease，controller旁路持有了实际backend")
            await controller.stop()
            return
        }
        XCTAssertEqual(identity, factory.backends.first?.identity)
        XCTAssertEqual(lifecycle, factory.backends.first?.activationEpoch?.outputLifecycleEpoch)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.activation, factory.backends.first?.activationEpoch)
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.prepared == true)
        XCTAssertNotNil(registry.outputResourceContextSnapshot()?.interval,
            "真实正速率调用之前必须取得唯一潜在出声interval")
        await controller.stop()
        let output = try XCTUnwrap(lifecycle)
        XCTAssertEqual(factory.backends.first?.suspensionEpochs, [output], "只可由原owner静止原lifecycle一次")
        XCTAssertEqual(factory.backends.first?.retirementEpochs, [output], "只可由原owner退休原lifecycle一次")
        XCTAssertNil(registry.ownedResourceSnapshot(), "stop必须释放原backend和lease")
        XCTAssertNil(registry.cleanupReservationSnapshot(), "实际退出后才能释放原cleanup预留")
        XCTAssertEqual(sdk.lock.withLock { sdk.deactivateCallCount }, 1)
    }

    func testColdStartBudgetUsesTheRequestAdmissionClockInstant() async throws {
        let clock = ManualPlaybackClock(8_000_000_000)
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator(), clock: clock)
        let gate = ControlOperationGate()
        let factory = ControlPreparedFactory(prepareGate: gate)
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        let request = request()
        let play = Task { await controller.play(request) }
        // 只推进真实sampler之后的单调时钟；不直接写stable commit或伪造路由。
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            sdk.lock.withLock { sdk.routeCallCount > 0 } && registry.debugHasArmedRouteStabilityCandidate
        }
        clock.advance(nanoseconds: 125_000_000)
        await controlExecutorFence(registry)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            await gate.hasEntered
        }
        let entered = await gate.hasEntered
        let state = await controller.currentStateForTesting
        XCTAssertTrue(entered, "实际factory/prepare未进入；状态：\(state)")
        let deadline = registry.outputResourceContextSnapshot()?.parentDeadline
        if case .coldStart(let budget) = deadline {
            XCTAssertEqual(budget.originInstant, 8_000_000_000,
                "不能把真实单调时钟的请求准入时刻改写为0")
            guard case .coldStart(let admitted) = registry.playbackRequestAdmissionSnapshot() else {
                return XCTFail("请求身份和原始预算必须在唯一Authority登记，不能仅保存在controller局部")
            }
            XCTAssertEqual(admitted.identity, budget.identity)
            XCTAssertEqual(admitted.originInstant, budget.originInstant)
        } else {
            XCTFail("首次准备必须沿用准入时安装的cold-start预算")
        }
        await gate.release()
        await play.value
        await controller.stop()
    }

    func testRepeatedHandoffJoinsTheExistingRetirement() async throws {
        let harness = BackendOwnershipTestHarness()
        await harness.playLocal()
        harness.holdOldStopConfirmation()
        await harness.requestAirPlay()
        await harness.controller.requestRouteHandoff(to: .hlsAVPlayer)
        XCTAssertEqual(harness.backendCreationCount, 1, "重复请求不能越过旧retirement")
        harness.confirmOldStopAndRetirement()
        await harness.drain()
        // The explicit handoff can return while its route-resample receiver is
        // still completing recovery. Observe physical successor activation;
        // a fixed number of scheduler yields is not a completion receipt.
        try await harness.waitForAudibleSuccessor()
        XCTAssertEqual(harness.backendCreationCount, 2)
        XCTAssertEqual(harness.maximumPotentiallyAudibleOutputs, 1)
        XCTAssertEqual(harness.currentAudibleOutputs, 1,
            "交接终值：\(String(describing: harness.registry.outputResourceContextSnapshot()))；路由：\(String(describing: harness.registry.outputRouteObservationSnapshot()))")
        await harness.controller.stop()
    }

    func testRouteReversalRecomputesTheSuccessorAfterRetirement() async throws {
        let harness = BackendOwnershipTestHarness()
        await harness.playLocal()
        harness.holdOldStopConfirmation()
        await harness.requestAirPlay()
        harness.setRoute(.sampleBuffer)
        await harness.controller.requestRouteHandoff(to: .sampleBuffer)
        harness.confirmOldStopAndRetirement()
        await harness.drain()
        try await harness.waitForAudibleSuccessor()
        XCTAssertEqual(harness.factory.createdBackends.last?.kind, .sampleBuffer,
            "旧stop期间的A→B→A必须由最新目标决定successor")
        XCTAssertEqual(harness.maximumPotentiallyAudibleOutputs, 1)
        XCTAssertEqual(harness.currentAudibleOutputs, 1)
        await harness.controller.stop()
    }

    func testOldStopCannotPublishStoppedOverANewlyAdmittedPlay() async throws {
        let harness = BackendOwnershipTestHarness()
        await harness.playLocal()
        harness.holdOldStopConfirmation()
        let first = try XCTUnwrap(harness.factory.createdBackends.first)
        let stop = Task { await harness.controller.stop() }
        await first.waitForRetireEntered()
        let replacement = request("replacement")
        let states = await harness.controller.events()
        let admitted = expectation(description: "新play在旧stop等待期间已准入")
        let observation = Task {
            for await state in states {
                if state == .preparing(replacement) { admitted.fulfill(); return }
            }
        }
        let play = Task { await harness.controller.play(replacement) }
        await fulfillment(of: [admitted], timeout: 3)
        harness.confirmOldStopAndRetirement()
        await stop.value
        await play.value
        let state = await harness.controller.currentStateForTesting
        XCTAssertNotEqual(state, .stopped, "旧stop尾部不能覆盖新play的状态")
        XCTAssertEqual(harness.backendCreationCount, 2)
        observation.cancel()
        await harness.controller.stop()
    }

    func testPauseThenResumeDuringPrepareWaitsAndActivatesExactlyOnce() async throws {
        let gate = ControlOperationGate()
        let factory = ControlPreparedFactory(prepareGate: gate)
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        let request = request()
        let play = Task { await controller.play(request) }
        await gate.waitUntilEntered()
        let backend = try XCTUnwrap(factory.backends.first)
        await controller.setPaused(true)
        await controller.setPaused(false)
        XCTAssertEqual(backend.activationCount, 0, "prepare尚未返回，resume只能更新intent")
        XCTAssertTrue(backend.suspensionEpochs.isEmpty, "prepare期间pause不能调用未完成backend的输出API")
        await gate.release()
        await play.value
        XCTAssertEqual(backend.activationCount, 1, "prepared后只可消费一次最新许可")
        XCTAssertEqual(backend.activationEpoch, registry.outputResourceContextSnapshot()?.activation)
        await controller.stop()
    }

    func testOneSystemEventAdvancesItsRevisionAndEpochOnlyOnce() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let owner = try PlaybackAudioSessionOwner(registry: registry,
            sdk: FakeAudioSessionSDK(initialPorts: .hdmi))
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: ControlPreparedFactory())
        await controller.play(request())
        let stream = await controller.events()
        let delivered = expectation(description: "真实monitor事件已由controller消费")
        let observation = Task {
            for await state in stream {
                if case .recovering = state { delivered.fulfill(); return }
            }
        }
        let before = registry.executor.safetyIngress.snapshot
        owner.monitor.emit(.interruptionBegan)
        await fulfillment(of: [delivered], timeout: 3)
        let after = registry.executor.safetyIngress.snapshot
        XCTAssertEqual(after.throughRevision, before.throughRevision + 1)
        XCTAssertEqual(after.interruptionEpoch, before.interruptionEpoch + 1)
        XCTAssertEqual(after.audioAdmissionFenceRevision, before.audioAdmissionFenceRevision + 1)
        observation.cancel()
        await controller.stop()
    }

    func testBackendStoppedReleasesTheOriginalRegistryLease() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let factory = ControlPreparedFactory()
        let controller = try routedController(registry: registry, factory: factory)
        await controller.play(request())
        let stream = await controller.events()
        let delivered = expectation(description: "backend终态已消费")
        let observation = Task {
            for await state in stream {
                if state == .stopped { delivered.fulfill(); return }
            }
        }
        try XCTUnwrap(factory.backends.first).emit(.stopped)
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertNil(registry.ownedResourceSnapshot(), "终态不能只清空controller旁路backend")
        XCTAssertNil(registry.outputResourceContextSnapshot())
        observation.cancel()
        await controller.stop()
    }

    func testBackendTerminalRetirementIsOwnedAndStopJoinsItsExactTail() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let gate = ControlOperationGate()
        let factory = ControlPreparedFactory(retirementGate: gate)
        let controller = try routedController(registry: registry, factory: factory)
        await controller.play(request())
        let backend = try XCTUnwrap(factory.backends.first)
        backend.emit(.stopped)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: registry) {
            if await gate.hasEntered { return true }
            return false
        }
        guard await gate.hasEntered else {
            await gate.release()
            await controller.stop()
            return XCTFail("backend终态必须由原owned cleanup runner进入真实retirement")
        }
        let owned = registry.debugActiveCommandRecords.first { $0.slot == .committedCleanup }
        XCTAssertNotNil(owned?.payload, "SDK等待期间原cleanup record必须强持真实Task runner")
        let stop = Task { await controller.stop() }
        await Task.yield()
        XCTAssertNotNil(registry.ownedResourceSnapshot())
        await gate.release()
        await stop.value
        XCTAssertEqual(backend.retirementEpochs.count, 1)
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0, "stop须join真实尾部后释放原记录与group")
    }

    func testSameSessionRetiredBackendTerminalCannotClearItsSuccessor() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = ControlPreparedFactory()
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: service, backendFactory: factory)
        let requested = request()
        await controller.play(requested)
        let predecessor = try XCTUnwrap(factory.backends.first)
        let predecessorDrainRecord = try XCTUnwrap(controlOwnedRecords(registry).first {
            guard case .eventDrain(let runner) = $0.payload else { return false }
            if case .pipeline = runner.relay { return true }
            return false
        })
        guard case .eventDrain(let predecessorDrain) = predecessorDrainRecord.payload,
              case .pipeline(let predecessorRelay) = predecessorDrain.relay else {
            return XCTFail("The predecessor must use its original owned pipeline relay")
        }
        sdk.lock.withLock { sdk.initialPorts = .airPlay }
        await controller.requestRouteHandoff(to: .hlsAVPlayer)

        // Stable commit wakes prepareSuccessor before the route timer schedules
        // its recovery callback. Finish that executor callback, then join the
        // real recovery transaction before observing the settled successor.
        registry.executor.sync {}
        await controller.recoveryCoordinator.waitForCurrentRecovery()
        let successor = try XCTUnwrap(factory.backends.last)
        XCTAssertNotEqual(predecessor.identity, successor.identity)
        XCTAssertNil(registry.phase(of: predecessorDrainRecord.controlTaskTicket),
            "The handoff must join and retire the predecessor's exact drain record")
        XCTAssertTrue(registry.executor.sync { predecessorDrain.joining })
        XCTAssertFalse(predecessorRelay.claimOwnedDrainRequest())
        let settled = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(settled.candidateBackendIdentity, successor.identity)
        XCTAssertTrue(settled.prepared)
        XCTAssertNil(settled.owner)
        XCTAssertEqual(registry.playbackStateSnapshot(), .playing(requested))
        XCTAssertEqual(factory.outputConcurrency.current, 1)
        let retirementBaseline = successor.retirementEpochs
        let activationBaseline = successor.activationCount
        let admissionBaseline = registry.playbackRequestAdmissionSnapshot()

        predecessor.emit(.stopped)
        XCTAssertFalse(predecessorRelay.claimOwnedDrainRequest(),
            "The retired relay must reject late ingress synchronously")
        await predecessorRelay.drainOwned(registry: registry, ticket: predecessorDrainRecord.controlTaskTicket)
        registry.executor.sync {}
        await controller.recoveryCoordinator.waitForCurrentRecovery()
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.candidateBackendIdentity, successor.identity)
        XCTAssertEqual(successor.retirementEpochs, retirementBaseline,
            "A late predecessor terminal cannot add any successor retirement")
        XCTAssertEqual(successor.activationCount, activationBaseline)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.activation, settled.activation)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.owner)
        XCTAssertEqual(registry.playbackRequestAdmissionSnapshot(), admissionBaseline)
        XCTAssertEqual(registry.playbackStateSnapshot(), .playing(requested))
        XCTAssertEqual(factory.outputConcurrency.current, 1)
        XCTAssertEqual(factory.outputConcurrency.maximum, 1)
        await controller.stop()
    }

    func testPipelineRelayOverflowProducesOneTerminalInsteadOfSilentlyDroppingEvents() async throws {
        let gate = ControlOperationGate()
        let failed = expectation(description: "容量溢出必须交付明确终态")
        failed.assertForOverFulfill = true
        let identity = PlaybackRunIdentity(sessionID: 1, requestID: UUID())
        let relay = PlaybackSessionEventRelay(identity: identity) { _, event in
            await gate.enter()
            if event == .failed(.controlEventCapacityExceeded) { failed.fulfill() }
        }
        try bindOwnedRelayForTesting(.pipeline(relay), identity: identity)
        relay.send(.ready(readinessCycle: 0))
        await gate.waitUntilEntered()
        for value in 1...64 { relay.send(.ready(readinessCycle: UInt64(value))) }
        await gate.release()
        await fulfillment(of: [failed], timeout: 2)
        relay.deactivate()
    }

    func testPipelineRelayCoalescesSameGenerationMediaInformationWithoutOverflow() async throws {
        let gate = ControlOperationGate()
        let identity = PlaybackRunIdentity(sessionID: 2, requestID: UUID())
        let observed = PlaybackStreamRecorder<PlaybackPipelineEvent>()
        let relay = PlaybackSessionEventRelay(identity: identity) { _, event in
            if event == .ready(readinessCycle: 0) { await gate.enter() }
            observed.append(event)
        }
        try bindOwnedRelayForTesting(.pipeline(relay), identity: identity)
        relay.send(.ready(readinessCycle: 0))
        await gate.waitUntilEntered()
        // Sending 100 .mediaInformation updates for the same generation while
        // draining is blocked must coalesce in place rather than overflowing the 32-slot ring.
        let generation = MediaGeneration(rawValue: 1)
        for index in 1...100 {
            let info = PlaybackMediaInformation(
                width: Int32(1_000 + index),
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 60_000, den: 1_001),
                outputFrameRate: 60_000.0 / 1_001.0,
                isSmoothMotionEnhanced: false
            )
            relay.send(.mediaInformation(info, generation: generation))
        }
        await gate.release()
        _ = await waitForControlCondition(timeout: .seconds(2)) { !(observed.snapshot.count < 2) }
        XCTAssertEqual(observed.snapshot.count, 2)
        XCTAssertFalse(observed.snapshot.contains(.failed(.controlEventCapacityExceeded)))
        if case let .mediaInformation(finalInfo?, finalGen) = observed.snapshot.last {
            XCTAssertEqual(finalGen, generation)
            XCTAssertEqual(finalInfo.width, 1_100)
        } else {
            XCTFail("Expected coalesced final mediaInformation event")
        }
        relay.deactivate()
    }

    func testAudioRelayOverflowProducesOneTerminalInsteadOfSilentlyDroppingEvents() async throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        let gate = ControlOperationGate()
        let failed = expectation(description: "音频事件容量溢出必须交付明确终态")
        failed.assertForOverFulfill = true
        let identity = PlaybackRunIdentity(sessionID: 1, requestID: UUID())
        let relay = PlaybackAudioSessionEventRelay(identity: identity, lease: .init(id: 1, generation: 1)) { _, _, envelope, _ in
            await gate.enter()
            if envelope.event == .recoveryFailed(stage: .eventRelayCapacity) { failed.fulfill() }
        }
        try bindOwnedRelayForTesting(.audio(relay), identity: identity)
        let lease = PlaybackAudioSessionLease(id: 1, generation: 1)
        relay.send(lease: lease, event: try XCTUnwrap(monitor.emit(.interruptionBegan)))
        await gate.waitUntilEntered()
        for _ in 0..<64 {
            relay.send(lease: lease, event: try XCTUnwrap(monitor.emit(.interruptionEnded(shouldResume: false))))
        }
        await gate.release()
        await fulfillment(of: [failed], timeout: 2)
        relay.deactivate()
    }
}
