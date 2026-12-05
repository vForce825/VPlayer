// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Dispatch
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback


final class ControlTaskRegistryTests: XCTestCase {
    func testStopAndTerminalOwnerJoinCancelHeldPreparationTask() async throws {
        for reason: OutputTransitionReason in [.stop, .terminal] {
            let gate = RegistryHeldActivationCancellationGate()
            let backend = CurrentPlaybackRateGateBackend(consumeActivation: true, prepareGate: gate)
            let graph = try OutputGraphFixture(backendObject: backend)
            let registry = graph.registry
            backend.configure(identity: graph.lifecycle.backendIdentity)
            let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
            XCTAssertTrue(registry.startOutputPrepareOperation(prepare))
            defer { gate.releaseForFailedRED() }
            let entryDeadline = ContinuousClock.now + .seconds(2)
            while !gate.started, ContinuousClock.now < entryDeadline { await Task.yield() }
            guard gate.started else {
                XCTFail("The original preparation must enter its cancellation-aware await")
                gate.releaseForFailedRED()
                _ = await registry.joinOutputBackendOperation(prepare)
                return
            }
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(registry.beginOutputTransition(contextNonce: context.contextNonce,
                reason: reason, anchorInstant: registry.clock.nowNanoseconds, teardown: true))
            XCTAssertEqual(registry.phase(of: prepare), .cancelRequested)
            let join = Task { await registry.joinOutputBackendOperations(owner: owner) }
            let deadline = ContinuousClock.now + .seconds(2)
            while !gate.cancellationObserved, ContinuousClock.now < deadline { await Task.yield() }
            let canceled = gate.cancellationObserved
            XCTAssertTrue(canceled, "Owner sealing must deliver cancellation to the exact prepare runner")
            XCTAssertFalse(registry.outputResourceContextSnapshot()?.retirementConfirmed ?? true,
                "Cancellation does not manufacture physical retirement")
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner, owner)
            if !canceled { gate.releaseForFailedRED() }
            let joined = await join.value
            XCTAssertTrue(joined)
            guard case .canceled = await registry.joinOutputBackendOperation(prepare) else {
                return XCTFail("The original prepare must physically exit canceled")
            }
            XCTAssertEqual(registry.phase(of: prepare), .terminal(.canceled))
            XCTAssertFalse(gate.hasWaiter)
        }
    }

    func testStopOwnerJoinCancelsHeldActivationTask() async throws {
        try await checkOwnerJoinCancelsHeldActivation(reason: .stop)
    }

    func testTerminalOwnerJoinCancelsHeldActivationTask() async throws {
        try await checkOwnerJoinCancelsHeldActivation(reason: .terminal)
    }

    func testEndpointReplacementOwnerJoinCancelsHeldActivationTask() async throws {
        try await checkOwnerJoinCancelsHeldActivation(reason: .recovery)
    }

    private func checkOwnerJoinCancelsHeldActivation(reason: OutputTransitionReason) async throws {
        let gate = RegistryHeldActivationCancellationGate()
        let backend = CurrentPlaybackRateGateBackend(consumeActivation: true, activationGate: gate)
        let graph = try OutputGraphFixture(backendObject: backend)
        let registry = graph.registry
        backend.configure(identity: graph.lifecycle.backendIdentity)
        let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(registry.startOutputPrepareOperation(prepare))
        guard case .succeeded = await registry.joinOutputBackendOperation(prepare) else {
            return XCTFail("The real prepare runner must finish before activation")
        }
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(registry.beginOutputActivation(contextNonce: context.contextNonce))
        guard registry.startOutputActivationOperation(activation) else {
            return XCTFail("The original Registry activation runner must start")
        }
        defer { gate.releaseForFailedRED() }
        let entryDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !gate.started, ContinuousClock.now < entryDeadline { await Task.yield() }
        guard gate.started else {
            XCTFail("The original activation must enter its cancellation-aware await")
            gate.releaseForFailedRED()
            _ = await registry.joinOutputBackendOperation(activation)
            return
        }
        let originalInterval = registry.outputResourceContextSnapshot()?.interval
        XCTAssertNotNil(originalInterval)
        let owner: OutputTransitionOwnerTicket?
        do {
            if reason == .recovery {
                owner = try registry.admitOutputQuiescentEndpointHandoff(session: context.sessionIdentity)?.owner
            } else {
                owner = try registry.beginOutputTransition(contextNonce: context.contextNonce,
                    reason: reason, anchorInstant: registry.clock.nowNanoseconds, teardown: true)
            }
        } catch {
            XCTFail("Owner admission failed: \(error)")
            gate.releaseForFailedRED()
            _ = await registry.joinOutputBackendOperation(activation)
            return
        }
        guard let owner else {
            XCTFail("The stronger transition must retain a real cleanup owner")
            gate.releaseForFailedRED()
            _ = await registry.joinOutputBackendOperation(activation)
            return
        }
        XCTAssertEqual(owner.reason, reason)
        XCTAssertEqual(registry.phase(of: activation), .cancelRequested)
        let join = Task { await registry.joinOutputBackendOperations(owner: owner) }
        let cancellationDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !gate.cancellationObserved, ContinuousClock.now < cancellationDeadline { await Task.yield() }
        let canceled = gate.cancellationObserved
        XCTAssertTrue(canceled,
            "The original owner join must physically cancel its revoked activation Task (\(reason))")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner, owner)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.interval, originalInterval,
            "Task cancellation does not manufacture output quiescence")
        XCTAssertEqual(backend.firstPositiveCalls, 0)
        XCTAssertEqual(backend.physicalRate, 0)
        // Failed REDs remain finite, but this release occurs only after the
        // missing-cancellation assertion and cannot count as Task cancellation.
        if !canceled { gate.releaseForFailedRED() }
        let joined = await join.value
        XCTAssertTrue(joined)
        let result = await registry.joinOutputBackendOperation(activation)
        guard case .canceled = result else {
            return XCTFail("The exact original activation must settle canceled, not as a source failure")
        }
        XCTAssertEqual(registry.phase(of: activation), .terminal(.canceled))
        XCTAssertFalse(gate.hasWaiter)
    }

    func testPauseCancelsExactActivationBeforeJoinAndKeepsWorkGroupReusable() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(registry.beginOutputActivation(contextNonce: context.contextNonce))
        XCTAssertTrue(registry.claimStart(activation))
        let interval = try XCTUnwrap(registry.openOutputInterval(activation, itemGeneration: nil))

        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .pause, at: registry.clock.nowNanoseconds))
        XCTAssertEqual(registry.phase(of: activation), .cancelRequested,
            "Pause must revoke its original activation before any caller waits for that runner")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner, owner)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.interval, interval,
            "Cancellation cannot impersonate physical output quiescence")
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let suspension = try claimGraphSuspend(registry, stop)
        XCTAssertFalse(suspension.complete(in: registry, preparedPreserved: true),
            "The original activation must actually finish before suspend may settle")
        XCTAssertTrue(registry.complete(activation))
        XCTAssertTrue(suspension.complete(in: registry, preparedPreserved: true))
        XCTAssertTrue(registry.finishOutputPause(owner: owner))
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.reservation.workGroup,
            context.reservation.workGroup)
        let resumed = try XCTUnwrap(registry.beginOutputActivation(contextNonce: context.contextNonce),
            "Pause must leave the original work group open for a later resume")
        XCTAssertEqual(resumed.group, activation.group)
        XCTAssertNotEqual(resumed, activation)
    }

    func test已消费的同一播放授权允许重复倍率副作用但不重复激活() async throws {
        let fixture = try await CurrentPlaybackRateGateFixture.make()
        let invocation = try XCTUnwrap(fixture.backend.lastActivation)
        let interval = try XCTUnwrap(fixture.graph.registry.outputResourceContextSnapshot()?.interval)
        var adjustments = 0
        XCTAssertTrue(invocation.performCurrentPlaybackRateSideEffect { adjustments += 1 })
        XCTAssertTrue(invocation.performCurrentPlaybackRateSideEffect { adjustments += 1 })
        XCTAssertEqual(adjustments, 2)
        XCTAssertEqual(fixture.backend.firstPositiveCalls, 1)
        XCTAssertFalse(invocation.performPositiveRateSideEffect { adjustments += 100 },
                       "倍率调节不能使首次activation的单次消费能力重新可用")
        XCTAssertEqual(fixture.graph.registry.outputResourceContextSnapshot()?.interval, interval,
                       "调节始终沿用同一潜在出声区间")
    }

    func test未消费首次激活的能力不能用于倍率副作用() async throws {
        let fixture = try await CurrentPlaybackRateGateFixture.make(consumeActivation: false)
        let invocation = try XCTUnwrap(fixture.backend.lastActivation)
        var calls = 0
        XCTAssertTrue(invocation.revalidateCurrentAuthority(), "夹具必须具有当前授权但尚未消费首次激活")
        XCTAssertFalse(invocation.performCurrentPlaybackRateSideEffect { calls += 1 })
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(invocation.performPositiveRateSideEffect { calls += 1 })
        XCTAssertTrue(invocation.performCurrentPlaybackRateSideEffect { calls += 1 })
        XCTAssertEqual(calls, 2, "只在原首次激活能力已成功消费后允许同授权调节")
    }

    func test路由首入口撤权且停止尚未执行时拒绝倍率副作用() async throws {
        let fixture = try await CurrentPlaybackRateGateFixture.make()
        let registry = fixture.graph.registry
        let invocation = try XCTUnwrap(fixture.backend.lastActivation)
        let before = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval)
        guard case .open(let route) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("夹具必须具有真实稳定路由")
        }
        registry.executor.safetyIngress.beginRouteObservation(.init(
            sessionIdentity: route.sessionIdentity, monitorLifecycle: route.monitorLifecycle,
            notificationRevision: route.routeObservationRevision + 1,
            reasonBits: 1, topologyChangeHint: false, outputConfigurationChanged: false,
            observedRoute: route.semanticIdentity))
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertEqual(fixture.backend.physicalRate, 1, "夹具故意尚未执行异步停止，不能以rate0冒充拒绝")
        var calls = 0
        XCTAssertFalse(invocation.performCurrentPlaybackRateSideEffect { calls += 1 })
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.interval, before,
                       "安全撤权本身不能提前关闭仍可能出声的区间")
    }

    func test同生命周期重新授权后旧激活不能调节新时钟() async throws {
        let fixture = try await CurrentPlaybackRateGateFixture.make()
        let registry = fixture.graph.registry
        let prior = try XCTUnwrap(fixture.backend.lastActivation)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(fixture.graph.coordinator.begin(
            contextNonce: context.contextNonce, reason: .pause,
            at: registry.clock.nowNanoseconds, teardown: false))
        let suspend = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertTrue(registry.startOutputSuspendOperation(suspend.task, owner: owner))
        let stopped = await registry.joinOutputBackendOperation(suspend.task)
        guard case .succeeded = stopped else { return XCTFail("真实停止操作必须成功") }
        XCTAssertTrue(registry.finishOutputPause(owner: owner))
        let activation = try XCTUnwrap(registry.beginOutputActivation(contextNonce: context.contextNonce))
        XCTAssertTrue(registry.startOutputActivationOperation(activation))
        let activated = await registry.joinOutputBackendOperation(activation)
        guard case .succeeded = activated else { return XCTFail("新activation必须真实接纳") }
        let current = try XCTUnwrap(fixture.backend.lastActivation)
        XCTAssertEqual(current.activation.outputLifecycleEpoch, prior.activation.outputLifecycleEpoch)
        XCTAssertNotEqual(current.activation, prior.activation)
        var oldCalls = 0
        var currentCalls = 0
        XCTAssertFalse(prior.performCurrentPlaybackRateSideEffect { oldCalls += 1 })
        XCTAssertTrue(current.performCurrentPlaybackRateSideEffect { currentCalls += 1 })
        XCTAssertEqual(oldCalls, 0)
        XCTAssertEqual(currentCalls, 1)
        XCTAssertEqual(fixture.backend.firstPositiveCalls, 2)
    }

    func testFrozenActivationProofPreservesEveryRetiredResourceCombination() throws {
        let fixture = try AudioPhaseFixture(ownsResources: false)
        let phase = fixture.phase.identity
        let task = ControlTaskTicket(group: fixture.group, nonce: 850)
        let independent = PlaybackSessionIdentity(sessionID: 851, requestID: UUID())
        let retired = OutputLifecycleEpoch(backendIdentity: .init(sessionIdentity: independent,
            backendGeneration: 852), outputNonce: 853)
        let retained = RetainedAudioSessionResourceShape(sessionIdentity: phase.sessionIdentity,
            leaseID: 854, monitorLifecycle: 855, contextNonce: 856)
        let backend = PlaybackBackendIdentity(sessionIdentity: independent, backendGeneration: 857)
        let invocation = try AudioSessionActivationInvocationIdentity(allocator: PlaybackIdentityAllocator())
        let shapes: [InterruptionDrainedResourceShape] = [.noResources, .retainedSuccessor(retained),
            .quiescentBackend(backend, retained)]
        for lifecycle in [nil, retired] {
            for shape in shapes {
                // 旧 proof 的 context/epoch/backend 与当前 phase 各自独立，不能投影成当前值。
                let proof = AudioSessionReactivationProof.interruption(.init(sessionIdentity: phase.sessionIdentity,
                    configuredGeneration: 858, interruptionEpoch: 859, contextNonce: 856,
                    retiredOutputLifecycleEpoch: lifecycle, resultingResourceShape: shape, proofNonce: 860))
                let policy = AudioSessionPhasePolicy.activate(purpose: .reactivateConfiguredGeneration(
                    sessionIdentity: phase.sessionIdentity, configurationTransitionIdentity: nil,
                    committedGeneration: 861, reactivationAttempt: .init(reactivationBudgetIdentity: .init(
                        sessionIdentity: phase.sessionIdentity, recoveryLineageIdentity: 862, budgetNonce: 863),
                        reactivationProof: proof, interruptionEpoch: 864,
                        retainedContextNonce: phase.contextNonce, attemptNonce: invocation)),
                    interruptionEpoch: 864, audioAdmissionFenceRevision: 865, invocationIdentity: invocation)
                let command = try OwnedPostIngressControlCommand(controlTaskTicket: task, slot: .audioSessionRecovery,
                    safetySnapshot: .cleanupOwnership, gatePolicy: .audioSession,
                    audioPhaseIdentity: phase, audioPolicy: policy)
                XCTAssertEqual(command.audioPolicy, policy)
            }
        }
        let acquisition = AcquisitionConfiguredLeaseOwnershipProof(acquisitionTicket: task,
            sessionIdentity: independent, leaseID: 866, contextNonce: 867, ownershipNonce: 868)
        let policy = AudioSessionPhasePolicy.activate(purpose: .activateAcquiredConfiguredGeneration(
            sessionIdentity: phase.sessionIdentity, committedGeneration: 869, acquisitionOwnershipProof: acquisition),
            interruptionEpoch: 870, audioAdmissionFenceRevision: 871, invocationIdentity: invocation)
        let command = try OwnedPostIngressControlCommand(controlTaskTicket: task, slot: .audioSessionRecovery,
            safetySnapshot: .cleanupOwnership, gatePolicy: .audioSession, audioPhaseIdentity: phase, audioPolicy: policy)
        XCTAssertEqual(command.audioPolicy, policy, "独立 acquisition 原票必须完整往返")
    }

    func testFrozenReactivationRejectsOnlyDeletedDuplicatesBeforeInstallingRecord() throws {
        let fixture = try AudioPhaseFixture(ownsResources: false)
        let phase = fixture.phase.identity
        let invocationAllocator = PlaybackIdentityAllocator()
        let invocation = try AudioSessionActivationInvocationIdentity(allocator: invocationAllocator)
        let foreignInvocation = try AudioSessionActivationInvocationIdentity(allocator: PlaybackIdentityAllocator())
        let laterInvocation = try AudioSessionActivationInvocationIdentity(allocator: invocationAllocator)
        let session = phase.sessionIdentity
        let wrongSessions = [PlaybackSessionIdentity(sessionID: session.sessionID + 1, requestID: session.requestID),
                             PlaybackSessionIdentity(sessionID: session.sessionID, requestID: UUID())]
        let proof = AudioSessionReactivationProof.interruption(.init(sessionIdentity: session,
            configuredGeneration: 801, interruptionEpoch: 802, contextNonce: phase.contextNonce,
            retiredOutputLifecycleEpoch: nil, resultingResourceShape: .noResources, proofNonce: 803))
        func policy(purposeSession: PlaybackSessionIdentity, budgetSession: PlaybackSessionIdentity,
                    context: UInt64, epoch: UInt64, attemptInvocation: AudioSessionActivationInvocationIdentity,
                    proof: AudioSessionReactivationProof) -> AudioSessionPhasePolicy {
            .activate(purpose: .reactivateConfiguredGeneration(sessionIdentity: purposeSession,
                configurationTransitionIdentity: nil, committedGeneration: 801,
                reactivationAttempt: .init(reactivationBudgetIdentity: .init(sessionIdentity: budgetSession,
                    recoveryLineageIdentity: 804, budgetNonce: 805), reactivationProof: proof,
                    interruptionEpoch: epoch, retainedContextNonce: context, attemptNonce: attemptInvocation)),
                interruptionEpoch: 806, audioAdmissionFenceRevision: 807, invocationIdentity: invocation)
        }
        let valid = policy(purposeSession: session, budgetSession: session, context: phase.contextNonce,
            epoch: 806, attemptInvocation: invocation, proof: proof)
        var invalid: [AudioSessionPhasePolicy] = []
        for wrong in wrongSessions {
            invalid.append(policy(purposeSession: wrong, budgetSession: wrong, context: phase.contextNonce,
                epoch: 806, attemptInvocation: invocation, proof: proof))
            invalid.append(policy(purposeSession: session, budgetSession: wrong, context: phase.contextNonce,
                epoch: 806, attemptInvocation: invocation, proof: proof))
        }
        invalid.append(policy(purposeSession: session, budgetSession: session, context: phase.contextNonce + 1,
            epoch: 806, attemptInvocation: invocation, proof: proof))
        invalid.append(policy(purposeSession: session, budgetSession: session, context: phase.contextNonce,
            epoch: 802, attemptInvocation: invocation, proof: proof))
        for wrong in [foreignInvocation, laterInvocation] {
            invalid.append(policy(purposeSession: session, budgetSession: session, context: phase.contextNonce,
                epoch: 806, attemptInvocation: wrong, proof: proof))
        }
        let before = fixture.registry.occupancy
        for (index, value) in invalid.enumerated() {
            XCTAssertThrowsError(try OwnedPostIngressControlCommand(
                controlTaskTicket: .init(group: fixture.group, nonce: 808), slot: .audioSessionRecovery,
                safetySnapshot: .cleanupOwnership, gatePolicy: .audioSession,
                audioPhaseIdentity: phase, audioPolicy: value), "私有冻结变异 \(index)")
            XCTAssertThrowsError(try fixture.registry.enqueueAudioSession(group: fixture.group,
                identity: phase, policy: value), "冗余字段变异 \(index) 必须在安装槽前拒绝") { error in
                XCTAssertEqual(error as? ControlTaskRegistry.Failure, .invalidGroup,
                    "不能让前一个错误占槽产生的 slotOccupied 冒充自洽性拒绝")
            }
            XCTAssertEqual(fixture.registry.occupancy.safetySlots, before.safetySlots)
        }
        let task = ControlTaskTicket(group: fixture.group, nonce: 808)
        var command = try OwnedPostIngressControlCommand(controlTaskTicket: task, slot: .audioSessionRecovery,
            safetySnapshot: .cleanupOwnership, gatePolicy: .audioSession, audioPhaseIdentity: phase, audioPolicy: valid)
        XCTAssertEqual(command.audioPolicy, valid, "原旧 drain epoch 802 不得被 attempt 的 806 覆盖")
        let call = AudioSessionCallIdentity(record: task, phaseIdentity: phase)
        command.activationOutcome = .returnedSuccess(call)
        XCTAssertEqual(command.audioPolicy, valid)
        XCTAssertEqual(command.activationOutcome, .returnedSuccess(call))
        let root = MediaServicesResetRootIdentity(resetTicket: 809, mediaServicesEpoch: 810)
        let resetProof = AudioSessionReactivationProof.resetPostConfiguration(.init(
            incarnationIdentity: .init(root: root, incarnationNonce: 811, sessionIdentity: session),
            resetDrainProofIdentity: .init(root: root, proofNonce: 812), retainedContextNonce: phase.contextNonce,
            leaseID: phase.leaseID, committedGeneration: 801, postConfigurationStageIdentity: 813, proofNonce: 814))
        let resetPolicy = policy(purposeSession: session, budgetSession: session, context: phase.contextNonce,
            epoch: 806, attemptInvocation: invocation, proof: resetProof)
        let resetCommand = try OwnedPostIngressControlCommand(controlTaskTicket: task, slot: .audioSessionRecovery,
            safetySnapshot: .cleanupOwnership, gatePolicy: .audioSession, audioPhaseIdentity: phase, audioPolicy: resetPolicy)
        XCTAssertEqual(resetCommand.audioPolicy, resetPolicy, "私有冻结不替代后续 transition/currentness 授权")
    }

    func testFrozenResourceRejectsMalformedDuplicatesWithoutReplacingOriginalOwnership() throws {
        final class Resource: OwnedPlaybackResource {}
        let object = Resource()
        let session = PlaybackSessionIdentity(sessionID: 820, requestID: UUID())
        let other = PlaybackSessionIdentity(sessionID: 821, requestID: session.requestID)
        let resource = ControlResourceIdentity.context(session: session, nonce: 822)
        let group = ControlTaskGroupTicket(resourceIdentity: resource,
            ownerTicket: .init(resourceIdentity: resource, nonce: 823), nonce: 824)
        let task = ControlTaskTicket(group: group, nonce: 825)
        let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 826)
        let independentBackend = PlaybackBackendIdentity(sessionIdentity: other, backendGeneration: 827)
        let lifecycle = OutputLifecycleEpoch(backendIdentity: .init(sessionIdentity: other,
            backendGeneration: 848), outputNonce: 828)
        let monitor = OwnedRouteMonitorResource(sessionIdentity: session, lifecycle: 829, object: object)
        func ownership(_ payload: OutputOwnedResourcePayload) -> OutputResourceOwnership {
            .init(reservation: .init(ownerGroup: group, workGroup: group, nonce: 830), contextNonce: 831,
                mediaServicesEpoch: 832, interruptionEpoch: 833, audioAdmissionFenceRevision: 834, payload: payload)
        }
        let original = ownership(.monitor(monitor))
        var command = try OwnedPostIngressControlCommand(controlTaskTicket: task, slot: .leaseRelease,
            safetySnapshot: .cleanupOwnership, gatePolicy: .safetyBypass)
        try command.installOwnedResult(original)
        func assertRejected(_ payload: OutputOwnedResourcePayload, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try command.installOwnedResult(ownership(payload)), file: file, line: line)
            guard case .monitor(let restored) = command.ownedResult?.payload else {
                return XCTFail("失败安装覆盖了原 monitor 所有权", file: file, line: line)
            }
            XCTAssertTrue(restored.object === object, file: file, line: line)
        }
        for wrongMonitor in [nil, OwnedRouteMonitorResource(sessionIdentity: other, lifecycle: 829, object: object),
            OwnedRouteMonitorResource(sessionIdentity: .init(sessionID: session.sessionID, requestID: UUID()), lifecycle: 829, object: object)] {
            let lease = OwnedAudioSessionLeaseResources(leaseID: 835, object: object, monitor: wrongMonitor,
                deactivation: .invalidatedByMediaServicesReset(mediaServicesEpoch: 832))
            assertRejected(.backend(.init(identity: backend, object: object, lifecycle: nil, lease: lease)))
        }
        let lease = OwnedAudioSessionLeaseResources(leaseID: 835, object: object, monitor: monitor,
            deactivation: .invalidatedByMediaServicesReset(mediaServicesEpoch: 832))
        assertRejected(.backend(.init(identity: backend, object: object, lifecycle: lifecycle, lease: lease)))
        assertRejected(.backend(.init(identity: backend, object: object,
            lifecycle: .init(backendIdentity: .init(sessionIdentity: session, backendGeneration: 849),
                outputNonce: 828), lease: lease)))
        let oldResource = ControlResourceIdentity.context(session: other, nonce: 836)
        let oldGroup = ControlTaskGroupTicket(resourceIdentity: oldResource,
            ownerTicket: .init(resourceIdentity: oldResource, nonce: 837), nonce: 838)
        for badGroup in [ControlTaskGroupTicket(resourceIdentity: resource, ownerTicket: oldGroup.ownerTicket, nonce: 838),
                         ControlTaskGroupTicket(resourceIdentity: oldResource, ownerTicket: group.ownerTicket, nonce: 838)] {
            let proof = AcquisitionConfiguredLeaseOwnershipProof(acquisitionTicket: .init(group: badGroup, nonce: 839),
                sessionIdentity: other, leaseID: 840, contextNonce: 841, ownershipNonce: 842)
            assertRejected(.lease(.init(leaseID: 835, object: object, monitor: monitor,
                deactivation: .confirmedInactive(.reservation(proof)))))
        }
        let oldProof = AcquisitionConfiguredLeaseOwnershipProof(acquisitionTicket: .init(group: oldGroup, nonce: 839),
            sessionIdentity: other, leaseID: 840, contextNonce: 841, ownershipNonce: 842)
        var legal: [AudioSessionDeactivationDisposition] = [.confirmedInactive(.reservation(oldProof))]
        for retired in [nil, lifecycle] {
            for shape in [InterruptionDrainedResourceShape.retainedSuccessor(.init(sessionIdentity: session,
                    leaseID: 835, monitorLifecycle: 829, contextNonce: 843)),
                .quiescentBackend(independentBackend, .init(sessionIdentity: session,
                    leaseID: 835, monitorLifecycle: 829, contextNonce: 843))] {
                let proof = InterruptionDrainProof(sessionIdentity: session, configuredGeneration: 844,
                    interruptionEpoch: 845, contextNonce: 843, retiredOutputLifecycleEpoch: retired,
                    resultingResourceShape: shape, proofNonce: 846)
                legal.append(.confirmedInactive(.interruption(proof)))
                for (wrongSession, wrongContext) in [(other, UInt64(843)),
                    (.init(sessionID: session.sessionID, requestID: UUID()), UInt64(843)), (session, UInt64(847))] {
                    let retained = RetainedAudioSessionResourceShape(sessionIdentity: wrongSession,
                        leaseID: 835, monitorLifecycle: 829, contextNonce: wrongContext)
                    let wrongShape: InterruptionDrainedResourceShape
                    if case .quiescentBackend = shape { wrongShape = .quiescentBackend(independentBackend, retained) }
                    else { wrongShape = .retainedSuccessor(retained) }
                    let wrong = InterruptionDrainProof(sessionIdentity: session, configuredGeneration: 844,
                        interruptionEpoch: 845, contextNonce: 843, retiredOutputLifecycleEpoch: retired,
                        resultingResourceShape: wrongShape, proofNonce: 846)
                    assertRejected(.lease(.init(leaseID: 835, object: object, monitor: monitor,
                        deactivation: .confirmedInactive(.interruption(wrong)))))
                }
            }
        }
        for disposition in legal {
            try command.installOwnedResult(ownership(.lease(.init(leaseID: 835, object: object,
                monitor: monitor, deactivation: disposition))))
            XCTAssertEqual(command.ownedResult?.payload.lease?.deactivation, disposition,
                "独立旧 acquisition 票、旧 proof epoch、独立 backend/lifecycle 不得借当前票改写")
        }
    }

    func testFrozenAudioPayloadRejectsForeignOwnerAndReplaysExactPhase() throws {
        let session = PlaybackSessionIdentity(sessionID: 600, requestID: UUID())
        let resource = ControlResourceIdentity.context(session: session, nonce: 601)
        let owner = ControlTaskOwnerTicket(resourceIdentity: resource, nonce: 602)
        let group = ControlTaskGroupTicket(resourceIdentity: resource, ownerTicket: owner, nonce: 603)
        let task = ControlTaskTicket(group: group, nonce: 604)
        let phase = AudioSessionPhaseIdentity(owner: owner, sessionIdentity: session,
            leaseID: 605, contextNonce: 606, mediaServicesEpoch: 607, phaseNonce: 608)
        let policy = AudioSessionPhasePolicy.configureAcquisition(acquisitionTicket: task,
            ownershipNonce: 609, configurationAttemptNonce: 610, step: .multichannelCapability)
        var command = try OwnedPostIngressControlCommand(controlTaskTicket: task,
            slot: .audioSessionRecovery, safetySnapshot: .cleanupOwnership,
            gatePolicy: .audioSession, audioPhaseIdentity: phase, audioPolicy: policy)
        XCTAssertEqual(command.audioPhaseIdentity, phase)
        XCTAssertEqual(command.audioPolicy, policy)
        let exactCall = AudioSessionCallIdentity(record: task, phaseIdentity: phase)
        command.activationOutcome = .returnedSuccess(exactCall)
        XCTAssertEqual(command.activationOutcome, .returnedSuccess(exactCall))
        let foreign = AudioSessionPhaseIdentity(owner: .init(resourceIdentity: resource, nonce: 999),
            sessionIdentity: session, leaseID: 605, contextNonce: 606,
            mediaServicesEpoch: 607, phaseNonce: 608)
        XCTAssertThrowsError(try OwnedPostIngressControlCommand(controlTaskTicket: task,
            slot: .audioSessionRecovery, safetySnapshot: .cleanupOwnership,
            gatePolicy: .audioSession, audioPhaseIdentity: foreign, audioPolicy: policy))
        command.activationOutcome = .returnedSuccess(.init(record: task, phaseIdentity: foreign))
        XCTAssertEqual(command.activationOutcome, .returnedSuccess(exactCall),
                       "错票结果不得归一化，也不得覆盖原终态")
    }

    func testFrozenResourceAndDeactivationPreserveEveryDispositionAndRejectWrongTickets() throws {
        final class Resource: OwnedPlaybackResource {}
        let object = Resource()
        let monitorObject = Resource()
        let session = PlaybackSessionIdentity(sessionID: 700, requestID: UUID())
        let ownerResource = ControlResourceIdentity.context(session: session, nonce: 701)
        let workResource = ControlResourceIdentity.context(session: session, nonce: 702)
        let owner = ControlTaskGroupTicket(resourceIdentity: ownerResource,
            ownerTicket: .init(resourceIdentity: ownerResource, nonce: 703), nonce: 704)
        let work = ControlTaskGroupTicket(resourceIdentity: workResource,
            ownerTicket: .init(resourceIdentity: workResource, nonce: 705), nonce: 706)
        let reservation = CleanupReservationTicket(ownerGroup: owner, workGroup: work, nonce: 707)
        let task = ControlTaskTicket(group: work, nonce: 708)
        let oldPhase = AudioSessionPhaseIdentity(owner: work.ownerTicket, sessionIdentity: session,
            leaseID: 702, contextNonce: 709, mediaServicesEpoch: 710, phaseNonce: 711)
        let oldCall = AudioSessionCallIdentity(record: task, phaseIdentity: oldPhase)
        let failure = AudioSessionFixedFailure(domain: .osStatus, code: -712,
            diagnostic: .init(typeName: "AudioSession.TestFailure", code: "-712", message: "原始音频异常说明"))
        let proof = AcquisitionConfiguredLeaseOwnershipProof(acquisitionTicket: task,
            sessionIdentity: session, leaseID: 702, contextNonce: 709, ownershipNonce: 713)
        let interruption = InterruptionDrainProof(sessionIdentity: session, configuredGeneration: 714,
            interruptionEpoch: 715, contextNonce: 709, retiredOutputLifecycleEpoch: nil,
            resultingResourceShape: .noResources, proofNonce: 716)
        let receipt = ActiveSessionReceipt(leaseID: 702, configurationGeneration: 717,
            interruptionEpoch: 715, activationNonce: 718)
        let dispositions: [AudioSessionDeactivationDisposition] = [
            .confirmedInactive(.reservation(proof)),
            .confirmedInactive(.activationNotInvoked(.init(callIdentity: oldCall))),
            .confirmedInactive(.activationReturnedFailure(oldCall, failure)),
            .confirmedInactive(.interruption(interruption)), .awaitingActivationOutcome(oldCall),
            .requiresDeactivate(.activeReceipt(receipt, oldPhase)),
            .requiresDeactivate(.returnedSuccess(oldCall)), .deactivationInFlight(oldCall),
            .invalidatedByMediaServicesReset(mediaServicesEpoch: 719),
            .deactivationSettled(oldCall, .succeeded), .deactivationSettled(oldCall, .failed(failure))
        ]
        let monitor = OwnedRouteMonitorResource(sessionIdentity: session, lifecycle: 720, object: monitorObject)
        let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 721)
        let lifecycle = OutputLifecycleEpoch(backendIdentity: backend, outputNonce: 722)
        for disposition in dispositions {
            let lease = OwnedAudioSessionLeaseResources(leaseID: 702, object: object,
                monitor: monitor, deactivation: disposition)
            for payload in [OutputOwnedResourcePayload.lease(lease),
                            .backend(.init(identity: backend, object: object, lifecycle: lifecycle, lease: lease)),
                            .backend(.init(identity: backend, object: object, lifecycle: nil, lease: lease)),
                            .monitor(monitor)] {
                let ownership = OutputResourceOwnership(reservation: reservation, contextNonce: 709,
                    mediaServicesEpoch: 710, interruptionEpoch: 715, audioAdmissionFenceRevision: 723,
                    payload: payload)
                var command = try OwnedPostIngressControlCommand(controlTaskTicket: task,
                    slot: .leaseRelease, safetySnapshot: .cleanupOwnership, gatePolicy: .safetyBypass)
                try command.installOwnedResult(ownership)
                let restored = try XCTUnwrap(command.ownedResult)
                XCTAssertEqual(restored.reservation, reservation)
                XCTAssertEqual(restored.contextNonce, 709)
                XCTAssertEqual(restored.mediaServicesEpoch, 710)
                XCTAssertEqual(restored.interruptionEpoch, 715)
                XCTAssertEqual(restored.audioAdmissionFenceRevision, 723)
                XCTAssertEqual(restored.payload.lease?.deactivation, payload.lease?.deactivation)
                XCTAssertEqual(restored.payload.lease?.leaseID, payload.lease?.leaseID)
                XCTAssertEqual(restored.payload.monitorSessionIdentity, session)
                if let restoredLease = restored.payload.lease {
                    XCTAssertTrue(restoredLease.object === object)
                    XCTAssertTrue(restoredLease.monitor?.object === monitorObject)
                    XCTAssertEqual(restoredLease.monitor?.lifecycle, 720)
                }
                if case .backend(let original) = payload {
                    guard case .backend(let result) = restored.payload else { return XCTFail("backend shape 丢失") }
                    XCTAssertEqual(result.identity, original.identity)
                    XCTAssertEqual(result.lifecycle, original.lifecycle)
                    XCTAssertTrue(result.object === original.object)
                }
                var wrong = ownership
                wrong.reservation = .init(ownerGroup: owner, workGroup: owner, nonce: 707)
                XCTAssertThrowsError(try command.installOwnedResult(wrong))
                XCTAssertEqual(command.ownedResult?.reservation, reservation)
                let inconsistent = ControlTaskGroupTicket(resourceIdentity: workResource,
                    ownerTicket: owner.ownerTicket, nonce: owner.nonce)
                wrong.reservation = .init(ownerGroup: inconsistent, workGroup: work, nonce: 707)
                XCTAssertThrowsError(try command.installOwnedResult(wrong))
                XCTAssertEqual(command.ownedResult?.reservation, reservation)
            }
        }
        let deactivationTask = ControlTaskTicket(group: owner, nonce: 724)
        let deactivationPhase = AudioSessionPhaseIdentity(owner: owner.ownerTicket, sessionIdentity: session,
            leaseID: 702, contextNonce: 709, mediaServicesEpoch: 710, phaseNonce: 725)
        for source in [AudioSessionActiveAuthority.activeReceipt(receipt, oldPhase), .returnedSuccess(oldCall)] {
            let request = try XCTUnwrap(AudioSessionCleanupDeactivationRequest(reservation: reservation,
                contextNonce: 709, leaseID: 702, source: source,
                call: .init(record: deactivationTask, phaseIdentity: deactivationPhase)))
            var command = try OwnedPostIngressControlCommand(controlTaskTicket: deactivationTask,
                slot: .audioSessionRecovery, safetySnapshot: .cleanupOwnership, gatePolicy: .safetyBypass)
            try command.installDeactivation(request)
            XCTAssertEqual(command.deactivationRequest, request)
            command.completeDeactivation(.failed(failure))
            XCTAssertEqual(command.deactivationRequest, request)
            XCTAssertEqual(command.deactivationOutcome, .failed(failure))
            let wrong = try XCTUnwrap(AudioSessionCleanupDeactivationRequest(reservation: reservation,
                contextNonce: 709, leaseID: 702, source: source,
                call: .init(record: .init(group: owner, nonce: 999), phaseIdentity: deactivationPhase)))
            XCTAssertThrowsError(try command.installDeactivation(wrong))
            XCTAssertEqual(command.deactivationRequest, request)
            XCTAssertEqual(command.deactivationOutcome, .failed(failure))
        }
    }

    func testConsistentForgedResetProofCannotAuthorizeWithOrWithoutOwnedResources() throws {
        for ownsResources in [false, true] {
            let fixture = try AudioPhaseFixture(ownsResources: ownsResources)
            let phase = try fixture.unregisteredResetPhase()
            XCTAssertTrue(phase.hasConsistentResetReferences)
            XCTAssertNil(fixture.registry.registeredAudioSessionPhase(), "自洽外来phase没有生产发行入口")
            let task = try fixture.registry.enqueueAudioSession(group: fixture.group, identity: phase.identity, policy: phase.policy)
            XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(task, lane: fixture.lane)), .rejected, "root、incarnation和policy自洽仍不能代替真实旧资源drain")
        }
    }

    func testAudioSessionRecoveryUsesSafetyReserveWhenOrdinaryPoolIsFull() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        while fixture.registry.occupancy.ordinarySlots < 16 {
            let group = try fixture.registry.createGroup(resource: .context(session: phase.identity.sessionIdentity,
                nonce: UInt64(fixture.registry.occupancy.ordinarySlots + 100)))
            _ = try fixture.registry.enqueue(group: group, slot: .accounting, policy: .routeNeutral)
        }
        let command = fixture.ticket
        XCTAssertEqual(fixture.registry.occupancy.ordinarySlots, 16)
        XCTAssertEqual(fixture.registry.occupancy.safetySlots, 1)
        guard case .claimed(let request) = fixture.registry.executor.performAudioSessionCall(.claim(command, lane: fixture.lane))
        else { return XCTFail("真实queued票必须取得唯一lane请求") }
        XCTAssertEqual(request.permit.operation, .longFormCategory)
        let returned = AudioSessionBlockingCallReturned(permit: request.permit, result: .configuration(.categorySucceeded))
        guard case .completed(let completion, _, _, _) = fixture.registry.executor.performAudioSessionCall(.complete(returned, lane: fixture.lane))
        else { return XCTFail("准确SDK返回必须同CAS结清并交付后继") }
        let next = try XCTUnwrap(completion.followUp)
        XCTAssertNotEqual(next, command)
        XCTAssertEqual(fixture.registry.phase(of: next), .queued)
        XCTAssertNil(fixture.registry.phase(of: command), "原record在真实结果处理后退休，不能再领取旧结果")
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(returned, lane: fixture.lane)), .rejected)
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase()?.configurationProgress,
            .awaitingMultichannel(actualPolicy: .longFormAudio, preferredFailure: nil))
    }

    func testFullSafetyPoolRejectsAudioSessionBeforeInvocationWithoutDuplicateRecord() throws {
        let fixture = try AudioPhaseFixture(ownsResources: false)
        for _ in 0..<16 {
            let group = try fixture.registry.createGroup(resource: .context(session: fixture.phase.identity.sessionIdentity,
                nonce: try fixture.allocator.next(in: .nonce)))
            _ = try fixture.registry.enqueue(group: group, slot: .suspend, policy: .safetyBypass)
        }
        let calls = ExternalControlCallSpy()
        for _ in 0..<2 {
            do {
                let command = try fixture.registry.enqueueAudioSession(group: fixture.group,
                    identity: fixture.phase.identity, policy: fixture.phase.policy)
                if case .claimed = fixture.registry.executor.performAudioSessionCall(.claim(command, lane: fixture.lane)) {
                    calls.invoke(onControlExecutor: fixture.registry.executor.isIsolated)
                }
                XCTFail("安全池满时不得登记或执行AudioSession调用")
            } catch ControlTaskRegistry.Failure.capacity {
                // 拒绝发生在登记及SDK副作用之前。
            }
        }
        XCTAssertEqual(calls.count, 0)
        XCTAssertEqual(fixture.registry.occupancy.safetySlots + fixture.registry.occupancy.reservedSafetySlots, 16)
        XCTAssertNil(fixture.registry.registeredAudioSessionPhase(), "纯容量拒绝不能安装外来phase或启动SDK")
    }

    func testActivationRejectsForeignIssuerAndNewInvocationAttachedToOldAttempt() throws {
        for foreignIssuer in [false, true] {
            let fixture = try ActualAudioActivationFixture(kind: foreignIssuer ? 0 : 2)
            var phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            guard case .activate(let purpose, let epoch, let fence, _) = phase.policy else { return XCTFail("缺少激活事务") }
            let invalid = try AudioSessionActivationInvocationIdentity(allocator: foreignIssuer ? PlaybackIdentityAllocator() : fixture.allocator)
            phase.policy = .activate(purpose: purpose, interruptionEpoch: epoch,
                audioAdmissionFenceRevision: fence, invocationIdentity: invalid)
            XCTAssertTrue(fixture.registry.requestCancel(fixture.ticket))
            XCTAssertTrue(fixture.registry.transferActivationDisposition(fixture.ticket))
            XCTAssertThrowsError(try fixture.registry.enqueueAudioSession(group: fixture.ticket.group, identity: phase.identity, policy: phase.policy))
            if !foreignIssuer { XCTAssertFalse(phase.hasConsistentActivationProofReferences, "新invocation不能附着旧attempt") }
            guard case .retired(let followUp) = try fixture.registry.retireOutputControlRecord(fixture.ticket) else { return XCTFail("准确原not-invoked应可退休") }
            if let followUp {
                let completion = try graphAudioCall(fixture.registry, lane: fixture.lane, followUp, .activation(nil))
                XCTAssertEqual(completion.disposition, .accepted)
                XCTAssertNil(fixture.registry.phase(of: followUp))
                XCTAssertEqual(fixture.registry.phase(of: try XCTUnwrap(completion.followUp)), .queued)
            }
            if foreignIssuer {
                let ticket = try fixture.registry.enqueueAudioSession(group: fixture.ticket.group, identity: phase.identity, policy: phase.policy)
                XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(ticket, lane: fixture.lane)), .rejected)
                XCTAssertEqual(fixture.registry.phase(of: ticket), .terminal(.canceled))
            } else {
                let before = fixture.registry.occupancy.safetySlots
                XCTAssertThrowsError(try fixture.registry.enqueueAudioSession(group: fixture.ticket.group,
                    identity: phase.identity, policy: phase.policy)) { error in
                    XCTAssertEqual(error as? ControlTaskRegistry.Failure, .invalidGroup)
                }
                XCTAssertEqual(fixture.registry.occupancy.safetySlots, before,
                    "旧 attempt 与新 invocation 的重复字段不自洽，现在于私有冻结前拒绝")
            }
        }
    }

    func testRetiredExactActivationPermitCompletionCannotReplay() throws {
        let fixture = try ActualAudioActivationFixture(kind: 2)
        let first = fixture.ticket
        let firstRequest = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, first)
        let result: AudioSessionBlockingCallResult = .activation(nil)
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane,
            firstRequest, result)
        XCTAssertEqual(completion.disposition, .accepted)
        XCTAssertNil(fixture.registry.phase(of: first), "原物理结果和责任已在组合CAS消费并退休")
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(
            permit: firstRequest.permit, result: result), lane: fixture.lane)), .rejected,
            "旧permit的真实completion replay不能复活已退休调用")
    }

    func testActivationTransactionCannotBeClaimedAgainAfterSuccessOrFailure() throws {
        for (kind, succeeded) in [(0, false), (0, true), (1, false), (1, true), (2, false), (2, true)] {
            let fixture = try ActualAudioActivationFixture(kind: kind)
            let first = fixture.ticket
            let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, first)
            XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(first, lane: fixture.lane)), .rejected)
            let result: AudioSessionBlockingCallResult = .activation(succeeded ? nil : .init(domain: .audioSession, code: -1))
            let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, result)
            XCTAssertEqual(completion.disposition, succeeded ? .accepted : .settled)
            XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: request.permit,
                result: result), lane: fixture.lane)), .rejected, "准确结果只能由同CAS消费一次")
            XCTAssertFalse(fixture.registry.claimCompletedResult(first))
            XCTAssertNil(fixture.registry.phase(of: first))
            XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(first, lane: fixture.lane)), .rejected, "原ticket退休后不能重放")
            if let followUp = completion.followUp {
                XCTAssertNotEqual(followUp, first)
                if succeeded && kind != 0 {
                    XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(
                        .claim(followUp, lane: fixture.lane, family: .audio)), .rejected,
                        "成功后的准确sampler后继不能被audio入口领取")
                    XCTAssertEqual(fixture.registry.phase(of: followUp), .queued,
                        "错family拒绝不得消耗准确后继")
                    let next = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, followUp, family: .sampler)
                    XCTAssertEqual(next.permit.operation, .currentRoute)
                } else {
                    let next = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, followUp, family: .audio)
                    XCTAssertEqual(next.permit.operation, .activate)
                }
            } else if fixture.registry.outputResourceContextSnapshot()?.disposition == .releaseAfterTeardown {
                XCTAssertThrowsError(try fixture.registry.enqueueAudioSession(group: first.group,
                    identity: phase.identity, policy: phase.policy), "terminal清理已封存原group，不能重排旧invocation")
            } else {
                let duplicate = try fixture.registry.enqueueAudioSession(group: first.group, identity: phase.identity, policy: phase.policy)
                XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(duplicate, lane: fixture.lane)), .rejected, "重新排队旧invocation仍不得调用SDK")
            }
        }
    }

    func testNewReactivationAttemptAfterInterruptionCanClaimAndCommitOriginalRecord() throws {
        let fixture = try ActualAudioActivationFixture(kind: 2)
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let first = fixture.ticket
        let firstRequest = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, first)
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane,
            firstRequest, .activation(nil)).disposition, .accepted)
        XCTAssertNil(fixture.registry.phase(of: first))
        fixture.registry.executor.sync {
            fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        }
        let next = try XCTUnwrap(fixture.registry.beginOutputReactivation(contextNonce: phase.identity.contextNonce,
            mandatorySuffix: 1_000_000_000))
        let nextPhase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        XCTAssertNotEqual(nextPhase.policy, phase.policy, "新的实际epoch/attempt必须不同，不能人工重签proof")
        XCTAssertEqual(nextPhase.reactivationBudget?.identity, phase.reactivationBudget?.identity)
        let nextRequest = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, next)
        XCTAssertFalse(fixture.registry.claimCompletedResult(first))
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane, nextRequest, .activation(nil)).disposition, .accepted)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: nextRequest.permit,
            result: .activation(nil)), lane: fixture.lane)), .rejected)
        XCTAssertFalse(fixture.registry.claimCompletedResult(next))
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: firstRequest.permit,
            result: .activation(nil)), lane: fixture.lane)), .rejected,
            "真实下一attempt退休后，第一attempt的旧permit仍须被ABA oracle拒绝")
    }

    func testResetPostConfigurationRequiresPresentAndMatchingPreRouteBinding() throws {
        for mismatch in 0..<3 {
            let fixture = try ActualAudioActivationFixture(kind: 2)
            var phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            let old = try XCTUnwrap(phase.resetBinding)
            phase.resetBinding = mismatch == 0 ? nil : .init(rootIdentity: old.rootIdentity,
                ticketIdentity: .init(lineageIdentity: 999,
                    sessionIdentity: phase.identity.sessionIdentity, parentOperationTicketIdentity: phase.parent,
                    nonce: 999), bindingNonce: old.bindingNonce)
            if mismatch == 2 {
                phase.resetBinding = .init(rootIdentity: .init(resetTicket: try fixture.allocator.next(in: .resetRoot),
                    mediaServicesEpoch: old.rootIdentity.mediaServicesEpoch), ticketIdentity: old.ticketIdentity,
                    bindingNonce: old.bindingNonce)
            }
            XCTAssertFalse(phase.hasConsistentResetReferences)
            XCTAssertFalse(phase.hasConsistentActivationProofReferences)
            _ = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, fixture.ticket)
        }
    }

    func testAllActivationPurposesAcceptConsistentFalseMultichannelCapability() throws {
        for (capabilityMatches, kind) in [(false, 0), (false, 1), (false, 2), (true, 0), (true, 1), (true, 2)] {
            let fixture = try ActualAudioActivationFixture(kind: kind, capability: false)
            var phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            XCTAssertEqual(phase.configurationProgress, .complete(actualPolicy: .longFormAudio, preferredFailure: nil, multichannel: false))
            if kind != 1, let receipt = phase.processReceipt {
                phase.processReceipt = .init(identity: receipt.identity, actualPolicy: receipt.actualPolicy,
                    preferredFailureReason: receipt.preferredFailureReason, multichannelCapability: !capabilityMatches,
                    planDigest: receipt.planDigest, attemptLineage: receipt.attemptLineage)
            }
            if kind == 1, let receipt = phase.inactiveReceipt {
                phase.inactiveReceipt = .init(identity: receipt.identity, actualPolicy: receipt.actualPolicy,
                    preferredFailureReason: receipt.preferredFailureReason, planDigest: receipt.planDigest,
                    attemptLineage: receipt.attemptLineage, multichannelCapability: !capabilityMatches)
            }
            XCTAssertEqual(phase.hasConsistentActivationConfiguration, capabilityMatches, "purpose \(kind)")
            if capabilityMatches {
                let ticket = fixture.ticket
                let completion = try graphAudioCall(fixture.registry, lane: fixture.lane, ticket, .activation(nil))
                XCTAssertEqual(completion.disposition, .accepted, "实际capability(false)必须能激活")
                XCTAssertNil(fixture.registry.phase(of: ticket))
                if kind == 0 { XCTAssertNil(completion.followUp) }
                else { XCTAssertEqual(fixture.registry.phase(of: try XCTUnwrap(completion.followUp)), .queued) }
            }
        }
    }

    func testCanceledRunningConfigurationCannotInvokeStepAgain() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let first = fixture.ticket
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, first)
        XCTAssertTrue(fixture.registry.requestCancel(first))
        XCTAssertFalse(fixture.registry.complete(first), "SDK仍在途；通用complete不能把cancelRequested配置提前变成terminal")
        XCTAssertEqual(fixture.registry.phase(of: first), .cancelRequested)
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(first), .rejected)
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request,
            .configuration(.categorySucceeded)).disposition, .settled)
        XCTAssertNil(fixture.registry.phase(of: first))
        let retry = try fixture.registry.enqueueAudioSession(group: first.group, identity: phase.identity, policy: phase.policy)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(retry, lane: fixture.lane)), .rejected)
    }

    func testCoalescedBeganEndedInvalidatesRegisteredReactivationProof() throws {
        let fixture = try ActualAudioActivationFixture(kind: 2)
        XCTAssertNotNil(fixture.registry.registeredAudioSessionPhase()?.currentReactivationProof)
        fixture.registry.executor.sync {
            fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
            _ = fixture.registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in }
            XCTAssertNil(fixture.registry.registeredAudioSessionPhase()?.currentReactivationProof)
        }
    }

    func testResetCommitAndPostConfigurationActivationUseExactReceiptAndProof() throws {
        for postConfiguration in [false, true] {
            let fixture = try ActualAudioActivationFixture(kind: postConfiguration ? 2 : 1)
            let ticket = fixture.ticket
            let completion = try graphAudioCall(fixture.registry, lane: fixture.lane, ticket, .activation(nil))
            XCTAssertEqual(completion.disposition, .accepted)
            XCTAssertEqual(fixture.registry.phase(of: try XCTUnwrap(completion.followUp)), .queued)
            XCTAssertFalse(fixture.registry.claimCompletedResult(ticket))
        }
    }

    func testResetActivationRejectsMissingReceiptOrMismatchedRegisteredProof() throws {
        for postConfiguration in [false, true] {
            let fixture = try ActualAudioActivationFixture(kind: postConfiguration ? 2 : 1)
            var phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            if postConfiguration { phase.currentReactivationProof = nil } else { phase.inactiveReceipt = nil }
            XCTAssertFalse(phase.hasConsistentActivationProofReferences)
            if !postConfiguration { XCTAssertFalse(phase.hasConsistentActivationConfiguration) }
            _ = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, fixture.ticket)
        }
    }

    func testResetAcquisitionCannotDropPreRouteBinding() throws {
        let fixture = try ActualAudioConfigurationFixture(resetAcquisition: true)
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let binding = try XCTUnwrap(context.resetPreRouteBinding)
        XCTAssertEqual(binding.ticketIdentity, fixture.registry.resetPreRouteDeadlineSnapshot()?.ticketIdentity)
        let first = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        XCTAssertEqual(first.resetBinding, binding, "首reset的phase必须从唯一context复制完整非nil binding")
        let wrongParent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(
            identity: .init(sessionIdentity: context.sessionIdentity, nonce: 999), kind: .coldStart,
            originInstant: 50, cap: 40_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        XCTAssertNil(try fixture.registry.beginOutputAcquisitionConfiguration(contextNonce: context.contextNonce, parent: wrongParent))
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase(), first)
        let completion = try graphAudioCall(fixture.registry, lane: fixture.lane, fixture.ticket, .configuration(.categorySucceeded))
        XCTAssertNil(fixture.registry.phase(of: fixture.ticket))
        let next = try XCTUnwrap(completion.followUp)
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase()?.resetBinding, binding)
        let nextRequest = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, next)
        fixture.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        XCTAssertEqual(fixture.registry.phase(of: next), .cancelRequested)
        let late = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, nextRequest, .configuration(.multichannelCapability(true)))
        XCTAssertEqual(late.disposition, .settled)
        XCTAssertNil(late.followUp)
        XCTAssertNil(fixture.registry.phase(of: next))
        XCTAssertNil(fixture.registry.processAudioSessionReceiptSnapshot())
    }

    func testRunningConfigurationCannotUseGenericCompletionAndRepeatSameStep() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let ticket = fixture.ticket
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, ticket)
        XCTAssertFalse(fixture.registry.complete(ticket))
        XCTAssertEqual(fixture.registry.phase(of: ticket), .running)
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .configuration(.categorySucceeded))
        XCTAssertNil(fixture.registry.phase(of: ticket))
        let next = try XCTUnwrap(completion.followUp)
        XCTAssertEqual(fixture.registry.phase(of: next), .queued)
        XCTAssertTrue(fixture.registry.requestCancel(next))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(next), .retired(followUp: nil))
        let duplicate = try fixture.registry.enqueueAudioSession(group: ticket.group,
            identity: phase.identity, policy: phase.policy)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(duplicate, lane: fixture.lane)), .rejected)
    }

    func testReactivationUsesRegisteredDrainProofAcrossEndedEpochAndRejectsNextBegan() async throws {
        for drainBeforeEnded in [false, true] {
            let fixture = try await ActualOrdinaryReactivationFixture(drainBeforeEnded: drainBeforeEnded)
            let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            let snapshot = fixture.registry.executor.safetyIngress.snapshot
            XCTAssertEqual(fixture.proof.interruptionEpoch, drainBeforeEnded ? 1 : 2)
            XCTAssertEqual(snapshot.interruptionEpoch, 2)
            XCTAssertEqual(phase.currentReactivationProof, .interruption(fixture.proof))
            let ticket = fixture.ticket
            let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, ticket)
            fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            XCTAssertEqual(fixture.registry.phase(of: ticket), .cancelRequested)
            XCTAssertNil(fixture.registry.registeredAudioSessionPhase()?.currentReactivationProof)
            let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .activation(nil))
            XCTAssertEqual(completion.disposition, .settled)
            XCTAssertNil(completion.followUp)
            XCTAssertFalse(fixture.registry.claimCompletedResult(ticket))
        }
    }

    func testResetInactivePhaseCrossesRouteAndInterruptionButRejectsNewReset() throws {
        let fixture = try ActualAudioConfigurationFixture(resetInactive: true)
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let ticket = fixture.ticket
        fixture.registry.executor.safetyIngress.beginRouteObservation(.init(
            sessionIdentity: phase.identity.sessionIdentity, monitorLifecycle: 1,
            notificationRevision: 1, reasonBits: 1, topologyChangeHint: true,
            outputConfigurationChanged: false, observedRoute: nil))
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, ticket)
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(fixture.registry.phase(of: ticket), .running)
        fixture.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        XCTAssertEqual(fixture.registry.phase(of: ticket), .cancelRequested)
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request,
            .configuration(.categorySucceeded)).disposition, .settled)
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase()?.configurationProgress, .awaitingLongForm)
        XCTAssertFalse(fixture.registry.claimCompletedResult(ticket))
    }

    func testResetInactiveWrongProofIsRejectedAndConfigurationSuccessSkipsFallback() throws {
        let fixture = try ActualAudioConfigurationFixture(resetInactive: true)
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let incarnation = try XCTUnwrap(phase.incarnation)
        let wrong = AudioSessionPhasePolicy.configureInactive(incarnation: incarnation.identity,
            resetDrainProof: .init(root: incarnation.identity.root, proofNonce: 999),
            configurationAttemptNonce: phase.configurationAttempt.nonce, step: .longFormCategoryAttempt)
        var forged = phase
        forged.policy = wrong
        XCTAssertFalse(forged.hasConsistentConfigurationProofReferences, "错proof拒绝来自生产同一纯引用校验，不借slotOccupied")
        XCTAssertTrue(phase.hasConsistentConfigurationProofReferences)
        XCTAssertTrue(fixture.registry.requestCancel(fixture.ticket))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(fixture.ticket), .retired(followUp: nil),
            "必须先准确取消并typed退休原queued record，给真实错policy留下空槽")
        let rejected = try fixture.registry.enqueueAudioSession(group: fixture.ticket.group,
            identity: phase.identity, policy: wrong)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(rejected, lane: fixture.lane)), .rejected, "外部可表达的错误reset proof必须由真实claim拒绝")
        XCTAssertEqual(fixture.registry.phase(of: rejected), .terminal(.canceled))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(rejected), .retired(followUp: nil))
        let acceptedFixture = try ActualAudioConfigurationFixture(resetInactive: true)
        let completion = try graphAudioCall(acceptedFixture.registry, lane: acceptedFixture.lane,
            acceptedFixture.ticket, .configuration(.categorySucceeded))
        XCTAssertEqual(acceptedFixture.registry.phase(of: try XCTUnwrap(completion.followUp)), .queued)
        XCTAssertEqual(acceptedFixture.registry.registeredAudioSessionPhase()?.configurationProgress,
            .awaitingMultichannel(actualPolicy: .longFormAudio, preferredFailure: nil))
    }

    func testActivationRejectsInconsistentPurposeProofAndMissingConfiguredReceipt() throws {
        for mismatch in 0..<3 {
            let fixture = try ActualAudioActivationFixture(kind: 0)
            var phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            if mismatch == 0 { phase.configuredReceipt = nil }
            if mismatch == 1 {
                guard case .activate(.activateAcquiredConfiguredGeneration(let session, let generation, let proof), let epoch, let fence, let invocation) = phase.policy else { return XCTFail("真实acquired purpose缺失") }
                phase.policy = .activate(purpose: .activateAcquiredConfiguredGeneration(
                    sessionIdentity: session, committedGeneration: generation,
                    acquisitionOwnershipProof: .init(acquisitionTicket: proof.acquisitionTicket,
                        sessionIdentity: session, leaseID: proof.leaseID,
                        contextNonce: 999, ownershipNonce: proof.ownershipNonce)),
                    interruptionEpoch: epoch, audioAdmissionFenceRevision: fence, invocationIdentity: invocation)
            }
            if mismatch == 2 { phase.configurationProgress = .awaitingLongForm }
            XCTAssertFalse(phase.hasConsistentActivationConfiguration && phase.hasConsistentActivationProofReferences,
                "内层不匹配项 \(mismatch)")
            if mismatch == 1 {
                XCTAssertTrue(fixture.registry.requestCancel(fixture.ticket))
                XCTAssertTrue(fixture.registry.transferActivationDisposition(fixture.ticket))
                XCTAssertEqual(try fixture.registry.retireOutputControlRecord(fixture.ticket), .retired(followUp: nil))
                let forged = try fixture.registry.enqueueAudioSession(group: fixture.ticket.group, identity: phase.identity, policy: phase.policy)
                XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(forged, lane: fixture.lane)), .rejected, "外部仍可表达的错policy保持真实拒绝")
            } else {
                _ = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, fixture.ticket)
            }
        }
    }

    func testAudioFailureCannotCommitActivationAndGenericCompletionCannotLoseOutcome() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let ticket = fixture.ticket
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, ticket)
        XCTAssertFalse(fixture.registry.complete(ticket))
        let failure = AudioSessionFixedFailure(domain: .audioSession, code: -50)
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .activation(failure))
        XCTAssertEqual(completion.disposition, .settled)
        XCTAssertNil(completion.followUp)
        XCTAssertNil(fixture.registry.phase(of: ticket))
        XCTAssertFalse(fixture.registry.claimCompletedResult(ticket))
        XCTAssertEqual(graphOwnedDeactivation(fixture.registry),
            .confirmedInactive(.activationReturnedFailure(.init(record: ticket, phaseIdentity: phase.identity), failure)))
    }

    func testConfigurationFallbackRequiresAccurateCompletedFailureAndAdvancesOnce() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let failure = AudioSessionFixedFailure(domain: .osStatus, code: -1)
        let first = fixture.ticket
        let initial = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        XCTAssertThrowsError(try fixture.next(), "原longForm仍在途时不得发行fallback或第二命令") {
            guard case ControlTaskRegistry.Failure.slotOccupied = $0 else { return XCTFail("必须在原slot拒绝") }
        }
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase()?.configurationProgress, .awaitingLongForm)
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, first)
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .configuration(.failed(failure)))
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase()?.configurationProgress,
            .awaitingFallback(preferredFailure: failure))
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: request.permit,
            result: .configuration(.categorySucceeded)), lane: fixture.lane)), .rejected)
        XCTAssertNil(fixture.registry.phase(of: first))
        let second = try XCTUnwrap(completion.followUp)
        let fallback = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        XCTAssertEqual(fallback.configurationAttempt, initial.configurationAttempt)
        guard case .configureAcquisition(_, _, _, .defaultCategoryFallbackAttempt) = fallback.policy else { return XCTFail("准确失败后必须发行fallback") }
        let secondCompletion = try graphAudioCall(fixture.registry, lane: fixture.lane, second, .configuration(.categorySucceeded))
        XCTAssertEqual(fixture.registry.phase(of: try XCTUnwrap(secondCompletion.followUp)), .queued)
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase()?.configurationProgress,
            .awaitingMultichannel(actualPolicy: .default, preferredFailure: failure))
    }

    func testCleanupDeadlineIsCheckedAbsoluteFiveSeconds() throws {
        let fixture = try AudioPhaseFixture()
        let budget = try CleanupBudgetTicket(predecessorIdentity: fixture.group.resourceIdentity,
            anchorInstant: 7, nonce: fixture.otherNonce)
        XCTAssertEqual(budget.deadlineInstant, 5_000_000_007)
        XCTAssertThrowsError(try CleanupBudgetTicket(predecessorIdentity: fixture.group.resourceIdentity,
            anchorInstant: UInt64.max, nonce: fixture.otherNonce))
    }

    func testQueuedAudioActivationCancellationProducesNotInvokedAndRunningLateSuccessRequiresDeactivate() throws {
        for running in [false, true] {
            let fixture = try ActualAudioActivationFixture(kind: 0)
            let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            let ticket = fixture.ticket
            let call = AudioSessionCallIdentity(record: ticket, phaseIdentity: phase.identity)
            var request: AudioSessionBlockingCallRequest?
            if running {
                request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, ticket)
                XCTAssertEqual(fixture.registry.activationDeactivationDisposition(of: ticket), .awaitingActivationOutcome(call))
            }
            XCTAssertTrue(fixture.registry.requestCancel(ticket))
            if running {
                fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
                XCTAssertEqual(fixture.registry.activationDeactivationDisposition(of: ticket), .awaitingActivationOutcome(call))
                let original = try XCTUnwrap(request)
                let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, original, .activation(nil))
                XCTAssertEqual(completion.disposition, .settled)
                XCTAssertNil(fixture.registry.phase(of: ticket))
                XCTAssertEqual(graphOwnedDeactivation(fixture.registry), .requiresDeactivate(.returnedSuccess(call)))
                XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: original.permit,
                    result: .activation(nil)), lane: fixture.lane)), .rejected)
            } else {
                let proof = AudioSessionCanceledBeforeClaimProof(callIdentity: call)
                XCTAssertEqual(fixture.registry.activationOutcome(of: ticket), .notInvoked(proof))
                XCTAssertEqual(fixture.registry.activationDeactivationDisposition(of: ticket), .confirmedInactive(.activationNotInvoked(proof)))
            }
            XCTAssertFalse(fixture.registry.claimCompletedResult(ticket))
            XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(ticket, lane: fixture.lane)), .rejected)
        }
    }

    func testAudioSlotCannotBeReusedAcrossResourcesUntilRecordTerminalAndRetired() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let ticket = fixture.ticket
        let other = try fixture.registry.createGroup(resource: .context(session: phase.identity.sessionIdentity, nonce: 999))
        XCTAssertThrowsError(try fixture.registry.enqueueAudioSession(group: other,
            identity: phase.identity, policy: phase.policy))
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, ticket)
        XCTAssertTrue(fixture.registry.requestCancel(ticket))
        XCTAssertFalse(fixture.registry.retire(ticket))
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request,
            .configuration(.categorySucceeded)).disposition, .settled)
        XCTAssertNil(fixture.registry.phase(of: ticket))
    }

    func testAudioConfigurationRejectsUnregisteredPhaseWrongOwnerProofAndStep() throws {
        for mismatch in 0..<4 {
            if mismatch == 0 {
                let fixture = try AudioPhaseFixture(ownsResources: false)
                let ticket = try fixture.registry.enqueueAudioSession(group: fixture.group, identity: fixture.phase.identity, policy: fixture.phase.policy)
                XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(ticket, lane: fixture.lane)), .rejected, "无发行phase不能调用")
                XCTAssertEqual(fixture.registry.phase(of: ticket), .terminal(.canceled))
                continue
            }
            let fixture = try ActualAudioConfigurationFixture()
            var phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
            if mismatch == 1 {
                let group = fixture.ticket.group
                let wrongOwner = ControlTaskTicket(group: .init(resourceIdentity: group.resourceIdentity,
                    ownerTicket: .init(resourceIdentity: group.resourceIdentity, nonce: 999), nonce: group.nonce), nonce: fixture.ticket.nonce)
                XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(wrongOwner, lane: fixture.lane)), .rejected, "外部错误owner仍由实际record匹配拒绝")
            } else {
                guard case .configureAcquisition(let source, let ownership, let attempt, _) = phase.policy else { return XCTFail("真实acquisition配置缺失") }
                phase.policy = .configureAcquisition(acquisitionTicket: source, ownershipNonce: mismatch == 2 ? 999 : ownership,
                    configurationAttemptNonce: attempt, step: mismatch == 3 ? .defaultCategoryFallbackAttempt : .longFormCategoryAttempt)
                XCTAssertFalse(phase.hasConsistentConfigurationProofReferences && phase.hasConsistentConfigurationStep,
                    "内部proof/step不匹配项 \(mismatch)由生产同一predicate拒绝")
                XCTAssertTrue(fixture.registry.requestCancel(fixture.ticket))
                XCTAssertEqual(try fixture.registry.retireOutputControlRecord(fixture.ticket), .retired(followUp: nil),
                    "必须先准确取消并typed退休原queued record，不能用slotOccupied代替真实拒绝")
                let rejected = try fixture.registry.enqueueAudioSession(group: fixture.ticket.group,
                    identity: phase.identity, policy: phase.policy)
                XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(rejected, lane: fixture.lane)), .rejected,
                    "外部可表达的错误ownership nonce/fallback step必须由真实claim拒绝")
                XCTAssertEqual(fixture.registry.phase(of: rejected), .terminal(.canceled))
                XCTAssertEqual(try fixture.registry.retireOutputControlRecord(rejected), .retired(followUp: nil))
                continue
            }
            _ = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, fixture.ticket)
        }
    }

    func testAudioInactiveConfigurationSurvivesInterruptionButReleaseDisablesCalls() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let ticket = fixture.ticket
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, ticket)
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertNotNil(try OutputCleanupCoordinator(registry: fixture.registry).begin(contextNonce: context.contextNonce,
            reason: .terminal, at: 100, teardown: true))
        XCTAssertEqual(fixture.registry.phase(of: ticket), .cancelRequested)
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .configuration(.categorySucceeded))
        XCTAssertEqual(completion.disposition, .settled)
        XCTAssertNil(completion.followUp)
        XCTAssertFalse(fixture.registry.claimCompletedResult(ticket))
    }

    // 如果runner先调用SDK再复验route，正rate计数就会增加。
}

/// 只替代最终输出执行器；授权、区间、停止proof与phase均来自真实Registry。
private final class CurrentPlaybackRateGateBackend: PlaybackBackend,
    SampleBufferQuiescenceIssuerInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private let consumeActivation: Bool
    private let activationGate: RegistryHeldActivationCancellationGate?
    private let prepareGate: RegistryHeldActivationCancellationGate?
    private var storedIdentity = PlaybackBackendIdentity(
        sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0)
    private var storedActivation: ControlTaskRegistry.BackendPositiveRateInvocation?
    private var issuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer?
    private var storedRate: Float = 0
    private var storedFirstPositiveCalls = 0

    init(consumeActivation: Bool, activationGate: RegistryHeldActivationCancellationGate? = nil,
         prepareGate: RegistryHeldActivationCancellationGate? = nil) {
        self.consumeActivation = consumeActivation
        self.activationGate = activationGate
        self.prepareGate = prepareGate
    }
    var identity: PlaybackBackendIdentity { lock.withLock { storedIdentity } }
    var presentation: PlaybackPresentation? { nil }
    var lastActivation: ControlTaskRegistry.BackendPositiveRateInvocation? {
        lock.withLock { storedActivation }
    }
    var physicalRate: Float { lock.withLock { storedRate } }
    var firstPositiveCalls: Int { lock.withLock { storedFirstPositiveCalls } }
    func configure(identity: PlaybackBackendIdentity) { lock.withLock { storedIdentity = identity } }
    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        if let prepareGate { try await prepareGate.wait() }
    }
    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {}
    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        lock.withLock { storedActivation = invocation }
        if let activationGate { try await activationGate.wait() }
        if consumeActivation {
            _ = invocation.performPositiveRateSideEffect {
                lock.withLock { storedRate = 1; storedFirstPositiveCalls += 1 }
            }
        }
    }
    func installSampleBufferQuiescenceIssuer(_ issuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer) {
        lock.withLock { self.issuer = issuer }
    }
    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async -> BackendSuspendResult {
        let (issuer, identity) = lock.withLock {
            storedRate = 0
            return (self.issuer, storedIdentity)
        }
        guard let proof = issuer?.issue(backendIdentity: identity, invocation: invocation,
                                       observedRate: 0, preparedPreserved: true) else {
            return .requiresRetirement
        }
        return .quiescent(proof)
    }
    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        lock.withLock { storedRate = 0 }
        return .confirmedLocalOutputStopped
    }
}

private final class RegistryHeldActivationCancellationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancellationPending = false
    private var failedREDReleased = false
    private var startedValue = false
    private var cancellationObservedValue = false

    var started: Bool { lock.withLock { startedValue } }
    var cancellationObserved: Bool { lock.withLock { cancellationObservedValue } }
    var hasWaiter: Bool { lock.withLock { continuation != nil } }

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let finishImmediately = lock.withLock {
                    startedValue = true
                    guard !cancellationPending, !failedREDReleased else { return true }
                    self.continuation = continuation
                    return false
                }
                if finishImmediately { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = lock.withLock {
                cancellationObservedValue = true
                cancellationPending = true
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func releaseForFailedRED() {
        let continuation = lock.withLock {
            failedREDReleased = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

private struct CurrentPlaybackRateGateFixture {
    let graph: OutputGraphFixture
    let backend: CurrentPlaybackRateGateBackend

    static func make(consumeActivation: Bool = true) async throws -> Self {
        let backend = CurrentPlaybackRateGateBackend(consumeActivation: consumeActivation)
        let graph = try OutputGraphFixture(backendObject: backend)
        backend.configure(identity: graph.lifecycle.backendIdentity)
        let prepare = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(prepare))
        let prepared = await graph.registry.joinOutputBackendOperation(prepare)
        guard case .succeeded = prepared else {
            XCTFail("真实prepare必须成功")
            throw ControlTaskRegistry.Failure.invalidGroup
        }
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(contextNonce: context.contextNonce))
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
        let activated = await graph.registry.joinOutputBackendOperation(activation)
        guard case .succeeded = activated else {
            XCTFail("真实activation必须成功")
            throw ControlTaskRegistry.Failure.invalidGroup
        }
        return .init(graph: graph, backend: backend)
    }
}

final class ExternalControlCallSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCount = 0
    private var storedOnExecutor = false
    var count: Int { lock.withLock { storedCount } }
    var calledOnControlExecutor: Bool { lock.withLock { storedOnExecutor } }
    func invoke(onControlExecutor: Bool) {
        lock.withLock { storedCount += 1; storedOnExecutor = storedOnExecutor || onControlExecutor }
    }
}

struct AudioPhaseFixture {
    let allocator: PlaybackIdentityAllocator
    let activationInvocationIdentity: AudioSessionActivationInvocationIdentity
    let registry: ControlTaskRegistry
    let lane: AudioSessionBlockingCallLane
    let reservation: CleanupReservation?
    private let initialGroup: ControlTaskGroupTicket
    var group: ControlTaskGroupTicket { registry.cleanupReservationSnapshot()?.ticket.workGroup ?? initialGroup }
    let acquisition: ControlTaskTicket
    let ownershipNonce: UInt64
    let otherNonce: UInt64
    let phase: RegisteredAudioSessionPhase
    let otherIdentity: AudioSessionPhaseIdentity

    func resetActivationPhase(postConfiguration: Bool) throws -> RegisteredAudioSessionPhase {
        var value = try resetPhase()
        let invocation = try AudioSessionActivationInvocationIdentity(allocator: allocator)
        let incarnation = try XCTUnwrap(value.incarnation)
        let snapshot = registry.executor.safetyIngress.snapshot
        let inactive = InactiveAudioSessionConfigurationReceipt(identity: .init(mediaServicesEpoch: snapshot.mediaServicesEpoch,
            attemptNonce: value.configurationAttempt.nonce, receiptNonce: try allocator.next(in: .nonce)),
            actualPolicy: .longFormAudio, preferredFailureReason: nil, planDigest: .preferredLongFormThenDefault,
            attemptLineage: value.configurationAttempt, multichannelCapability: true)
        value.inactiveReceipt = inactive
        value.configurationProgress = .complete(actualPolicy: .longFormAudio, preferredFailure: nil, multichannel: true)
        var purpose = AudioSessionActivationPurpose.commitResetConfiguration(incarnation: incarnation.identity,
            baseGeneration: 0, receiptIdentity: inactive.identity)
        if postConfiguration {
            let stage = try allocator.next(in: .deadline)
            let budget = AudioSessionReactivationBudgetTicket(identity: .init(sessionIdentity: value.identity.sessionIdentity,
                recoveryLineageIdentity: try allocator.next(in: .nonce), budgetNonce: try allocator.next(in: .deadline)),
                committedGeneration: 1, parentOperationTicketIdentity: value.parent, postConfigurationStageIdentity: stage,
                mandatorySuffix: 3_000_000_000, activationCutoffEffectiveElapsed: 37_000_000_000)
            let proof = AudioSessionReactivationProof.resetPostConfiguration(.init(incarnationIdentity: incarnation.identity,
                resetDrainProofIdentity: incarnation.drainProof.identity, retainedContextNonce: value.identity.contextNonce,
                leaseID: value.identity.leaseID, committedGeneration: 1, postConfigurationStageIdentity: stage,
                proofNonce: try allocator.next(in: .nonce)))
            let process = ProcessAudioSessionConfigurationReceipt(identity: .init(mediaServicesEpoch: snapshot.mediaServicesEpoch,
                configurationGeneration: 1, receiptNonce: try allocator.next(in: .nonce)), actualPolicy: .longFormAudio,
                preferredFailureReason: nil, multichannelCapability: true, planDigest: .preferredLongFormThenDefault,
                attemptLineage: value.configurationAttempt)
            value.processReceipt = process
            value.configuredReceipt = .init(leaseID: value.identity.leaseID, processConfigurationReceiptIdentity: process.identity)
            value.reactivationState = .init(ticket: budget, basePhase: .awaitingActivation, freezeCauses: [], cutoffArmTicket: nil)
            value.currentReactivationProof = proof
            purpose = .reactivateConfiguredGeneration(sessionIdentity: value.identity.sessionIdentity,
                configurationTransitionIdentity: .reset(incarnation.identity), committedGeneration: 1,
                reactivationAttempt: .init(reactivationBudgetIdentity: budget.identity, reactivationProof: proof,
                    interruptionEpoch: snapshot.interruptionEpoch, retainedContextNonce: value.identity.contextNonce,
                    attemptNonce: invocation))
        }
        value.policy = .activate(purpose: purpose, interruptionEpoch: snapshot.interruptionEpoch,
            audioAdmissionFenceRevision: snapshot.audioAdmissionFenceRevision, invocationIdentity: invocation)
        return value
    }

    func reactivationPhase(proofEpoch: UInt64) throws -> RegisteredAudioSessionPhase {
        let registered = registry.registeredOutputDrainProof()
        let actual: InterruptionDrainProof
        if case .interruption(let proof) = registered { actual = proof }
        else if case .interruption(let proof) = try prepareRetainedDrain(kind: .interruption) { actual = proof }
        else { throw ControlTaskRegistry.Failure.invalidGroup }
        XCTAssertEqual(actual.interruptionEpoch, proofEpoch)
        let original = activationPhase
        var value = RegisteredAudioSessionPhase(identity: .init(owner: group.ownerTicket,
            sessionIdentity: original.identity.sessionIdentity, leaseID: original.identity.leaseID,
            contextNonce: actual.contextNonce, mediaServicesEpoch: original.identity.mediaServicesEpoch,
            phaseNonce: original.identity.phaseNonce), policy: original.policy,
            configurationAttempt: original.configurationAttempt, parent: original.parent,
            resetBinding: original.resetBinding, incarnation: original.incarnation,
            reactivationState: original.reactivationState, configurationProgress: original.configurationProgress,
            permitsFurtherCalls: original.permitsFurtherCalls, acquisitionOwnershipProof: original.acquisitionOwnershipProof,
            processReceipt: original.processReceipt, configuredReceipt: original.configuredReceipt, inactiveReceipt: original.inactiveReceipt)
        let invocation = try AudioSessionActivationInvocationIdentity(allocator: allocator)
        let budget = AudioSessionReactivationBudgetTicket(identity: .init(sessionIdentity: phase.identity.sessionIdentity,
            recoveryLineageIdentity: try allocator.next(in: .nonce), budgetNonce: try allocator.next(in: .deadline)),
            committedGeneration: 0, parentOperationTicketIdentity: phase.parent, postConfigurationStageIdentity: nil,
            mandatorySuffix: 3_000_000_000, activationCutoffEffectiveElapsed: 37_000_000_000)
        let proof = AudioSessionReactivationProof.interruption(actual)
        value.reactivationState = .init(ticket: budget, basePhase: .awaitingActivation, freezeCauses: [], cutoffArmTicket: nil)
        value.currentReactivationProof = proof
        value.policy = .activate(purpose: .reactivateConfiguredGeneration(sessionIdentity: phase.identity.sessionIdentity,
            configurationTransitionIdentity: nil, committedGeneration: 0,
            reactivationAttempt: .init(reactivationBudgetIdentity: budget.identity, reactivationProof: proof,
                interruptionEpoch: 2, retainedContextNonce: phase.identity.contextNonce,
                attemptNonce: invocation)), interruptionEpoch: 2, audioAdmissionFenceRevision: 2, invocationIdentity: invocation)
        return value
    }

    // 这里只登记明确的纯值；不声称测试真实资源drain或证明签发。
    func resetPhase() throws -> RegisteredAudioSessionPhase {
        let value = try unregisteredResetPhase()
        guard case .reset(let proof) = try prepareRetainedDrain(kind: .reset) else { throw ControlTaskRegistry.Failure.invalidGroup }
        let old = try XCTUnwrap(value.incarnation)
        let incarnation = SystemRecoveryIncarnation(identity: .init(root: proof.identity.root,
            incarnationNonce: try allocator.next(in: .nonce), sessionIdentity: value.identity.sessionIdentity),
            drainProof: proof, baseConfigurationGeneration: old.baseConfigurationGeneration,
            configurationPlan: old.configurationPlan, outerDeadlineTicket: old.outerDeadlineTicket,
            resetPreRouteDeadlineTicket: old.resetPreRouteDeadlineTicket,
            inheritedRouteAvailabilityConstraint: old.inheritedRouteAvailabilityConstraint)
        return RegisteredAudioSessionPhase(identity: .init(owner: group.ownerTicket,
            sessionIdentity: value.identity.sessionIdentity, leaseID: value.identity.leaseID,
            contextNonce: value.identity.contextNonce, mediaServicesEpoch: value.identity.mediaServicesEpoch,
            phaseNonce: value.identity.phaseNonce), policy: .configureInactive(incarnation: incarnation.identity,
                resetDrainProof: proof.identity, configurationAttemptNonce: value.configurationAttempt.nonce,
                step: .longFormCategoryAttempt), configurationAttempt: value.configurationAttempt,
            parent: value.parent, resetBinding: value.resetBinding, incarnation: incarnation, reactivationState: nil,
            configurationProgress: value.configurationProgress, permitsFurtherCalls: true,
            acquisitionOwnershipProof: nil, processReceipt: nil, configuredReceipt: nil, inactiveReceipt: nil)
    }

    func prepareRetainedDrain(kind: OutputDrainKind) throws -> OutputRegisteredDrainProof {
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: context.contextNonce, reason: .recovery, at: 1,
            teardown: kind == .reset))
        let proof = try XCTUnwrap(registry.issueOutputDrainProof(owner: owner, kind: kind))
        if registry.phase(of: acquisition) != nil { XCTAssertTrue(registry.retire(acquisition)) }
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        if registry.phase(of: ownerTask) == .queued { XCTAssertTrue(registry.claimStart(ownerTask)) }
        if registry.phase(of: ownerTask) == .running { XCTAssertTrue(registry.complete(ownerTask)) }
        XCTAssertTrue(registry.retire(ownerTask))
        XCTAssertNotNil(try registry.renewOutputCycle(contextNonce: context.contextNonce))
        return proof
    }

    func unregisteredResetPhase() throws -> RegisteredAudioSessionPhase {
        var snapshot = PlaybackSafetySnapshot()
        registry.executor.sync {
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            snapshot = registry.executor.safetyIngress.snapshot
        }
        let ingress = try XCTUnwrap(snapshot.system.latestResetIngress)
        let root = MediaServicesResetRootIdentity(resetTicket: ingress.rootIdentity, mediaServicesEpoch: ingress.mediaServicesEpoch)
        let proof = ResetDrainProof(identity: .init(root: root, proofNonce: try allocator.next(in: .nonce)),
            parentProofNonce: nil, drainedSessionIdentity: phase.identity.sessionIdentity,
            resultingResourceShape: .noResources, currentConfigurationGeneration: 0)
        let preRoute = ResetPreRouteRecoveryDeadlineTicket(identity: .init(lineageIdentity: try allocator.next(in: .nonce),
            sessionIdentity: phase.identity.sessionIdentity, parentOperationTicketIdentity: phase.parent,
            nonce: try allocator.next(in: .deadline)))
        let incarnation = SystemRecoveryIncarnation(identity: .init(root: root,
            incarnationNonce: try allocator.next(in: .nonce), sessionIdentity: phase.identity.sessionIdentity),
            drainProof: proof, baseConfigurationGeneration: 0, configurationPlan: .preferredLongFormThenDefault,
            outerDeadlineTicket: phase.parent, resetPreRouteDeadlineTicket: preRoute,
            inheritedRouteAvailabilityConstraint: nil)
        let identity = AudioSessionPhaseIdentity(owner: group.ownerTicket, sessionIdentity: phase.identity.sessionIdentity,
            leaseID: phase.identity.leaseID, contextNonce: phase.identity.contextNonce,
            mediaServicesEpoch: root.mediaServicesEpoch, phaseNonce: try allocator.next(in: .nonce))
        let attempt = AudioSessionConfigurationAttempt(nonce: try allocator.next(in: .nonce),
            plan: .preferredLongFormThenDefault, mediaServicesEpoch: root.mediaServicesEpoch)
        return RegisteredAudioSessionPhase(identity: identity, policy: .configureInactive(incarnation: incarnation.identity,
            resetDrainProof: proof.identity, configurationAttemptNonce: attempt.nonce, step: .longFormCategoryAttempt),
            configurationAttempt: attempt, parent: phase.parent,
            resetBinding: .init(rootIdentity: root, ticketIdentity: preRoute.identity, bindingNonce: try allocator.next(in: .nonce)),
            incarnation: incarnation, reactivationState: nil, configurationProgress: .awaitingLongForm,
            permitsFurtherCalls: true, acquisitionOwnershipProof: nil, processReceipt: nil, configuredReceipt: nil, inactiveReceipt: nil)
    }

    var activationPhase: RegisteredAudioSessionPhase {
        var value = phase
        value.policy = .activate(purpose: .activateAcquiredConfiguredGeneration(
            sessionIdentity: phase.identity.sessionIdentity, committedGeneration: 0,
            acquisitionOwnershipProof: .init(acquisitionTicket: acquisition,
                sessionIdentity: phase.identity.sessionIdentity, leaseID: phase.identity.leaseID,
                contextNonce: phase.identity.contextNonce, ownershipNonce: ownershipNonce)),
            interruptionEpoch: 0, audioAdmissionFenceRevision: 0, invocationIdentity: activationInvocationIdentity)
        value.configurationProgress = .complete(actualPolicy: .longFormAudio, preferredFailure: nil, multichannel: true)
        let receipt = ProcessAudioSessionConfigurationReceipt(identity: .init(mediaServicesEpoch: 0,
            configurationGeneration: 0, receiptNonce: otherNonce), actualPolicy: .longFormAudio,
            preferredFailureReason: nil, multichannelCapability: true,
            planDigest: .preferredLongFormThenDefault, attemptLineage: phase.configurationAttempt)
        value.processReceipt = receipt
        value.configuredReceipt = .init(leaseID: phase.identity.leaseID, processConfigurationReceiptIdentity: receipt.identity)
        return value
    }

    init(ownsResources: Bool = true) throws {
        allocator = PlaybackIdentityAllocator()
        activationInvocationIdentity = try AudioSessionActivationInvocationIdentity(allocator: allocator)
        registry = ControlTaskRegistry(allocator: allocator)
        lane = try bindGraphAudioSessionLane(registry)
        let session = PlaybackSessionIdentity(sessionID: try allocator.next(in: .session), requestID: UUID())
        let parentIdentity = PlaybackProgressBudgetTicket.Identity(sessionIdentity: session, nonce: try allocator.next(in: .deadline))
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(identity: parentIdentity, kind: .coldStart,
            originInstant: 0, cap: 40_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        if ownsResources {
            acquisition = try XCTUnwrap(registry.beginOutputAcquisition(session: session, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000))
            reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
            initialGroup = acquisition.group
        } else {
            reservation = nil
            initialGroup = try registry.createGroup(resource: .session(session))
            acquisition = try registry.enqueue(group: initialGroup, slot: .acquire, policy: .routeNeutral)
        }
        let group = initialGroup
        ownershipNonce = try allocator.next(in: .nonce)
        otherNonce = try allocator.next(in: .nonce)
        let identity = AudioSessionPhaseIdentity(owner: group.ownerTicket, sessionIdentity: session,
            leaseID: try allocator.next(in: .lease), contextNonce: try reservation?.contextNonce ?? allocator.next(in: .nonce),
            mediaServicesEpoch: 0, phaseNonce: try allocator.next(in: .nonce))
        otherIdentity = AudioSessionPhaseIdentity(owner: ControlTaskOwnerTicket(
            resourceIdentity: group.resourceIdentity, nonce: try allocator.next(in: .nonce)),
            sessionIdentity: session, leaseID: identity.leaseID, contextNonce: identity.contextNonce,
            mediaServicesEpoch: 0, phaseNonce: identity.phaseNonce)
        let attempt = AudioSessionConfigurationAttempt(nonce: try allocator.next(in: .nonce),
            plan: .preferredLongFormThenDefault, mediaServicesEpoch: 0)
        phase = RegisteredAudioSessionPhase(identity: identity,
            policy: .configureAcquisition(acquisitionTicket: acquisition, ownershipNonce: ownershipNonce,
                configurationAttemptNonce: attempt.nonce, step: .longFormCategoryAttempt),
            configurationAttempt: attempt, parent: parentIdentity,
            resetBinding: nil, incarnation: nil, reactivationState: nil,
            configurationProgress: .awaitingLongForm, permitsFurtherCalls: true,
            acquisitionOwnershipProof: .init(acquisitionTicket: acquisition, sessionIdentity: session,
                leaseID: identity.leaseID, contextNonce: identity.contextNonce, ownershipNonce: ownershipNonce),
            processReceipt: nil, configuredReceipt: nil, inactiveReceipt: nil)
        if let reservation {
            let proof = try XCTUnwrap(phase.acquisitionOwnershipProof)
            XCTAssertTrue(registry.claimStart(acquisition))
            XCTAssertTrue(registry.completeWithOwnedResult(acquisition, ownership: .init(
                reservation: reservation.ticket, contextNonce: reservation.contextNonce, mediaServicesEpoch: 0,
                interruptionEpoch: 0, audioAdmissionFenceRevision: 0,
                payload: .lease(.init(leaseID: identity.leaseID, object: AudioOwnedResourceSpy(),
                    monitor: .init(sessionIdentity: session, lifecycle: 1, object: AudioOwnedResourceSpy()),
                    deactivation: .confirmedInactive(.reservation(proof)))))))
            XCTAssertTrue(try registry.settleOutputAcquisition(acquisition))
        }
    }

    func retire(_ ticket: ControlTaskTicket) -> Bool {
        if registry.activationOutcome(of: ticket) != nil {
            guard registry.transferActivationDisposition(ticket) else { return false }
        }
        return registry.retire(ticket)
    }
}

private final class AudioOwnedResourceSpy: OwnedPlaybackResource {}

