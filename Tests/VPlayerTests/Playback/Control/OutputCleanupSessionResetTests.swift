// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
@testable import VPlayerPlayback

final class OutputCleanupSessionResetTests: XCTestCase {
    func testExplicitRouteNoneFreezesReactivationParentAndUnknownHintCannotClearItsCause() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        let previous = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        XCTAssertNil(registry.phase(of: previous), "组合完成已退休此准确原票")
        fixture.clock.set(200)
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        fixture.clock.set(300)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let source = try XCTUnwrap(registry.beginOutputReactivation(contextNonce: context.contextNonce,
            mandatorySuffix: 1_000_000_000))
        let oldArm = try XCTUnwrap(registry.registeredAudioSessionPhase()?.reactivationState?.cutoffArmTicket)
        let request = try claimGraphAudioCall(registry, lane: fixture.lane, source)
        fixture.clock.set(400)
        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, request, .activation(nil))
        XCTAssertEqual(completion.disposition, .accepted)
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("必须建立真实getter任务") }
        let noneClaim = try claimGraphRoute(registry, lane: fixture.lane,
            observation: try XCTUnwrap(pending.ticket), source: try XCTUnwrap(pending.sampler))
        fixture.clock.set(500)
        XCTAssertEqual(try completeGraphRoute(registry, noneClaim, snapshot: GraphRouteSnapshot([])).disposition, .accepted)
        let frozen = try XCTUnwrap(registry.registeredAudioSessionPhase()?.reactivationState)
        XCTAssertTrue(frozen.freezeCauses.contains(.routeUnavailable))
        XCTAssertFalse(frozen.freezeCauses.activationBlocked, "route-none不能禁止需要读取真实路由的activation")
        XCTAssertNil(frozen.cutoffArmTicket)
        guard case .coldStart(let parent) = registry.outputResourceContextSnapshot()?.parentDeadline else {
            return XCTFail("原parent必须整值保留")
        }
        XCTAssertEqual(parent.accumulatedEffectiveTime, 300)
        XCTAssertNil(parent.runningSince)
        XCTAssertNil(try registry.evaluateOutputReactivationCutoffArm(oldArm), "冻结后旧arm不得续权")
        fixture.clock.set(600)
        let freeze = registry.executor.safetyIngress.snapshot.freezeGeneration
        let hints: [PlaybackRouteSemanticIdentity?] = [nil,
            .init(ports: [], backend: .sampleBuffer, outputConfigurationIncarnation: .init(rawValue: 1), endpointTopologyToken: .init(rawValue: 1)),
            .init(ports: .builtIn, backend: .sampleBuffer, outputConfigurationIncarnation: .init(rawValue: 1), endpointTopologyToken: .init(rawValue: 1))]
        registry.executor.sync {
            for (index, hint) in hints.enumerated() {
                registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                    monitorLifecycle: noneClaim.observation.monitorLifecycle,
                    notificationRevision: noneClaim.notificationRevision + UInt64(index + 1),
                    reasonBits: 1, topologyChangeHint: false,
                    outputConfigurationChanged: false, observedRoute: hint))
            }
        }
        XCTAssertTrue(registry.registeredAudioSessionPhase()?.reactivationState?.freezeCauses.contains(.routeUnavailable) == true,
            "未知hint不是none解除事实")
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.freezeGeneration, freeze, "coalesced伪none/非空通知都不能改变route原因")
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.routeObservationGateOpen)
        XCTAssertEqual(registry.postConfigurationRouteDeadlineSnapshot()?.effectiveElapsed(at: 600), 400,
            "route-none冻结parent，但post stage必须继续计时")
        guard case .pending(let hinted) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("合并hint后必须保留新单次getter")
        }
        let next = try claimGraphRoute(registry, lane: fixture.lane,
            observation: noneClaim.observation, source: try XCTUnwrap(hinted.sampler))
        fixture.clock.set(700)
        XCTAssertEqual(try completeGraphRoute(registry, next, snapshot: GraphRouteSnapshot.builtIn).disposition, .accepted)
        XCTAssertFalse(registry.registeredAudioSessionPhase()?.reactivationState?.freezeCauses.contains(.routeUnavailable) == true)
        guard case .coldStart(let resumed) = registry.outputResourceContextSnapshot()?.parentDeadline else { return XCTFail("parent丢失") }
        XCTAssertEqual(resumed.accumulatedEffectiveTime, 300)
        XCTAssertEqual(resumed.runningSince, 700)
    }

    func testProofBeforeUserIntentWaitsAndOldOwnerCannotSettleAcrossReset() throws {
        let (fixture, ownerTask) = try quiescentResumeWaitingForOwner(issueProof: false, resume: false)
        let registry = fixture.registry
        let owner = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
        guard case .settled(let proof, let followUp) = registry.settleOutputInterruptionDrain(owner: owner) else {
            return XCTFail("veto只阻activation，不丢真实已完成的drain proof")
        }
        XCTAssertNil(followUp)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
        guard case .acceptedAndPrepared(let source) = registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)) else {
            return XCTFail("proof先到，真实用户意图后到时应同CAS交付attempt")
        }
        _ = try claimGraphAudioCall(registry, lane: fixture.lane, source)
        _ = try capturedResetRoot(registry)
        XCTAssertEqual(registry.settleOutputInterruptionDrain(owner: owner), .rejected)
        XCTAssertNotEqual(registry.registeredOutputDrainProof(), .interruption(proof))
    }

    func testPostStageLateSampleArmAndStableCommitUseStrictAdjacentThreeSecondBoundary() throws {
        for path in 0..<3 {
            for delta: Int64 in [-1_000_000, 0, 1_000_000] {
                let fixture = try ResetAcquiringOutputFixture()
                try fixture.configureAndHandoff()
                _ = try fixture.activateResetAndCommit()
                let registry = fixture.registry
                guard case .pending(let pending) = registry.outputRouteObservationSnapshot(),
                      let observation = pending.ticket, let source = pending.sampler else { return XCTFail("真实post sampler缺失") }
                let stage = try XCTUnwrap(registry.postConfigurationRouteDeadlineSnapshot())
                let runningSince = try XCTUnwrap(stage.runningSince)
                let remaining = stage.budget.maximumEffectiveDuration - stage.budget.accumulatedEffectiveTime
                let boundary = runningSince + remaining
                let target = delta < 0 ? boundary - UInt64(-delta) : boundary + UInt64(delta)
                let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
                if path == 0 {
                    fixture.clock.set(target)
                    XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted, delta < 0)
                    if delta >= 0 {
                        XCTAssertEqual(registry.phase(of: source), .terminal(.canceled),
                            "迟到getter的SDK已经返回，不能留running/cancelRequested")
                        XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil))
                    }
                } else {
                    fixture.clock.set(200)
                    XCTAssertTrue(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
                    let arm = path == 2 ? try XCTUnwrap(registry.armOutputRouteStability(observation: observation)) : nil
                    fixture.clock.set(target)
                    if let arm {
                        XCTAssertEqual(try registry.commitOutputRouteStability(arm) != nil, delta < 0)
                    } else {
                        XCTAssertEqual(try registry.armOutputRouteStability(observation: observation) != nil, delta < 0)
                    }
                }
                let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
                if delta < 0 {
                    XCTAssertFalse(context.poisoned, "path=\(path)：2.999秒仍须接纳准确事实")
                } else {
                    XCTAssertTrue(context.poisoned, "path=\(path)：3.000/3.001秒必须由terminal owner胜出")
                    XCTAssertEqual(context.owner?.reason, .terminal)
                    XCTAssertFalse(testRouteGate(registry: registry))
                }
            }
        }
    }

    func testExactReactivationCutoffArmRecomputesClockAndTimeoutJoinsLateSDK() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        let previous = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        XCTAssertNil(registry.phase(of: previous), "组合完成已退休此准确原票")
        fixture.clock.set(200)
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        fixture.clock.set(300)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let source = try XCTUnwrap(registry.beginOutputReactivation(contextNonce: context.contextNonce, mandatorySuffix: 1_000_000_000))
        let state = try XCTUnwrap(registry.registeredAudioSessionPhase()?.reactivationState)
        let arm = try XCTUnwrap(state.cutoffArmTicket)
        XCTAssertEqual(try registry.evaluateOutputReactivationCutoffArm(arm), 2_999_999_900)
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.reactivationState?.cutoffArmTicket, arm,
            "提前唤醒只重算remaining，不换arm或budget")
        let sdkRequest = try claimGraphAudioCall(registry, lane: fixture.lane, source)
        fixture.clock.set(3_000_000_200)
        XCTAssertNil(try registry.evaluateOutputReactivationCutoffArm(arm))
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
        XCTAssertEqual(registry.phase(of: source), .cancelRequested)
        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, sdkRequest, .activation(nil))
        XCTAssertEqual(completion.disposition, .settled)
        XCTAssertNil(completion.followUp)
        XCTAssertNil(registry.phase(of: source), "同CAS已移交原success清理责任后才退休")
        guard case .requiresDeactivate(.returnedSuccess(let call)) = graphOwnedDeactivation(registry) else {
            return XCTFail("到界后的真实success仍须保留原调用的deactivate责任")
        }
        XCTAssertEqual(call.record, source)
    }

    func testResetWhileSamplerRunningRetiresOnlyOriginalLateRecord() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token),
              let observation = handoff.routeObservation, let source = handoff.sampler else { return XCTFail("真实sampler缺失") }
        let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
        _ = try capturedResetRoot(registry)
        XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot([])).disposition, .settled)
        XCTAssertEqual(registry.phase(of: source), .terminal(.canceled), "旧getter返回必须收敛准确原record")
        XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil))
        XCTAssertFalse(testRouteGate(registry: registry))
    }

    func testCoalescedBeganEndedResetCarriesPostStageOnlyThroughFirstBeganAndKeepsRemainingDormant() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        try fixture.activateResetAndCommit()
        let registry = fixture.registry
        let stage = try XCTUnwrap(registry.postConfigurationRouteDeadlineSnapshot())
        registry.executor.sync {
            fixture.clock.set(200)
            registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            fixture.clock.set(300)
            registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
            fixture.clock.set(400)
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            fixture.clock.set(500)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in }
        }
        let inherited = try XCTUnwrap(registry.outputResourceContextSnapshot()?.resetInheritedRouteAvailabilityConstraint)
        let carried = try XCTUnwrap(inherited.carriedPostConfigurationStage)
        XCTAssertEqual(carried.remainingEffectiveTime, 2_999_999_900, "ended事实不能在没有合法attempt时恢复stage")
        XCTAssertEqual(carried.sourceStageIdentity, stage.budget.stageIdentity)
        XCTAssertEqual(carried.originStageIdentity, stage.budget.stageIdentity)
        XCTAssertNil(registry.postConfigurationRouteDeadlineSnapshot(), "原stage须转入唯一carried约束")
        fixture.clock.set(1_000)
        _ = try capturedResetRoot(registry)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.resetInheritedRouteAvailabilityConstraint, inherited)
    }

    func testResetConsumesAccurateOrdinaryDeadlineArmAndNewRootCannotRenewInheritedBoundary() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else {
            return XCTFail("必须从真实普通交接建立D与arm")
        }
        let deadline = try XCTUnwrap(handoff.routeDeadline)
        let firstArm = try XCTUnwrap(registry.ordinaryRouteDeadlineArmSnapshot())
        XCTAssertEqual(firstArm.ticketIdentity, deadline.identity)
        XCTAssertNotEqual(firstArm.armNonce, deadline.identity.deadlineNonce, "不能拿D nonce冒充arm")
        let rearmed = try XCTUnwrap(registry.rearmOutputOrdinaryRouteDeadline(firstArm))
        XCTAssertNotEqual(rearmed.arm, firstArm)
        XCTAssertNil(try registry.rearmOutputOrdinaryRouteDeadline(firstArm))
        fixture.clock.set(200)
        _ = try capturedResetRoot(registry)
        let inherited = try XCTUnwrap(registry.outputResourceContextSnapshot()?.resetInheritedRouteAvailabilityConstraint)
        XCTAssertEqual(inherited.ordinaryAbsolute?.ticketIdentity, deadline.identity)
        XCTAssertEqual(inherited.ordinaryAbsolute?.deadlineInstant, deadline.deadlineInstant)
        XCTAssertEqual(inherited.ordinaryAbsolute?.timerArmIdentity, rearmed.arm.armNonce)
        XCTAssertNil(rawOrdinaryRouteDeadlineArm(registry), "原pending ordinary arm须移入唯一draining约束")
        XCTAssertEqual(registry.ordinaryRouteDeadlineArmSnapshot()?.armNonce, rearmed.arm.armNonce,
            "公开投影须从唯一inherited约束回退读取")
        let inheritedRearm = try XCTUnwrap(registry.rearmOutputOrdinaryRouteDeadline(rearmed.arm))
        XCTAssertEqual(inheritedRearm.arm.ticketIdentity, deadline.identity)
        XCTAssertEqual(inheritedRearm.notAfterInstant, deadline.deadlineInstant)
        XCTAssertNotEqual(inheritedRearm.arm.armNonce, rearmed.arm.armNonce)
        XCTAssertNil(try registry.rearmOutputOrdinaryRouteDeadline(rearmed.arm))
        fixture.clock.set(300)
        _ = try capturedResetRoot(registry)
        let afterNewRoot = try XCTUnwrap(registry.outputResourceContextSnapshot()?.resetInheritedRouteAvailabilityConstraint)
        XCTAssertEqual(afterNewRoot.ordinaryAbsolute?.ticketIdentity, inherited.ordinaryAbsolute?.ticketIdentity)
        XCTAssertEqual(afterNewRoot.ordinaryAbsolute?.deadlineInstant, inherited.ordinaryAbsolute?.deadlineInstant)
        XCTAssertEqual(afterNewRoot.ordinaryAbsolute?.timerArmIdentity, inheritedRearm.arm.armNonce)
        XCTAssertEqual(afterNewRoot.carriedPostConfigurationStage, inherited.carriedPostConfigurationStage)
    }

    func testResetAtInheritedOrdinaryDeadlineImmediatelyPoisonsDuringIngressConsumption() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token),
              let deadline = handoff.routeDeadline else { return XCTFail("真实ordinary D缺失") }
        fixture.clock.set(deadline.deadlineInstant)
        _ = try capturedResetRoot(registry)
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true, "reset不能续杯已经到界的ordinary D")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner?.reason, .terminal)
    }

    func testRetainedResetBeginsConfigurationWithProofBindingLeaseAndRenewedWorkGroupAtomically() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        _ = try capturedResetRoot(registry)
        let preRoute = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        if let prepare = original.sourceTask {
            XCTAssertEqual(try registry.retireOutputControlRecord(prepare), .retired(followUp: nil))
        }
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: original.contextNonce,
            reason: .recovery, at: fixture.stable.acquisition.clock.read(), teardown: true))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(registry, stop)
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
        XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let teardown = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(registry.claimStart(teardown))
        XCTAssertNotNil(fixture.coordinator.completeTeardown(teardown, backend: fixture.lifecycle.backendIdentity,
            contextNonce: predecessor.contextNonce))
        XCTAssertEqual(try registry.retireOutputControlRecord(teardown), .retired(followUp: nil))
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
        let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let originalResource = try XCTUnwrap(registry.ownedResourceSnapshot())
        XCTAssertEqual(retained.phase, .pendingSuccessorLease)
        XCTAssertNil(try registry.issueOutputDrainProof(owner: owner, kind: .reset), "retained proof不能独立发行")
        let command = try XCTUnwrap(registry.beginRetainedOutputResetConfiguration(owner: owner,
            mandatorySuffix: 3_000_000_000))
        let configured = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let binding = try XCTUnwrap(configured.systemRecoveryBinding)
        XCTAssertEqual(registry.registeredOutputDrainProof(), .reset(binding.resetDrainProof))
        XCTAssertEqual(binding.resetPreRouteDeadlineTicket.identity, preRoute.ticketIdentity)
        XCTAssertEqual(configured.parentDeadline, retained.parentDeadline)
        XCTAssertEqual(configured.reservation.ownerGroup, retained.reservation.ownerGroup)
        XCTAssertNotEqual(configured.reservation.workGroup, retained.reservation.workGroup)
        XCTAssertEqual(command.group, configured.reservation.workGroup)
        guard case .lease(let session, let leaseID, let monitor, _) = originalResource.payload,
              case .lease(let nextSession, let nextLeaseID, let nextMonitor, _) = registry.ownedResourceSnapshot()?.payload else {
            return XCTFail("retained配置必须继续持有原lease/monitor")
        }
        XCTAssertEqual(nextSession, session)
        XCTAssertEqual(nextLeaseID, leaseID)
        XCTAssertEqual(nextMonitor, monitor)
        let categoryCompletion = try graphAudioCall(registry, lane: fixture.lane, command, .configuration(.categorySucceeded))
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.configurationProgress,
            .awaitingMultichannel(actualPolicy: .longFormAudio, preferredFailure: nil))
        XCTAssertNil(binding.inactiveConfigurationReceipt)
        XCTAssertNil(registry.phase(of: command))
        let multichannel = try XCTUnwrap(categoryCompletion.followUp)
        let multichannelRequest = try claimGraphAudioCall(registry, lane: fixture.lane, multichannel)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt,
            "SDK尚未返回不得签receipt")
        let multichannelCompletion = try completeGraphAudioCall(registry, lane: fixture.lane,
            multichannelRequest, .configuration(.multichannelCapability(true)))
        XCTAssertEqual(multichannelCompletion.disposition, .accepted)
        let receipt = try XCTUnwrap(registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt)
        XCTAssertEqual(receipt.actualPolicy, .longFormAudio)
        XCTAssertEqual(receipt.multichannelCapability, true)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: multichannelRequest.permit,
            result: .configuration(.multichannelCapability(true))), lane: fixture.lane)), .rejected, "原terminal只签一次receipt")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.systemRecoveryBinding?.inactiveConfigurationReceipt, receipt)
        XCTAssertNil(registry.phase(of: multichannel))
        XCTAssertNil(multichannelCompletion.followUp,
            "inactive reset configuration must not authorize automatic activation")
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        let configuredContext = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(registry,
            contextNonce: configuredContext.contextNonce))
        let activationCompletion = try graphAudioCall(registry, lane: fixture.lane, activation, .activation(nil))
        XCTAssertEqual(activationCompletion.disposition, .accepted)
        XCTAssertNotNil(activationCompletion.followUp, "原activate完成必须交付准确首sampler")
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.processReceipt?.identity.configurationGeneration, 2)
        XCTAssertNotNil(registry.postConfigurationRouteDeadlineSnapshot())
    }

    func testRetainedResetFinalCommandPreparationFailurePublishesNoProofBindingOrPhaseAndCleansOriginalGraph() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max - 256,
            initialNamespace: .controlTask)
        let fixture = try OutputGraphFixture(allocator: allocator)
        let registry = fixture.registry
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        _ = try capturedResetRoot(registry)
        if let prepare = original.sourceTask {
            XCTAssertEqual(try registry.retireOutputControlRecord(prepare), .retired(followUp: nil))
        }
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: original.contextNonce,
            reason: .recovery, at: fixture.stable.acquisition.clock.read(), teardown: true))
        let suspend = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let suspendSuspension = try claimGraphSuspend(registry, suspend)
        XCTAssertTrue(suspendSuspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        XCTAssertEqual(try registry.retireOutputControlRecord(suspend.task), .retired(followUp: nil))
        XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let teardown = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(registry.claimStart(teardown))
        XCTAssertNotNil(fixture.coordinator.completeTeardown(teardown, backend: fixture.lifecycle.backendIdentity,
            contextNonce: predecessor.contextNonce))
        XCTAssertEqual(try registry.retireOutputControlRecord(teardown), .retired(followUp: nil))
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))

        let originalReservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let previousPhase = try XCTUnwrap(registry.registeredAudioSessionPhase())
        let cycleControlTaskCount = 1 + ReservedCleanupStage.allCases.reduce(into: UInt64(0)) {
            if originalReservation[$1].consumed { $0 += 1 }
        }
        let lastValueBeforeCandidate = UInt64.max - cycleControlTaskCount
        while try allocator.next(in: .controlTask) != lastValueBeforeCandidate {}
        XCTAssertNil(try registry.beginRetainedOutputResetConfiguration(owner: owner,
            mandatorySuffix: 3_000_000_000), "最终command身份失败不能安装局部候选")

        let failed = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(failed.poisoned)
        XCTAssertEqual(failed.disposition, .releaseAfterTeardown)
        XCTAssertEqual(failed.owner?.reason, .terminal)
        XCTAssertNil(failed.systemRecoveryBinding)
        XCTAssertNil(failed.resetProof)
        XCTAssertNil(registry.registeredOutputDrainProof())
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.identity, previousPhase.identity,
            "局部phase候选不能覆盖原准确phase")
        XCTAssertEqual(registry.cleanupReservationSnapshot()?.ticket, originalReservation.ticket,
            "失败不能安装局部renewed cycle")

        let terminal = try XCTUnwrap(failed.owner)
        let monitor = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(fixture.coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        XCTAssertEqual(registry.ownedDeactivationDisposition(),
            .invalidatedByMediaServicesReset(mediaServicesEpoch: registry.executor.safetyIngress.snapshot.mediaServicesEpoch))
        let release = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        var runner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(runner)
        runner = nil
        XCTAssertTrue(registry.complete(release))
        let terminalTask = try XCTUnwrap(registry.outputCleanupOwnerTask(terminal))
        XCTAssertTrue(registry.complete(terminalTask))
        XCTAssertTrue(registry.releaseCleanupReservation(originalReservation.ticket))
        XCTAssertEqual(registry.occupancy.groups, 0)
        XCTAssertEqual(registry.occupancy.safetySlots, 0)
        XCTAssertEqual(registry.occupancy.reservedSafetySlots, 0)
    }

    func testResetCommitGenerationMismatchPoisonsWithoutCompletingPreRouteOrPublishingStage() throws {
        let allocator = PlaybackIdentityAllocator()
        let fixture = try ResetAcquiringOutputFixture(allocator: allocator)
        try fixture.configureAndHandoff()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(registry, contextNonce: context.contextNonce))
        let request = try claimGraphAudioCall(registry, lane: fixture.lane, activation)
        XCTAssertEqual(try allocator.next(in: .audioSessionConfigurationGeneration), 1)
        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, request, .activation(nil))
        XCTAssertEqual(completion.disposition, .failed)
        XCTAssertNil(completion.followUp)
        let failed = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(failed.poisoned)
        XCTAssertEqual(failed.owner?.reason, .terminal)
        XCTAssertEqual(failed.disposition, .releaseAfterTeardown)
        XCTAssertNotNil(registry.resetPreRouteDeadlineSnapshot(), "失败不能冒充commit完成pre-route")
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot())
        XCTAssertNil(registry.outputRouteObservationSnapshot())
        guard case .requiresDeactivate(.returnedSuccess(let call)) = registry.ownedDeactivationDisposition() else {
            return XCTFail("后继generation失败不能回滚原returnedSuccess清理责任")
        }
        XCTAssertEqual(call.record, activation)
    }

    func testPostConfigurationBoundaryClaimsTimeoutWithoutTimerAndRetainsOriginalSamplerRecord() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        try fixture.activateResetAndCommit()
        let registry = fixture.registry
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("缺少post pending") }
        let source = try XCTUnwrap(pending.sampler)
        XCTAssertNotNil(pending.ticket)
        fixture.clock.set(3_000_000_100)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.claim(source, lane: fixture.lane, family: .sampler)), .rejected)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.poisoned, "等于stage 3秒时，claim自身必须让timeout owner胜出")
        XCTAssertEqual(context.owner?.reason, .terminal)
        XCTAssertEqual(registry.phase(of: source), .terminal(.canceled))
        XCTAssertNil(pending.deadline)
        XCTAssertFalse(testRouteGate(registry: registry))
    }

    func testResetCommitActivationPublishesOneGenerationAndStableCASRebasesAndClearsBinding() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let binding = try XCTUnwrap(context.systemRecoveryBinding)
        let activation = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(registry, contextNonce: context.contextNonce),
            "inactive交接后必须由独立reset-purpose activation前进")
        let request = try claimGraphAudioCall(registry, lane: fixture.lane, activation)
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot(), "未返回的调用不能提升inactive候选")
        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, request, .activation(nil))
        XCTAssertEqual(completion.disposition, .accepted)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: request.permit,
            result: .activation(nil)), lane: fixture.lane)), .rejected, "同incarnation只能递增一次")
        XCTAssertEqual(registry.processAudioSessionReceiptSnapshot()?.identity.configurationGeneration, 1)
        XCTAssertNil(registry.resetPreRouteDeadlineSnapshot(), "准确commit success才完成pre-route票")
        XCTAssertNotNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("缺少post-config pending") }
        XCTAssertNil(pending.deadline, "reset post-config不能偷建ordinary绝对D")
        let observation = try XCTUnwrap(pending.ticket)
        XCTAssertEqual(observation.configurationTransitionIdentity, .reset(binding.incarnation.identity))
        let source = try XCTUnwrap(completion.followUp)
        XCTAssertEqual(pending.sampler, source)
        let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
        XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition, .accepted)
        let stability = try XCTUnwrap(registry.armOutputRouteStability(observation: observation))
        XCTAssertNotNil(stability.authority.postConfigurationStageIdentity)
        XCTAssertNil(try registry.commitOutputRouteStability(stability))
        fixture.clock.set(fixture.clock.read() + 120_000_000)
        let stable = try XCTUnwrap(registry.commitOutputRouteStability(stability))
        let rebased = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertNil(rebased.systemRecoveryBinding)
        XCTAssertNil(rebased.pendingReset)
        XCTAssertNotEqual(rebased.contextNonce, context.contextNonce)
        XCTAssertEqual(rebased.retainedRebase?.stableCommit, stable)
        XCTAssertNotNil(rebased.retainedRebase?.successorClaim)
        XCTAssertTrue(testRouteGate(registry: registry))
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: request.permit,
            result: .activation(nil)), lane: fixture.lane)), .rejected)
        XCTAssertEqual(registry.processAudioSessionReceiptSnapshot()?.identity.configurationGeneration, 1)
    }

    func testResetInactiveConfigurationHandsOffWithoutActivationOrRetiringPreRouteClock() throws {
        let fixture = try ResetAcquiringOutputFixture(freshUserPlayback: true)
        let registry = fixture.registry
        try fixture.acceptLease()
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let binding = try XCTUnwrap(original.resetAcquisitionBinding)
        let parent = try XCTUnwrap(original.parentDeadline)
        let category = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(contextNonce: original.contextNonce, parent: parent),
            "reset acquisition必须允许准确原proof/binding的inactive配置")
        let categoryCompletion = try graphAudioCall(registry, lane: fixture.lane, category, .configuration(.categorySucceeded))
        XCTAssertNil(registry.phase(of: category))
        let multichannel = try XCTUnwrap(categoryCompletion.followUp)
        let multichannelCompletion = try graphAudioCall(registry, lane: fixture.lane, multichannel,
            .configuration(.multichannelCapability(true)))
        XCTAssertEqual(multichannelCompletion.disposition, .accepted)
        XCTAssertNil(multichannelCompletion.followUp, "reset初次inactive配置等待真实handoff")
        XCTAssertNil(registry.phase(of: multichannel))
        XCTAssertNil(try registry.beginOutputAcquisitionActivation(contextNonce: original.contextNonce))
        XCTAssertNotNil(registry.registeredAudioSessionPhase()?.inactiveReceipt)
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        let before = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        fixture.clock.set(2_000_000_100)
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("inactive交接失败") }
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(context.phase, .pendingSuccessorLease)
        XCTAssertEqual(context.resetProof, binding.proof)
        XCTAssertNil(context.acquisitionDeadline)
        XCTAssertNil(registry.phase(of: fixture.acquire))
        XCTAssertNil(handoff.sampler)
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot(), "inactive交接不能提前提升权威generation")
        let phase = try XCTUnwrap(registry.registeredAudioSessionPhase())
        XCTAssertEqual(phase.incarnation?.drainProof, binding.proof)
        XCTAssertEqual(phase.incarnation?.baseConfigurationGeneration, 0)
        XCTAssertEqual(phase.identity.contextNonce, context.contextNonce)
        XCTAssertEqual(phase.resetBinding, binding.binding)
        let after = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(after.ticketIdentity, before.ticketIdentity)
        XCTAssertEqual(after.boundaryEffectiveElapsed, before.boundaryEffectiveElapsed)
        XCTAssertEqual(after.effectiveElapsed(at: fixture.clock.read()), 2_000_000_000)
        guard case .coldStart(let inherited) = context.parentDeadline else { return XCTFail("原parent丢失") }
        XCTAssertEqual(inherited.identity, fixture.parentIdentity)
        XCTAssertEqual(inherited.accumulatedEffectiveTime, 2_000_000_000)
    }

    func testInitialResetRootCannotUseOrdinaryAcquisitionAdmission() throws {
        let registry = ControlTaskRegistry(allocator: .init())
        _ = try capturedResetRoot(registry)
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(identity: .init(sessionIdentity: session, nonce: 1),
            kind: .coldStart, originInstant: 0, cap: 40_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        XCTAssertNil(try registry.beginOutputAcquisition(session: session, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000), "不能绕过真实reset proof与同parent边界")
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    // 首reset消费必须已经拥有有效票；不能等旧acquire或backend drain后重锚。
    func testFirstSessionResetMaterializesDeadlineBeforeDrainAndTransfersSameTicketToNewRoot() throws {
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let fixture = try AcquiringOutputFixture(audioLane: AudioSessionBlockingCallLane(sdk: sdk))
        let registry = fixture.registry
        let configuration = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(
            contextNonce: fixture.contextNonce, parent: fixture.parent))
        XCTAssertEqual(registry.phase(of: configuration), .queued)
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.configurationProgress, .awaitingLongForm)
        XCTAssertTrue(sdk.lock.withLock { sdk.calls.isEmpty }, "queued phase must not start an SDK call")
        let materializedIdentity = try registry.executor.sync {
            fixture.clock.set(200)
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in
                XCTFail("pending reset must materialize its deadline before executing the target")
            }
            let identity = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot()?.ticketIdentity)
            try authorizeGraphResetRecoveryClock(registry)
            fixture.clock.set(220)
            registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            fixture.clock.set(270)
            registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
            fixture.clock.set(300)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in
                XCTFail("pending interruption ingress must be folded before executing the target")
            }
            return identity
        }
        let first = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot(), "drain前必须有完整有效state")
        XCTAssertEqual(first.ticketIdentity, materializedIdentity)
        let binding = try XCTUnwrap(registry.outputResourceContextSnapshot()?.resetPreRouteBinding)
        XCTAssertEqual(first.accumulatedEffectiveTime, 50)
        XCTAssertEqual(first.runningSince, 300, "ended(false)不再是物理冻结")
        XCTAssertEqual(first.boundaryEffectiveElapsed, 12_000_000_000)
        XCTAssertNotNil(first.deadlineArm)
        XCTAssertNil(registry.registeredOutputDrainProof(), "首票不能伪造尚未完成的drain")
        registry.executor.sync {
            fixture.clock.set(400)
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in }
        }
        let next = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(next.ticketIdentity, first.ticketIdentity)
        XCTAssertEqual(next.accumulatedEffectiveTime, 150)
        XCTAssertEqual(next.boundaryEffectiveElapsed, first.boundaryEffectiveElapsed)
        XCTAssertNil(next.runningSince, "新的reset必须再次等待新epoch的用户操作")
        XCTAssertNil(next.deadlineArm)
        try authorizeGraphResetRecoveryClock(registry)
        let reauthorized = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(reauthorized.ticketIdentity, first.ticketIdentity)
        XCTAssertEqual(reauthorized.boundaryEffectiveElapsed, first.boundaryEffectiveElapsed)
        XCTAssertNotEqual(reauthorized.deadlineArm, first.deadlineArm,
            "新用户操作只能重新arm原边界，不能复用旧freeze generation")
        XCTAssertNotEqual(registry.outputResourceContextSnapshot()?.resetPreRouteBinding, binding)
        XCTAssertNil(try registry.freezeOutputResetPreRouteClock(binding), "旧binding永久无权")
        XCTAssertTrue(sdk.lock.withLock { sdk.calls.isEmpty }, "logical clock authorization must not invoke the SDK")
    }

    func testAcquisitionRejectsMissingOrUnpayableResetSuffixBeforeReservation() throws {
        for suffix: UInt64 in [0, 40_000_000_000, .max] {
            let registry = ControlTaskRegistry(allocator: .init())
            let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
            let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(
                identity: .init(sessionIdentity: session, nonce: 1), kind: .coldStart, originInstant: 0,
                cap: 40_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
            XCTAssertNil(try registry.beginOutputAcquisition(session: session, parent: parent,
                resetRecoveryMandatorySuffix: suffix))
            XCTAssertNil(registry.cleanupReservationSnapshot())
        }
    }

    func testLiveResetClockConsumesInterruptionOnlyWindowAndTimesOutDuringDrain() throws {
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        let fixture = try AcquiringOutputFixture(audioLane: AudioSessionBlockingCallLane(sdk: sdk))
        let registry = fixture.registry
        let configuration = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(
            contextNonce: fixture.contextNonce, parent: fixture.parent))
        XCTAssertEqual(registry.phase(of: configuration), .queued)
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.configurationProgress, .awaitingLongForm)
        XCTAssertTrue(sdk.lock.withLock { sdk.calls.isEmpty }, "queued phase must not start an SDK call")
        registry.executor.sync {
            fixture.clock.set(200)
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in }
        }
        try authorizeGraphResetRecoveryClock(registry)
        let first = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        registry.executor.sync {
            fixture.clock.set(220)
            registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            fixture.clock.set(270)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in }
        }
        let frozen = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(frozen.accumulatedEffectiveTime, 20)
        XCTAssertNil(frozen.runningSince)
        XCTAssertNil(frozen.deadlineArm)
        registry.executor.sync {
            fixture.clock.set(300)
            registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
            fixture.clock.set(320)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in }
        }
        let resumed = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(resumed.accumulatedEffectiveTime, 40)
        XCTAssertEqual(resumed.runningSince, 320)
        XCTAssertNotEqual(resumed.deadlineArm, first.deadlineArm)
        registry.executor.sync {
            fixture.clock.set(12_000_000_280)
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in }
        }
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true, "消费恰到界必须terminal赢，不能等drain")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.disposition, .releaseAfterTeardown)
        let terminalOwner = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
        XCTAssertEqual(terminalOwner.reason, .terminal)
        XCTAssertNotNil(registry.outputCleanupOwnerTask(terminalOwner), "到界必须安装或join准确父owner record")
        XCTAssertTrue(sdk.lock.withLock { sdk.calls.isEmpty }, "logical timeout must not fabricate a physical invocation")
    }

    func testFirstResetCheckedPreparationFailurePublishesNoPartialBindingAndKeepsOwnedLease() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max - 100)
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        let fixture = try AcquiringOutputFixture(registry: registry, clock: clock)
        let original = try XCTUnwrap(registry.ownedResourceSnapshot())
        while try allocator.next(in: .deadline) != .max {}
        registry.executor.sync {
            clock.set(200)
            registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            let result = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) { _ in
                XCTFail("身份准备失败不能执行目标")
            }
            if case .rejected = result {} else { XCTFail("必须拒绝失败CAS") }
        }
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .identitySpaceExhausted)
        XCTAssertNil(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertNil(registry.outputResourceContextSnapshot()?.resetPreRouteBinding)
        XCTAssertEqual(registry.ownedResourceSnapshot()?.contextNonce, original.contextNonce)
        XCTAssertEqual(registry.ownedResourceSnapshot()?.reservation, original.reservation)
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.contextNonce, fixture.contextNonce)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.safetyIngressPending)
    }

    func testResetClockSettlesOriginalParentAndTighteningPastElapsedPoisonsOwner() throws {
        let fixture = try ResetAcquiringOutputFixture(freshUserPlayback: true)
        let registry = fixture.registry
        let binding = try XCTUnwrap(registry.outputResourceContextSnapshot()?.resetAcquisitionBinding?.binding)
        XCTAssertTrue(registry.claimStart(fixture.acquire))
        fixture.clock.set(2_000_000_100)
        _ = try registry.freezeOutputResetPreRouteClock(binding)
        guard case .coldStart(let parent) = registry.outputResourceContextSnapshot()?.parentDeadline else {
            return XCTFail("原parent丢失")
        }
        XCTAssertEqual(parent.identity, fixture.parentIdentity)
        XCTAssertEqual(parent.accumulatedEffectiveTime, 2_000_000_000, "reset结算必须同步原parent，不能只更新边界副本")
        XCTAssertNil(parent.runningSince)
        let tightenedSuffix = parent.cap - 1_000_000_000
        XCTAssertNil(try registry.tightenOutputResetPreRouteBoundary(binding, mandatorySuffix: tightenedSuffix))
        let state = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(state.boundaryEffectiveElapsed, 1_000_000_000)
        XCTAssertEqual(state.mandatorySuffix, tightenedSuffix)
        XCTAssertEqual(state.accumulatedEffectiveTime, 2_000_000_000)
        XCTAssertNil(state.deadlineArm)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.poisoned, "收紧后已过界必须同CAS由timeout owner胜出")
        XCTAssertEqual(context.owner?.reason, .terminal)
        XCTAssertEqual(registry.phase(of: fixture.acquire), .cancelRequested, "running旧source仍join")
        XCTAssertTrue(registry.completeOutputAcquisitionWithoutLease(fixture.acquire))
    }

    func testResetBoundaryRejectsQueuedAcquireBeforeTimerAndKeepsExactNoInvocationProof() throws {
        let fixture = try ResetAcquiringOutputFixture(freshUserPlayback: true)
        let state = try XCTUnwrap(fixture.registry.resetPreRouteDeadlineSnapshot())
        fixture.clock.set(try XCTUnwrap(state.runningSince)
            + state.boundaryEffectiveElapsed - state.accumulatedEffectiveTime)
        XCTAssertFalse(fixture.registry.claimStart(fixture.acquire), "claim自身必须读唯一有效边界，不能等timer回调")
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.poisoned)
        XCTAssertEqual(context.owner?.reason, .terminal)
        XCTAssertEqual(context.acquisitionNoLeaseReceipt?.acquisitionTicket, fixture.acquire)
        XCTAssertEqual(context.acquisitionNoLeaseReceipt?.outcome, .canceledBeforeClaim)
        XCTAssertEqual(fixture.registry.phase(of: fixture.acquire), .terminal(.canceled))
    }

    func testResetWithoutFreshUserActionKeepsQueuedRecoveryBudgetParked() throws {
        let fixture = try ResetAcquiringOutputFixture()
        let before = try XCTUnwrap(fixture.registry.resetPreRouteDeadlineSnapshot())
        fixture.clock.set(fixture.clock.read() + before.boundaryEffectiveElapsed + 1)
        let after = try XCTUnwrap(fixture.registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(after.ticketIdentity, before.ticketIdentity)
        XCTAssertEqual(after.effectiveElapsed(at: fixture.clock.read()), 0)
        XCTAssertNil(after.runningSince)
        XCTAssertNil(after.deadlineArm)
        XCTAssertEqual(fixture.registry.phase(of: fixture.acquire), .queued)
        XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.poisoned == true,
            "manual-wait time cannot expire the effective recovery budget")
        XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        XCTAssertFalse(fixture.registry.executor.safetyIngress.snapshot.outputPermitPresent)
    }

    func testHandoffGenerationMismatchPoisonsOriginalOwnerWithoutPublishingCandidate() throws {
        let allocator = PlaybackIdentityAllocator()
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        let fixture = try AcquiringOutputFixture(registry: registry, clock: clock)
        _ = try fixture.configureAndActivate()
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        XCTAssertEqual(try allocator.next(in: .audioSessionConfigurationGeneration), 1)
        XCTAssertThrowsError(try registry.commitAcquisitionRelayAndContext(token))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.poisoned, "counter/base失配必须进入原资源sticky清理，不仅抛错后继续重试")
        XCTAssertEqual(context.disposition, .releaseAfterTeardown)
        XCTAssertEqual(context.owner?.reason, .terminal)
        XCTAssertNil(context.committedRelay)
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot())
        XCTAssertNil(registry.outputRouteObservationSnapshot())
        XCTAssertEqual(try allocator.next(in: .audioSessionConfigurationGeneration), 3, "不得回滚或校准counter")
    }

    func testHandoffConsumesOneGenerationAndReplayCannotConsumeAnother() throws {
        let allocator = PlaybackIdentityAllocator()
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        let fixture = try AcquiringOutputFixture(registry: registry, clock: clock)
        _ = try fixture.configureAndActivate()
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("交接失败") }
        XCTAssertEqual(registry.processAudioSessionReceiptSnapshot()?.identity.configurationGeneration, 1)
        guard case .rejected = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("旧token必须拒绝") }
        XCTAssertEqual(try allocator.next(in: .audioSessionConfigurationGeneration), 2)
    }

    func testCandidateConfigurationDoesNotConsumeAuthoritativeGeneration() throws {
        let allocator = PlaybackIdentityAllocator()
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        let fixture = try AcquiringOutputFixture(registry: registry, clock: clock)
        _ = try fixture.configureAndActivate()
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot())
        XCTAssertEqual(try allocator.next(in: .audioSessionConfigurationGeneration), 1,
            "候选只能持有base+1预期值，不能消耗权威generation域")
    }

    func testHandoffPreparationFailureDoesNotConsumeAuthoritativeGeneration() throws {
        let allocator = PlaybackIdentityAllocator()
        let clock = OutputTestClock(UInt64.max - 5_000_000_001)
        let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        let fixture = try AcquiringOutputFixture(registry: registry, clock: clock)
        _ = try fixture.configureAndActivate()
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        clock.set(UInt64.max - 2_000_000_000)
        XCTAssertThrowsError(try registry.commitAcquisitionRelayAndContext(token)) {
            XCTAssertEqual($0 as? PlaybackSafetyFailure, .clockOverflow)
        }
        XCTAssertEqual(registry.outputAcquisitionCommitSnapshot(), token)
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot())
        XCTAssertEqual(try allocator.next(in: .audioSessionConfigurationGeneration), 1,
            "交接准备失败必须发生在最后权威generation消费之前")
    }

    func testCanceledOrdinaryCandidateThenTwoResetIncarnationsCommitGenerationsOneAndTwoExactlyOnce() throws {
        let allocator = PlaybackIdentityAllocator()
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        let ordinary = try AcquiringOutputFixture(registry: registry, clock: clock)
        _ = try ordinary.configureAndActivate()
        let staleOrdinary = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot(), "普通候选尚未handoff，不能成为权威generation")

        _ = try capturedResetRoot(registry)
        XCTAssertEqual(try registry.commitAcquisitionRelayAndContext(staleOrdinary), .rejected,
            "reset后的普通候选票永久失权")
        let draining = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let session = draining.sessionIdentity
        let parent = try XCTUnwrap(draining.parentDeadline)
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let terminal = try XCTUnwrap(coordinator.begin(contextNonce: draining.contextNonce,
            reason: .stop, at: clock.read()))
        let monitor = try XCTUnwrap(coordinator.advance(owner: terminal))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let release = try XCTUnwrap(coordinator.advance(owner: terminal))
        var oldRunner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(oldRunner)
        oldRunner = nil
        XCTAssertTrue(registry.complete(release))
        guard case .reset(let firstProof) = try registry.issueOutputDrainProof(owner: terminal, kind: .reset) else {
            return XCTFail("普通候选原资源清空后必须签准确首reset proof")
        }
        XCTAssertEqual(firstProof.currentConfigurationGeneration, 0)
        let oldReservation = draining.reservation
        let terminalTask = try XCTUnwrap(registry.outputCleanupOwnerTask(terminal))
        XCTAssertTrue(registry.complete(terminalTask))
        XCTAssertTrue(registry.releaseCleanupReservation(oldReservation))

        let acquire = try XCTUnwrap(registry.beginResetOutputAcquisition(session: session, parent: parent,
            admission: .init(proof: firstProof, mandatorySuffix: 3_000_000_000,
                inheritedRouteAvailabilityConstraint: nil)))
        XCTAssertTrue(registry.claimStart(acquire))
        let acquiring = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let salt = try XCTUnwrap(ordinary.lane.makeEndpointSalt())
        XCTAssertNotNil(try registry.registerAudioSessionLease(acquire, salt: salt))
        let resetParent = try XCTUnwrap(registry.outputResourceContextSnapshot()?.parentDeadline)
        let firstCategory = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(
            contextNonce: acquiring.contextNonce, parent: resetParent))
        let firstCategoryCompletion = try graphAudioCall(registry, lane: ordinary.lane, firstCategory,
            .configuration(.categorySucceeded))
        XCTAssertNil(registry.phase(of: firstCategory))
        let firstMultichannel = try XCTUnwrap(firstCategoryCompletion.followUp)
        let firstConfigurationCompletion = try graphAudioCall(registry, lane: ordinary.lane, firstMultichannel,
            .configuration(.multichannelCapability(true)))
        XCTAssertEqual(firstConfigurationCompletion.disposition, .accepted)
        XCTAssertNil(firstConfigurationCompletion.followUp, "inactive reset配置等待准确handoff")
        XCTAssertNil(registry.phase(of: firstMultichannel))
        let firstRelay = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed = try registry.commitAcquisitionRelayAndContext(firstRelay) else {
            return XCTFail("首reset inactive交接失败")
        }
        let firstContext = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let firstActivation = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(registry,
            contextNonce: firstContext.contextNonce))
        let firstActivationRequest = try claimGraphAudioCall(registry, lane: ordinary.lane, firstActivation)
        let firstActivationCompletion = try completeGraphAudioCall(registry, lane: ordinary.lane, firstActivationRequest, .activation(nil))
        XCTAssertEqual(firstActivationCompletion.disposition, .accepted)
        XCTAssertNotNil(firstActivationCompletion.followUp)
        let firstReturned = AudioSessionBlockingCallReturned(permit: firstActivationRequest.permit, result: .activation(nil))
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(firstReturned, lane: ordinary.lane)), .rejected)
        XCTAssertEqual(registry.processAudioSessionReceiptSnapshot()?.identity.configurationGeneration, 1)
        XCTAssertNil(registry.phase(of: firstActivation))

        guard case .pending(let firstPending) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("首reset commit必须建立post getter")
        }
        let firstSample = try claimGraphRoute(registry, lane: ordinary.lane,
            observation: try XCTUnwrap(firstPending.ticket), source: try XCTUnwrap(firstPending.sampler))
        XCTAssertEqual(firstActivationCompletion.followUp, firstSample.source)
        XCTAssertEqual(try completeGraphRoute(registry, firstSample, snapshot: GraphRouteSnapshot.builtIn).disposition, .accepted)
        let firstStability = try XCTUnwrap(registry.armOutputRouteStability(observation: firstSample.observation))
        clock.set(firstStability.deadlineInstant)
        _ = try XCTUnwrap(registry.commitOutputRouteStability(firstStability))
        let firstRebase = try XCTUnwrap(registry.outputResourceContextSnapshot()?.retainedRebase)
        XCTAssertTrue(registry.seal(try XCTUnwrap(registry.outputResourceContextSnapshot()).reservation.workGroup))
        XCTAssertNotNil(try registry.renewOutputCycle(contextNonce: firstRebase.contextNonce),
            "inactive handoff消费旧conversion后必须先轮换完整work ticket")
        let firstClaim = try XCTUnwrap(firstRebase.successorClaim)
        let firstFactory = try XCTUnwrap(registry.claimOutputSuccessor(firstClaim))
        XCTAssertTrue(registry.claimStart(firstFactory))
        XCTAssertTrue(try registry.completeOutputFactory(firstFactory,
            candidate: OutputGraphPlaybackBackend(identity: try XCTUnwrap(
                registry.outputResourceContextSnapshot()?.candidateBackendIdentity))))
        XCTAssertEqual(try registry.retireOutputControlRecord(firstFactory), .retired(followUp: nil))

        let installed = try XCTUnwrap(registry.outputResourceContextSnapshot())
        _ = try capturedResetRoot(registry)
        if let prepare = installed.sourceTask {
            XCTAssertEqual(try registry.retireOutputControlRecord(prepare), .retired(followUp: nil))
        }
        let secondOwner = try XCTUnwrap(coordinator.begin(contextNonce: installed.contextNonce,
            reason: .recovery, at: clock.read(), teardown: true))
        let suspend = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let suspendSuspension = try claimGraphSuspend(registry, suspend)
        XCTAssertTrue(suspendSuspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(coordinator.advance(owner: secondOwner))
        XCTAssertTrue(registry.claimStart(retirement))
        guard case .backend(_, let lifecycle?, _, _, _) = registry.ownedResourceSnapshot()?.payload else {
            return XCTFail("第二incarnation前必须持有准确backend lifecycle")
        }
        XCTAssertTrue(coordinator.completeRetirement(retirement, lifecycle: lifecycle))
        XCTAssertEqual(try registry.retireOutputControlRecord(suspend.task), .retired(followUp: nil))
        XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let teardown = try XCTUnwrap(coordinator.advance(owner: secondOwner))
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(registry.claimStart(teardown))
        XCTAssertNotNil(coordinator.completeTeardown(teardown, backend: lifecycle.backendIdentity,
            contextNonce: predecessor.contextNonce))
        XCTAssertEqual(try registry.retireOutputControlRecord(teardown), .retired(followUp: nil))
        let secondOwnerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(secondOwner))
        XCTAssertTrue(registry.complete(secondOwnerTask))
        XCTAssertEqual(try registry.retireOutputControlRecord(secondOwnerTask), .retired(followUp: nil))

        let secondCategory = try XCTUnwrap(registry.beginRetainedOutputResetConfiguration(owner: secondOwner,
            mandatorySuffix: 3_000_000_000))
        let secondCategoryCompletion = try graphAudioCall(registry, lane: ordinary.lane, secondCategory,
            .configuration(.categorySucceeded))
        XCTAssertNil(registry.phase(of: secondCategory))
        let secondMultichannel = try XCTUnwrap(secondCategoryCompletion.followUp)
        let secondConfigurationCompletion = try graphAudioCall(registry, lane: ordinary.lane, secondMultichannel,
            .configuration(.multichannelCapability(true)))
        XCTAssertEqual(secondConfigurationCompletion.disposition, .accepted)
        XCTAssertNil(registry.phase(of: secondMultichannel))
        XCTAssertNil(secondConfigurationCompletion.followUp,
            "the second reset also needs a fresh current-epoch user action")
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        let secondConfiguredContext = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let secondActivation = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(registry,
            contextNonce: secondConfiguredContext.contextNonce))
        let secondActivationRequest = try claimGraphAudioCall(registry, lane: ordinary.lane, secondActivation)
        let secondActivationCompletion = try completeGraphAudioCall(registry, lane: ordinary.lane,
            secondActivationRequest, .activation(nil))
        XCTAssertEqual(secondActivationCompletion.disposition, .accepted)
        XCTAssertNotNil(secondActivationCompletion.followUp)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: secondActivationRequest.permit,
            result: .activation(nil)), lane: ordinary.lane)), .rejected)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(firstReturned, lane: ordinary.lane)), .rejected,
            "前一incarnation完整旧request不能在generation变化后复活")
        XCTAssertEqual(registry.processAudioSessionReceiptSnapshot()?.identity.configurationGeneration, 2)
    }

    func testResetAcquisitionAdmissionOwnsOriginalParentAndSingleEffectiveBoundaryState() throws {
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(clock: clock)
        let root = try capturedResetRoot(registry)
        let proof = try XCTUnwrap(registry.issueEmptyOutputResetDrainProof(root: root))
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        let parent = try registry.admitPlaybackRequest(requestID: UUID())
        guard case .coldStart(let admittedParent) = parent else {
            return XCTFail("fresh playback admission must supply its cold-start parent")
        }
        let session = admittedParent.identity.sessionIdentity
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        XCTAssertGreaterThan(admittedParent.cap, 32_000_000_000)
        guard admittedParent.cap > 32_000_000_000 else { throw ControlTaskRegistry.Failure.invalidGroup }
        let acquire = try XCTUnwrap(registry.beginResetOutputAcquisition(session: session, parent: parent,
            admission: .init(proof: proof, mandatorySuffix: 30_000_000_000, inheritedRouteAvailabilityConstraint: nil)),
            "reset-mode admission必须一次安装原parent、唯一边界及binding")
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let reset = try XCTUnwrap(context.resetAcquisitionBinding)
        guard case .coldStart(let currentParent) = context.parentDeadline,
              case .coldStart(let originalParent) = parent else { return XCTFail("必须保留原cold-start parent") }
        XCTAssertEqual(currentParent.identity, originalParent.identity)
        XCTAssertEqual(currentParent.originInstant, originalParent.originInstant)
        XCTAssertEqual(currentParent.cap, originalParent.cap)
        XCTAssertEqual(currentParent.runningSince, 100, "reset准入启动同一个parent的特例有效时钟")
        XCTAssertEqual(reset.proof, proof)
        let state = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(state.ticketIdentity, reset.preRouteTicket.identity)
        XCTAssertEqual(state.boundaryEffectiveElapsed, originalParent.cap - 30_000_000_000)
        XCTAssertEqual(state.runningSince, 100)
        XCTAssertNotNil(state.deadlineArm)
        XCTAssertNil(context.acquisitionDeadline, "acquire自己5秒必须从实际claim才启动")
        XCTAssertTrue(registry.claimStart(acquire))
        clock.set(1_000_000_100)
        let frozen = try XCTUnwrap(registry.freezeOutputResetPreRouteClock(reset.binding))
        XCTAssertEqual(frozen.accumulatedEffectiveTime, 1_000_000_000)
        XCTAssertNil(frozen.runningSince)
        XCTAssertNil(frozen.deadlineArm)
        clock.set(2_000_000_100)
        let tightened = try XCTUnwrap(registry.tightenOutputResetPreRouteBoundary(reset.binding, mandatorySuffix: 32_000_000_000))
        XCTAssertEqual(tightened.ticketIdentity, state.ticketIdentity)
        XCTAssertEqual(tightened.boundaryEffectiveElapsed, originalParent.cap - 32_000_000_000)
        XCTAssertEqual(tightened.accumulatedEffectiveTime, frozen.accumulatedEffectiveTime)
        XCTAssertNil(tightened.deadlineArm)
        let resumed = try XCTUnwrap(registry.resumeOutputResetPreRouteClock(reset.binding))
        XCTAssertEqual(resumed.runningSince, clock.read())
        XCTAssertNotEqual(resumed.deadlineArm, state.deadlineArm)
        let unchanged = try XCTUnwrap(registry.tightenOutputResetPreRouteBoundary(reset.binding, mandatorySuffix: 1))
        XCTAssertEqual(unchanged.boundaryEffectiveElapsed, resumed.boundaryEffectiveElapsed)
        XCTAssertEqual(unchanged.mandatorySuffix, 32_000_000_000)
    }

    func testInitialEmptyResetUsesMaterializedRootSourceAndAdmissionPermanentlyInvalidatesIt() throws {
        let registry = ControlTaskRegistry()
        let root = try capturedResetRoot(registry)
        let proof = try XCTUnwrap(registry.issueEmptyOutputResetDrainProof(root: root), "真正empty root必须有合法的明确物化来源")
        XCTAssertEqual(proof.resultingResourceShape, .noResources)
        XCTAssertNil(proof.drainedSessionIdentity)
        XCTAssertEqual(try registry.issueEmptyOutputResetDrainProof(root: root), proof)
        XCTAssertEqual(registry.occupancy.groups, 0)
        let group = try registry.createGroup(resource: .session(.init(sessionID: 1, requestID: UUID())))
        XCTAssertTrue(registry.seal(group))
        XCTAssertTrue(registry.releaseGroup(group))
        XCTAssertNil(try registry.issueEmptyOutputResetDrainProof(root: root), "admission之后即使再次nil也不能重造旧来源")
        let nextRoot = try capturedResetRoot(registry)
        XCTAssertNil(try registry.issueEmptyOutputResetDrainProof(root: root))
        XCTAssertNotNil(try registry.issueEmptyOutputResetDrainProof(root: nextRoot))
    }

    func testInitialEmptyResetCannotIgnoreUnclaimedLateOwnedLeaseResult() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        let root = try capturedResetRoot(fixture.registry)
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertNil(try fixture.registry.issueEmptyOutputResetDrainProof(root: root))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .rejected,
            "未接管准确owned结果仍然负责真实lease，不能拿当前owner=nil当空")
    }

    func testUncommittedAcquisitionReceiptCannotAdvanceResetProofCurrentGeneration() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot())
        registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: fixture.contextNonce, reason: .stop, at: 100))
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var runner: OwnedOutputResourceRunner? = try XCTUnwrap(registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertNotNil(runner)
        runner = nil
        XCTAssertTrue(registry.complete(release))
        guard case .reset(let proof) = try registry.issueOutputDrainProof(owner: owner, kind: .reset) else {
            return XCTFail("准确旧资源已清理，应签真实reset proof")
        }
        XCTAssertEqual(proof.currentConfigurationGeneration, 0, "未交接candidate receipt不是权威generation")
    }

    func testResetDoesNotReleaseLeaseWhileOldActivationStillRunning() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let reservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let activation = fixture.ticket
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, activation)
        XCTAssertTrue(fixture.registry.transferActivationDisposition(activation))
        fixture.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        let release = try fixture.registry.enqueueReservedCleanup(reservation.ticket, stage: .leaseRelease)
        XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(activation), .rejected)
        XCTAssertTrue(fixture.registry.transferActivationDisposition(activation))
        XCTAssertEqual(fixture.registry.ownedDeactivationDisposition(), .invalidatedByMediaServicesReset(mediaServicesEpoch: 1))
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .activation(nil)).disposition, .settled)
        XCTAssertNil(fixture.registry.phase(of: activation))
        XCTAssertEqual(fixture.registry.ownedDeactivationDisposition(), .invalidatedByMediaServicesReset(mediaServicesEpoch: 1))
        XCTAssertThrowsError(try fixture.registry.enqueueCleanupDeactivation(reservation.ticket))
        try stopOwnedMonitor(fixture.registry)
        XCTAssertNotNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
    }

    func testMediaResetCancelsQueuedDeactivationButJoinsRunningDeactivation() throws {
        for running in [false, true] {
            let fixture = try ActualAudioActivationFixture(kind: 0)
            let reservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
            let activation = fixture.ticket
            XCTAssertEqual(try graphAudioCall(fixture.registry, lane: fixture.lane, activation, .activation(nil)).disposition, .accepted)
            XCTAssertNil(fixture.registry.phase(of: activation))
            try stopOwnedMonitor(fixture.registry)
            let deactivate = try fixture.registry.enqueueCleanupDeactivation(reservation.ticket)
            let request = running ? try claimGraphAudioCall(fixture.registry, lane: fixture.lane, deactivate) : nil
            fixture.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            let release = try fixture.registry.enqueueReservedCleanup(reservation.ticket, stage: .leaseRelease)
            XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(deactivate, lane: fixture.lane)), .rejected)
            if running {
                XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
                XCTAssertEqual(try fixture.registry.retireOutputControlRecord(deactivate), .rejected)
                XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane,
                    XCTUnwrap(request), .deactivation(.succeeded)).disposition, .settled)
                XCTAssertNil(fixture.registry.phase(of: deactivate))
            } else {
                XCTAssertEqual(fixture.registry.phase(of: deactivate), .terminal(.canceled))
                XCTAssertEqual(try fixture.registry.retireOutputControlRecord(deactivate), .retired(followUp: nil))
            }
            XCTAssertEqual(fixture.registry.ownedDeactivationDisposition(), .invalidatedByMediaServicesReset(mediaServicesEpoch: 1))
            XCTAssertNotNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        }
    }

}
