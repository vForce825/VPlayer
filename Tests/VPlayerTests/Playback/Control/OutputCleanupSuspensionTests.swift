// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
@testable import VPlayerPlayback

final class OutputCleanupSuspensionTests: XCTestCase {
    func testGraphSuspensionRequiresOpaqueProofAndRejectsOriginalInvocationAfterPause() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let initial = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let prepare = try XCTUnwrap(initial.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let pause = try XCTUnwrap(fixture.coordinator.begin(contextNonce: initial.contextNonce,
            reason: .pause, at: registry.clock.nowNanoseconds))
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let originalSuspension = try claimGraphSuspend(registry, original)
        XCTAssertFalse(fixture.coordinator.completeSuspend(.init(suspendTicket: original,
            closeClaim: nil, directlyConfirmedRateZero: true, preparedPreserved: true)))
        XCTAssertFalse(registry.outputResourceContextSnapshot()?.suspendConfirmed == true)
        XCTAssertTrue(originalSuspension.complete(in: registry, preparedPreserved: true))
        XCTAssertFalse(originalSuspension.complete(in: registry, preparedPreserved: true))
        XCTAssertTrue(registry.finishOutputPause(owner: pause))

        _ = try XCTUnwrap(fixture.coordinator.begin(contextNonce: initial.contextNonce,
            reason: .stop, at: registry.clock.nowNanoseconds))
        let successor = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertNotEqual(successor, original)
        XCTAssertFalse(originalSuspension.complete(in: registry, preparedPreserved: true))
        XCTAssertFalse(registry.outputResourceContextSnapshot()?.suspendConfirmed == true)
        let successorSuspension = try claimGraphSuspend(registry, successor)
        XCTAssertTrue(successorSuspension.complete(in: registry, preparedPreserved: false))
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.suspendConfirmed == true)
    }

    func testRoutePauseAndInterruptionCausesRemainIndependentAcrossBothGetterPauseOrders() throws {
        for pauseFirst in [false, true] {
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
            let activation = try XCTUnwrap(registry.beginOutputReactivation(contextNonce: context.contextNonce, mandatorySuffix: 1_000_000_000))
            let request = try claimGraphAudioCall(registry, lane: fixture.lane, activation)
            fixture.clock.set(400)
            let completion = try completeGraphAudioCall(registry, lane: fixture.lane, request, .activation(nil))
            XCTAssertEqual(completion.disposition, .accepted)
            XCTAssertNil(registry.phase(of: activation))
            guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("getter缺失") }
            let claim = try claimGraphRoute(registry, lane: fixture.lane,
                observation: try XCTUnwrap(pending.ticket), source: try XCTUnwrap(pending.sampler))
            fixture.clock.set(500)
            if pauseFirst { XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .pause)), .acceptedWaiting) }
            XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot([])).disposition, .accepted)
            if !pauseFirst { XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .pause)), .acceptedWaiting) }
            XCTAssertEqual(registry.registeredAudioSessionPhase()?.reactivationState?.freezeCauses, [.routeUnavailable, .userPause])
            fixture.clock.set(600)
            registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            XCTAssertEqual(registry.registeredAudioSessionPhase()?.reactivationState?.freezeCauses, [.routeUnavailable, .userPause, .systemInterruption])
            XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)), .acceptedWaiting)
            XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
            XCTAssertEqual(registry.registeredAudioSessionPhase()?.reactivationState?.freezeCauses, [.routeUnavailable, .systemInterruption])
            fixture.clock.set(700)
            registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
            let next = try XCTUnwrap(registry.beginOutputReactivation(contextNonce: context.contextNonce, mandatorySuffix: 1_000_000_000))
            XCTAssertEqual(registry.registeredAudioSessionPhase()?.reactivationState?.freezeCauses, [.routeUnavailable])
            XCTAssertNil(registry.registeredAudioSessionPhase()?.reactivationState?.cutoffArmTicket)
            _ = try claimGraphAudioCall(registry, lane: fixture.lane, next)
        }
    }

    func testUnknownRouteHintCannotFreezeParentWhenRealUserPauseResumesWithActiveReceipt() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        _ = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        let active = registry.outputResourceContextSnapshot()?.sessionReceipts?.active
        fixture.clock.set(200)
        XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .pause)), .acceptedWaiting)
        fixture.clock.set(300)
        XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)), .acceptedWaiting)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionReceipts?.active, active)
        guard case .coldStart(let parent) = registry.outputResourceContextSnapshot()?.parentDeadline else { return XCTFail("parent缺失") }
        XCTAssertEqual(parent.accumulatedEffectiveTime, 100)
        XCTAssertNil(parent.runningSince, "普通cold/user-resume须有typed available才能起算，unknown不是运行授权")
    }

    func testEarlyResumeBeforeProofIsDeliveredByLastNonAudioOwnerRetirement() throws {
        let (fixture, ownerTask) = try quiescentResumeWaitingForOwner()
        let registry = fixture.registry
        XCTAssertFalse(registry.retire(ownerTask), "正式图内末个owner不能由Bool路径丢弃后继")
        guard case .retired(let followUp) = try registry.retireOutputControlRecord(ownerTask) else {
            return XCTFail("准确旧owner必须退休")
        }
        let source = try XCTUnwrap(followUp, "早于proof的用户意图必须由末个非audio原record的CAS交付")
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .rejected)
        _ = try claimGraphAudioCall(registry, lane: fixture.lane, source)
    }

    func testProofLastSettlesOriginalDrainedShapeAndDeliversOneReactivationWithoutSecondUserAction() throws {
        let (fixture, ownerTask) = try quiescentResumeWaitingForOwner(issueProof: false)
        let registry = fixture.registry
        let owner = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
        XCTAssertNil(registry.registeredOutputDrainProof())
        guard case .settled(let proof, let followUp) = registry.settleOutputInterruptionDrain(owner: owner) else {
            return XCTFail("最后到达的真实drain proof也必须同CAS安装后继")
        }
        let source = try XCTUnwrap(followUp)
        XCTAssertEqual(registry.registeredOutputDrainProof(), .interruption(proof))
        XCTAssertEqual(registry.settleOutputInterruptionDrain(owner: owner), .settled(proof: proof, followUp: nil),
            "重复settle只确认原proof，不能重复交付后继")
        _ = try claimGraphAudioCall(registry, lane: fixture.lane, source)
    }

    func testProofLastPreparationFailuresPublishNeitherProofNorNewCycleAndCloseCellImmediately() throws {
        for identityFailure in [false, true] {
            let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 1000, initialNamespace: .nonce)
            let (fixture, ownerTask) = try quiescentResumeWaitingForOwner(issueProof: false, allocator: allocator)
            let registry = fixture.registry
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(context.owner)
            XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
            if identityFailure {
                var last = try allocator.next(in: .nonce)
                while last < UInt64.max - 1 { last = try allocator.next(in: .nonce) }
            } else { fixture.stable.acquisition.clock.set(UInt64.max) }
            XCTAssertEqual(registry.settleOutputInterruptionDrain(owner: owner), .rejected)
            XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure,
                identityFailure ? .identitySpaceExhausted : .clockOverflow)
            XCTAssertEqual(allocator.isExhausted, identityFailure)
            XCTAssertNil(registry.registeredOutputDrainProof())
            XCTAssertNil(registry.outputResourceContextSnapshot()?.interruptionProof)
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.reservation, context.reservation)
            XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
            XCTAssertNotNil(registry.ownedResourceSnapshot())
        }
    }

    func testCombinedAudioRetirementLetsResumePrepareOneAttemptWithoutRevivingOriginalRecord() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        let previous = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        fixture.clock.set(200)
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        fixture.clock.set(300)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
        let request = try userControlRequest(registry, kind: .resume)
        XCTAssertNil(registry.phase(of: previous), "原activation已在组合完成交付sampler时准确退休")
        guard case .acceptedAndPrepared(let source) = registry.performOutputUserControl(request) else {
            return XCTFail("没有待join的旧audio record时，resume本CAS直接交付唯一新attempt")
        }
        XCTAssertNil(registry.executor.safetyIngress.snapshot.failure)
        guard case .activate(.reactivateConfiguredGeneration, _, _, _) = registry.registeredAudioSessionPhase()?.policy else {
            return XCTFail("resume同CAS必须消费真实用户意图并准备attempt")
        }
        XCTAssertEqual(registry.postConfigurationRouteDeadlineSnapshot()?.runningSince, 300)
        XCTAssertEqual(try registry.retireOutputControlRecord(previous), .rejected, "原record只能退休一次")
        XCTAssertEqual(registry.performOutputUserControl(request), .acceptedWaiting, "重复resume只保留原queued attempt")
        _ = try claimGraphAudioCall(registry, lane: fixture.lane, source)
    }

    func testRepeatedReadyResumeDoesNotReplaceQueuedAttemptOrFailClosed() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        let previous = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        XCTAssertNil(registry.phase(of: previous), "组合完成已退休此准确原票")
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
        let request = try userControlRequest(registry, kind: .resume)
        guard case .acceptedAndPrepared(let source) = registry.performOutputUserControl(request) else {
            return XCTFail("首resume应准备真实attempt")
        }
        let phase = registry.registeredAudioSessionPhase()
        let freeze = registry.executor.safetyIngress.snapshot.freezeGeneration
        XCTAssertEqual(registry.performOutputUserControl(request), .acceptedWaiting)
        XCTAssertNil(registry.executor.safetyIngress.snapshot.failure)
        XCTAssertEqual(registry.registeredAudioSessionPhase(), phase)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.freezeGeneration, freeze)
        XCTAssertFalse(try XCTUnwrap(registry.outputResourceContextSnapshot()).userResumeRequested,
            "准确proof已消费且原attempt仍在途时，重复resume不能挂成待消费意图")
        _ = try claimGraphAudioCall(registry, lane: fixture.lane, source)
    }

    func testNoProofResumeSurvivesRealInFlightAcquisitionCallRetirementWithoutReplacingAttempt() throws {
        let fixture = try AcquiringOutputFixture()
        let registry = fixture.registry
        let category = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(
            contextNonce: fixture.contextNonce, parent: fixture.parent))
        let originalPhase = try XCTUnwrap(registry.registeredAudioSessionPhase())
        let call = try claimGraphAudioCall(registry, lane: fixture.lane, category)
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))

        XCTAssertNil(registry.registeredOutputDrainProof())
        XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)),
            .acceptedWaiting)
        XCTAssertTrue(try XCTUnwrap(registry.outputResourceContextSnapshot()).userResumeRequested,
            "真实配置调用在途不能冒充恢复授权并吞掉无proof的resume意图")
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)

        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, call,
            .configuration(.categorySucceeded))
        XCTAssertNil(registry.phase(of: category), "真实SDK返回必须退休准确原record")
        XCTAssertNotNil(completion.followUp, "配置链只可继续原attempt的下一真实步骤")
        let currentPhase = try XCTUnwrap(registry.registeredAudioSessionPhase())
        XCTAssertEqual(currentPhase.configurationAttempt, originalPhase.configurationAttempt,
            "无proof resume不能伪造或替换配置attempt")
        XCTAssertTrue(try XCTUnwrap(registry.outputResourceContextSnapshot()).userResumeRequested,
            "原在途调用退休后，尚未被proof消费的resume意图不能丢失")
        XCTAssertNil(registry.registeredOutputDrainProof())
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
    }

    func testReadyProofUserResumePreparesExactAttemptInSameCASAndSDKConsumesStage() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        let previous = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        XCTAssertNil(registry.phase(of: previous), "组合完成已退休此准确原票")
        fixture.clock.set(200)
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        fixture.clock.set(300)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
        let request = try userControlRequest(registry, kind: .resume)
        guard case .acceptedAndPrepared(let source) = registry.performOutputUserControl(request) else {
            return XCTFail("真实当前post proof已ready时resume必须同CAS发行准确attempt")
        }
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionState, .ended(shouldResume: false))
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.interruptionVeto)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.routeObservationGateOpen)
        XCTAssertEqual(registry.postConfigurationRouteDeadlineSnapshot()?.runningSince, 300)
        XCTAssertEqual(registry.postConfigurationRouteDeadlineSnapshot()?.budget.accumulatedEffectiveTime, 100)
        let sdkRequest = try claimGraphAudioCall(registry, lane: fixture.lane, source)
        fixture.clock.set(400)
        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, sdkRequest, .activation(nil))
        XCTAssertEqual(completion.disposition, .accepted)
        XCTAssertEqual(registry.postConfigurationRouteDeadlineSnapshot()?.effectiveElapsed(at: 400), 200)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionReceipts?.active?.configurationGeneration, 1)
    }

    func testUserPauseAtPostStageBoundaryCannotFreezeAwayTimeout() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        _ = try fixture.activateResetAndCommit()
        fixture.clock.set(3_000_000_100)
        let request = try userControlRequest(fixture.registry, kind: .pause)
        XCTAssertEqual(fixture.registry.performOutputUserControl(request), .rejected)
        XCTAssertTrue(fixture.registry.outputResourceContextSnapshot()?.poisoned == true,
            "恰到界时pause不能冻结已经耗尽的stage")
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.owner?.reason, .terminal)
        XCTAssertFalse(fixture.registry.executor.safetyIngress.snapshot.userPaused, "终态胜出，不半提交pause意图")
    }

    func testUserFreezeIdentityFailurePublishesNoPartialIntentOrClockAndUsesTerminalHook() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 1, initialNamespace: .freezeGeneration)
        let fixture = try StableOutputFixture(allocator: allocator)
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let request = try userControlRequest(registry, kind: .pause)
        XCTAssertEqual(registry.performOutputUserControl(request), .rejected)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .identitySpaceExhausted)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.userPaused)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.parentDeadline, context.parentDeadline)
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.reservation, context.reservation)
        XCTAssertNotNil(registry.ownedResourceSnapshot())
    }

    func testStaleUserResumeCannotCrossOwnerEpochOrResetBinding() throws {
        for supersession in 0..<3 {
            let fixture = try StableOutputFixture()
            let registry = fixture.registry
            XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .pause)), .acceptedWaiting)
            let request = try userControlRequest(registry, kind: .resume)
            switch supersession {
            case 0:
                _ = try OutputCleanupCoordinator(registry: registry).begin(contextNonce: request.contextNonce,
                    reason: .recovery, at: fixture.acquisition.clock.read())
            case 1:
                registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
                registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
            default: _ = try capturedResetRoot(registry)
            }
            XCTAssertEqual(registry.performOutputUserControl(request), .rejected)
            XCTAssertTrue(registry.executor.safetyIngress.snapshot.userPaused)
        }
    }

    func testEarlyUserResumeIsAcceptedBeforeDrainProofWithoutForgingEndedOrActivation() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
        let request = try userControlRequest(registry, kind: .resume)
        XCTAssertNil(registry.registeredOutputDrainProof())
        XCTAssertEqual(registry.performOutputUserControl(request), .acceptedWaiting)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionState, .ended(shouldResume: false))
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto,
            "无当前proof的resume只能记录意图，不能清除物理veto")
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        XCTAssertNil(try registry.beginOutputReactivation(contextNonce: request.contextNonce, mandatorySuffix: 1_000_000_000))
        XCTAssertEqual(registry.occupancy.safetySlots, 0, "接受意图不伪造proof或提前调SDK")
    }

    func testUserPausePersistsAcrossEndedAndResumeDuringBeganClearsOnlyPause() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let pause = try userControlRequest(registry, kind: .pause)
        let active = registry.outputResourceContextSnapshot()?.sessionReceipts?.active
        XCTAssertEqual(registry.performOutputUserControl(pause), .acceptedWaiting)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.userPaused)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.readinessOpen)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.routeObservationGateOpen,
            "普通用户pause保留真实stable route，rate-0 prepare不能被错误迫停")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionReceipts?.active, active)
        let frozen = registry.executor.safetyIngress.snapshot.freezeGeneration
        XCTAssertEqual(registry.performOutputUserControl(pause), .acceptedWaiting)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.freezeGeneration, frozen, "重复pause不能换freeze identity")
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.routeObservationGateOpen,
            "真实系统中断仍立即撤销route权威")
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.userPaused, "系统ended不能取消真实用户pause")
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.routeObservationGateOpen,
            "ended本身不能重新打开route门")
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)), .acceptedWaiting)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.userPaused)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionState, .began)
    }

    func testOrdinaryReactivationUsesRealQuiescentProofAndCreatesOneDeadlineAtAttemptAdmission() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let initial = try XCTUnwrap(registry.outputResourceContextSnapshot())
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        _ = registry.outputResourceContextSnapshot()
        if let prepare = initial.sourceTask { XCTAssertEqual(try registry.retireOutputControlRecord(prepare), .retired(followUp: nil)) }
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: initial.contextNonce, reason: .recovery,
            at: fixture.stable.acquisition.clock.read(), teardown: false))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(registry, stop)
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        guard case .settled(let proof, let followUp) = registry.settleOutputInterruptionDrain(owner: owner) else { return XCTFail("真实Q必须发行普通proof") }
        XCTAssertNil(followUp, "began时只能登记proof，不能激活")
        XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
        XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
        XCTAssertNil(registry.ordinaryRouteDeadlineArmSnapshot())
        XCTAssertNil(try registry.beginOutputReactivation(contextNonce: initial.contextNonce, mandatorySuffix: 1_000_000_000))
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        let source = try XCTUnwrap(registry.beginOutputReactivation(contextNonce: initial.contextNonce, mandatorySuffix: 1_000_000_000))
        let arm = try XCTUnwrap(registry.ordinaryRouteDeadlineArmSnapshot())
        XCTAssertEqual(arm.ticketIdentity.deadlineAnchorInstant, fixture.stable.acquisition.clock.read())
        let phase = try XCTUnwrap(registry.registeredAudioSessionPhase())
        XCTAssertEqual(phase.currentReactivationProof, .interruption(proof))
        XCTAssertEqual(phase.reactivationState?.ticket.committedGeneration, 1)
        let request = try claimGraphAudioCall(registry, lane: fixture.lane, source)
        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, request, .activation(nil))
        XCTAssertEqual(completion.disposition, .accepted)
        XCTAssertEqual(registry.ordinaryRouteDeadlineArmSnapshot(), arm)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionReceipts?.active?.configurationGeneration, 1)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .quiescentBackend)
    }

    func testPostConfigurationReactivationResumesOriginalStageBeforeSDKAndPreservesGeneration() throws {
        let fixture = try ResetAcquiringOutputFixture()
        try fixture.configureAndHandoff()
        let previousActivation = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        XCTAssertNil(registry.phase(of: previousActivation), "组合完成已退休此准确原票")
        let before = try XCTUnwrap(registry.postConfigurationRouteDeadlineSnapshot())
        fixture.clock.set(200)
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        fixture.clock.set(300)
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertNil(registry.postConfigurationRouteDeadlineSnapshot()?.runningSince)
        let reactivation = try XCTUnwrap(registry.beginOutputReactivation(contextNonce: context.contextNonce,
            mandatorySuffix: 1_000_000_000))
        let during = try XCTUnwrap(registry.postConfigurationRouteDeadlineSnapshot())
        XCTAssertEqual(during.budget.stageIdentity, before.budget.stageIdentity)
        XCTAssertEqual(during.budget.accumulatedEffectiveTime, 100)
        XCTAssertEqual(during.runningSince, 300)
        let budget = try XCTUnwrap(registry.registeredAudioSessionPhase()?.reactivationState)
        XCTAssertEqual(budget.basePhase, .awaitingActivation)
        XCTAssertNotNil(budget.cutoffArmTicket)
        let request = try claimGraphAudioCall(registry, lane: fixture.lane, reactivation)
        fixture.clock.set(400)
        let completion = try completeGraphAudioCall(registry, lane: fixture.lane, request, .activation(nil))
        XCTAssertEqual(completion.disposition, .accepted)
        let after = try XCTUnwrap(registry.postConfigurationRouteDeadlineSnapshot())
        XCTAssertEqual(after.budget.stageIdentity, before.budget.stageIdentity)
        XCTAssertEqual(after.effectiveElapsed(at: 400), 200, "setActive调用必须消耗同stage")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionReceipts?.process.identity.configurationGeneration, 1)
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.reactivationState?.basePhase, .activatedAwaitingFirstProgress)
        XCTAssertNil(registry.registeredAudioSessionPhase()?.reactivationState?.cutoffArmTicket)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: request.permit,
            result: .activation(nil)), lane: fixture.lane)), .rejected)
    }

    func testQuiescentAndTornDownSuccessorRenewFailurePreservesUnusedFinalOwnerAndCompletesCleanup() throws {
        for tornDown in [false, true] {
            for exhaustedBeforeCall in [false, true] {
                // 真实admission先完成lease/config/activation/route/factory，再只耗尽本用例针对的身份域。
                let exhaustedNamespace: PlaybackIdentityNamespace = exhaustedBeforeCall ? .activation : .controlTask
                let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 256,
                    initialNamespace: exhaustedNamespace)
                let fixture = try OutputGraphFixture(allocator: allocator)
                let registry = fixture.registry
                let installed = try XCTUnwrap(registry.outputResourceContextSnapshot())
                let prepare = try XCTUnwrap(installed.sourceTask)
                XCTAssertTrue(registry.claimStart(prepare))
                XCTAssertTrue(registry.completeOutputPrepare(prepare))
                XCTAssertNil(registry.phase(of: prepare), "成功prepare由typed completion消费原record")
                let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
                let backend = fixture.lifecycle.backendIdentity
                let lifecycle = fixture.lifecycle
                let coordinator = OutputCleanupCoordinator(registry: registry)
                let recovery = try XCTUnwrap(coordinator.begin(contextNonce: installed.contextNonce,
                    reason: .recovery, at: 100, teardown: tornDown))
                let ordinaryOwner = try XCTUnwrap(registry.outputCleanupOwnerTask(recovery))
                XCTAssertNotEqual(ordinaryOwner, reservation.task(for: .owner))
                let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
                let stopSuspension = try claimGraphSuspend(registry, stop)
                XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
                let retirement = try XCTUnwrap(coordinator.advance(owner: recovery))
                XCTAssertTrue(registry.claimStart(retirement))
                XCTAssertTrue(coordinator.completeRetirement(retirement, lifecycle: lifecycle))
                XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
                XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
                if tornDown {
                    let teardown = try XCTUnwrap(coordinator.advance(owner: recovery))
                    let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
                    XCTAssertTrue(registry.claimStart(teardown))
                    XCTAssertNotNil(coordinator.completeTeardown(teardown, backend: backend, contextNonce: predecessor.contextNonce))
                    XCTAssertEqual(try registry.retireOutputControlRecord(teardown), .retired(followUp: nil))
                }
                XCTAssertTrue(registry.complete(ordinaryOwner))
                XCTAssertEqual(try registry.retireOutputControlRecord(ordinaryOwner), .retired(followUp: nil))
                let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
                XCTAssertEqual(retained.phase, tornDown ? .pendingSuccessorLease : .quiescentBackend)
                XCTAssertNil(registry.phase(of: reservation.task(for: .owner)))
                if exhaustedBeforeCall {
                    while !allocator.isExhausted { _ = try? allocator.next(in: .activation) }
                } else {
                    while try allocator.next(in: .controlTask) != UInt64.max {}
                }
                XCTAssertNil(try? registry.renewOutputCycle(contextNonce: retained.contextNonce))
                XCTAssertEqual(registry.cleanupReservationSnapshot()?.ticket, reservation.ticket)
                let failed = try XCTUnwrap(registry.outputResourceContextSnapshot())
                XCTAssertTrue(failed.poisoned)
                XCTAssertEqual(failed.budget?.anchorInstant, 100, "失败不续杯，保留首停止/清理anchor")
                let terminal = try XCTUnwrap(failed.owner)
                XCTAssertEqual(registry.outputCleanupOwnerTask(terminal), reservation.task(for: .owner))
                if !tornDown {
                    let teardown = try XCTUnwrap(coordinator.advance(owner: terminal))
                    let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
                    XCTAssertTrue(registry.claimStart(teardown))
                    XCTAssertNotNil(coordinator.completeTeardown(teardown, backend: backend, contextNonce: predecessor.contextNonce))
                }
                let monitor = try XCTUnwrap(coordinator.advance(owner: terminal))
                XCTAssertTrue(registry.claimStart(monitor))
                XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
                let deactivate = try XCTUnwrap(coordinator.advance(owner: terminal))
                XCTAssertEqual(try graphAudioCall(registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
                let release = try XCTUnwrap(coordinator.advance(owner: terminal))
                var runner = registry.claimOwnedResourceReleaseRunner(release)
                XCTAssertNotNil(runner)
                runner = nil
                XCTAssertTrue(registry.complete(release))
                XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
                XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
                XCTAssertEqual(registry.occupancy.groups, 0)
                XCTAssertEqual(registry.occupancy.safetySlots, 0)
                XCTAssertEqual(registry.occupancy.reservedSafetySlots, 0)
            }
        }
    }

    func testTwoRealQuiescentReprepareCyclesUseFreshStableWithoutSigningUnusedSuccessorClaim() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max - 256, initialNamespace: .nonce)
        let fixture = try OutputGraphFixture(allocator: allocator)
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let semantic = try XCTUnwrap(fixture.stable.stable.authority.semanticIdentity)
        let backend = fixture.lifecycle.backendIdentity
        var lifecycle = fixture.lifecycle
        for cycle in 1...2 {
            let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
            XCTAssertTrue(registry.claimStart(prepare))
            XCTAssertTrue(registry.completeOutputPrepare(prepare))
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let original = try XCTUnwrap(registry.cleanupReservationSnapshot())
            let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
                reason: .recovery, at: UInt64(cycle), teardown: false))
            let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
            let stopSuspension = try claimGraphSuspend(registry, stop)
            XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
            let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
            XCTAssertTrue(registry.claimStart(retirement))
            XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: lifecycle))
            XCTAssertNil(try registry.renewOutputCycle(contextNonce: context.contextNonce), "准确旧record尚在，不得轮换")
            XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
            XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
            let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
            XCTAssertTrue(registry.complete(ownerTask))
            XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
            let renewed = try XCTUnwrap(registry.renewOutputCycle(contextNonce: context.contextNonce))
            XCTAssertNotEqual(renewed, original.ticket)
            XCTAssertEqual(renewed.ownerGroup, original.ticket.ownerGroup)
            XCTAssertThrowsError(try registry.enqueue(group: original.ticket.workGroup, slot: .prepare, policy: .routeSpeculativeRateZero))
            XCTAssertThrowsError(try registry.enqueueReservedCleanup(original.ticket, stage: .owner))
            guard case .open(let open) = registry.outputRouteObservationSnapshot() else {
                return XCTFail("第\(cycle)轮Q必须保留准确route authority供真实getter重验")
            }
            clock.set(clock.read() + 10)
            registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                monitorLifecycle: open.monitorLifecycle, notificationRevision: open.routeObservationRevision + 1,
                reasonBits: 1, topologyChangeHint: false, outputConfigurationChanged: false,
                observedRoute: semantic))
            guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else {
                return XCTFail("第\(cycle)轮Q必须建立新pending getter")
            }
            let sample = try claimGraphRoute(registry, lane: fixture.lane, observation: try XCTUnwrap(pending.ticket),
                source: try XCTUnwrap(pending.sampler))
            XCTAssertTrue(try completeGraphRoute(registry, sample, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
            let stability = try XCTUnwrap(registry.armOutputRouteStability(observation: sample.observation))
            clock.set(stability.deadlineInstant)
            let freshStable = try XCTUnwrap(registry.commitOutputRouteStability(stability))
            if cycle == 2 {
                while try allocator.next(in: .nonce) != UInt64.max - 1 {}
            }
            let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
                stableCommit: freshStable, owner: owner),
                "Q在只剩一个nonce时只能换context身份，不能额外签无用途initialRetry")
            XCTAssertNil(rebase.successorClaim)
            let next = try XCTUnwrap(registry.reprepareQuiescentOutput(rebase), "Q必须用同backend及真实rebase建立新rate-0 prepare")
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.sourceTask, next)
            guard case .backend(let identity, let newLifecycle, _, _, _) = registry.ownedResourceSnapshot()?.payload else { return XCTFail("必须保留准确backend") }
            XCTAssertEqual(identity, backend)
            XCTAssertNotEqual(newLifecycle, lifecycle)
            lifecycle = try XCTUnwrap(newLifecycle)
            XCTAssertEqual(registry.occupancy.groups, 2)
            XCTAssertEqual(registry.occupancy.reservedSafetySlots, 8)
        }
    }

    func testCompletedPauseUpgradedBeforeOwnerFinishCreatesNewSuspendAndBudgetAnchor() throws {
        let fixture = try OutputGraphFixture()
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let prepare = try XCTUnwrap(context.sourceTask)
        XCTAssertTrue(fixture.registry.claimStart(prepare))
        XCTAssertTrue(fixture.registry.completeOutputPrepare(prepare),
            "pause receipt只能在原真实producer终态后确认drain")
        _ = try fixture.coordinator.begin(contextNonce: context.contextNonce, reason: .pause, at: 10)
        let old = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
        let oldSuspension = try claimGraphSuspend(fixture.registry, old)
        XCTAssertTrue(oldSuspension.complete(in: fixture.registry, preparedPreserved: true))
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce, reason: .stop, at: 20))
        let updated = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertNotEqual(updated.suspend?.task, old.task, "只有仍在途stop可join；已完成pause不可复用success")
        XCTAssertEqual(updated.budget?.anchorInstant, 20)
        XCTAssertEqual(try fixture.coordinator.advance(owner: owner), updated.suspend?.task)
    }

    func testRealQuiescentInterruptionProofSurvivesEndedAndNextBeganRevokesIt() throws {
        let fixture = try OutputGraphFixture()
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .recovery, at: 10, teardown: false))
        XCTAssertNil(try fixture.registry.issueOutputDrainProof(owner: owner, kind: .interruption))
        if let prepare = context.sourceTask {
            XCTAssertEqual(try fixture.registry.retireOutputControlRecord(prepare), .retired(followUp: nil))
        }
        let stop = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(fixture.registry, stop)
        XCTAssertTrue(stopSuspension.complete(in: fixture.registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertTrue(fixture.registry.claimStart(retirement))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.phase, .quiescentBackend)
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let ownerTask = try XCTUnwrap(fixture.registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(fixture.registry.complete(ownerTask))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
        guard case .settled(let proof, nil) = fixture.registry.settleOutputInterruptionDrain(owner: owner) else {
            return XCTFail("需要由准确旧record终态签发真实普通中断证明")
        }
        let result = OutputRegisteredDrainProof.interruption(proof)
        guard case .quiescentBackend(let backend, let retained) = proof.resultingResourceShape else { return XCTFail("准确shape必须是Q") }
        XCTAssertEqual(backend, fixture.lifecycle.backendIdentity)
        XCTAssertEqual(retained.contextNonce, context.contextNonce)
        XCTAssertEqual(proof.retiredOutputLifecycleEpoch, fixture.lifecycle)
        XCTAssertEqual(fixture.registry.registeredOutputDrainProof(), result)
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(fixture.registry.registeredOutputDrainProof(), result)
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        XCTAssertNil(fixture.registry.registeredOutputDrainProof())
        let replacement = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .recovery, at: 20, teardown: false))
        XCTAssertNotEqual(replacement, owner)
        let replacementTask = try XCTUnwrap(fixture.registry.outputCleanupOwnerTask(replacement))
        XCTAssertNil(try fixture.coordinator.advance(owner: replacement))
        XCTAssertTrue(fixture.registry.complete(replacementTask))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(replacementTask), .retired(followUp: nil))
        guard case .settled(let next, _) = fixture.registry.settleOutputInterruptionDrain(owner: replacement) else {
            return XCTFail("下一began必须由新owner签发新proof")
        }
        XCTAssertNotEqual(.interruption(next), result)
    }

    func testSuspendTimeoutBeforeClaimTransfersToRetirementWithoutCompletingRunningPrepare() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let prepare = try XCTUnwrap(context.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        _ = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .stop, at: registry.clock.nowNanoseconds))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertEqual(registry.phase(of: stop.task), .queued)
        XCTAssertEqual(registry.phase(of: prepare), .cancelRequested)
        fixture.stable.acquisition.clock.set(stop.anchorInstant + 1_000_000_000)
        XCTAssertTrue(registry.timeoutOutputSuspend(stop))
        let timedOut = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(timedOut.suspendRequiresRetirement,
            "A never-invoked suspend transfers stopping responsibility, not a quiescence receipt")
        XCTAssertFalse(timedOut.suspendConfirmed)
        XCTAssertFalse(timedOut.suspendPreparedPreserved)
        XCTAssertFalse(timedOut.retirementConfirmed)
        XCTAssertEqual(registry.phase(of: stop.task), .terminal(.canceled))
        XCTAssertFalse(registry.claimStart(stop.task), "The original queued stop must never start after transfer")
        XCTAssertFalse(registry.timeoutOutputSuspend(stop), "The transferred stop must reject a late timer")
        let repeated = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(repeated.owner, timedOut.owner)
        XCTAssertEqual(repeated.suspend, timedOut.suspend)
        XCTAssertEqual(repeated.budget, timedOut.budget)
        let owner = try XCTUnwrap(timedOut.owner)
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertFalse(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle),
            "Physical retirement cannot skip the original prepare's cancellation join")
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let wrong = OutputLifecycleEpoch(backendIdentity: fixture.lifecycle.backendIdentity,
            outputNonce: fixture.lifecycle.outputNonce + 1)
        XCTAssertFalse(fixture.coordinator.completeRetirement(retirement, lifecycle: wrong))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        let retired = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(retired.retirementConfirmed)
        XCTAssertTrue(retired.suspendTimedOut)
        XCTAssertTrue(retired.poisoned)
        XCTAssertEqual(retired.budget, timedOut.budget, "Retirement must not renew the original deadline")
        XCTAssertNotNil(try fixture.coordinator.advance(owner: owner))
    }

    func testSuspendTimeoutDoesNotCancelQueuedOwnedSuspendRunner() async throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let prepare = try XCTUnwrap(context.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .pause, at: registry.clock.nowNanoseconds, teardown: false))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        registry.executor.sync {
            // The same executor prevents the newly installed Task from claiming
            // its stop until after we inspect the exact queued-with-runner state.
            XCTAssertTrue(registry.startOutputSuspendOperation(stop.task, owner: owner))
            XCTAssertEqual(registry.phase(of: stop.task), .queued)
            fixture.stable.acquisition.clock.set(stop.anchorInstant + 1_000_000_000)
            XCTAssertTrue(registry.timeoutOutputSuspend(stop))
            XCTAssertEqual(registry.phase(of: stop.task), .queued)
            XCTAssertFalse(registry.outputResourceContextSnapshot()?.suspendRequiresRetirement == true)
            XCTAssertFalse(registry.outputResourceContextSnapshot()?.suspendConfirmed == true)
        }
        let result = await registry.joinOutputBackendOperation(stop.task)
        guard case .succeeded = result else { return XCTFail("The original suspend runner must finish successfully") }
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.suspendConfirmed == true,
            "The queued owned runner must still deliver its real late suspend receipt")
    }

    func testSuspendTimeoutCannotTransferCanceledInFlightSuspendWithoutReceipt() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        _ = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .stop, at: registry.clock.nowNanoseconds))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let suspension = try claimGraphSuspend(registry, stop)
        XCTAssertTrue(registry.requestCancel(stop.task))
        XCTAssertEqual(registry.phase(of: stop.task), .cancelRequested)
        fixture.stable.acquisition.clock.set(stop.anchorInstant + 1_000_000_000)
        XCTAssertTrue(registry.timeoutOutputSuspend(stop))
        XCTAssertFalse(registry.outputResourceContextSnapshot()?.suspendRequiresRetirement == true)
        XCTAssertEqual(registry.phase(of: stop.task), .cancelRequested)
        let terminal = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertFalse(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        XCTAssertTrue(suspension.complete(in: registry, preparedPreserved: false))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
    }

    func testSuspendReceiptCannotInventDrainWhileOriginalActivationStillRunning() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(registry.beginOutputActivation(contextNonce: context.contextNonce))
        let activationEpoch = try XCTUnwrap(registry.outputResourceContextSnapshot()?.activation)
        XCTAssertTrue(registry.claimStart(activation))
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .stop, at: fixture.stable.acquisition.clock.read()))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertEqual(stop.priorActivation, activationEpoch)
        let stopSuspension = try claimGraphSuspend(registry, stop)

        XCTAssertFalse(stopSuspension.complete(in: registry, preparedPreserved: false),
            "rate-0事实不能越过仍为cancelRequested的准确原activation record")
        XCTAssertTrue(registry.complete(activation), "迟到原activation必须先结束准确SDK责任")
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
        XCTAssertNotNil(try fixture.coordinator.advance(owner: owner))
    }

    func testSuspendTimeoutUsesStrictOneSecondBoundaryAndJoinsInFlightOwnerTask() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let anchor = clock.read()
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .recovery, at: anchor, teardown: false))
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(registry, stop)
        clock.set(anchor + 999_999_999)
        XCTAssertFalse(registry.timeoutOutputSuspend(stop), "1秒之前的early wake不能伪造timeout")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner, owner)
        clock.set(anchor + 1_000_000_000)
        XCTAssertTrue(registry.timeoutOutputSuspend(stop), "恰到1秒边界必须由锁内时钟超时")
        let terminal = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
        XCTAssertEqual(terminal.identity, owner.identity, "在途owner升级terminal只能join原身份")
        XCTAssertEqual(terminal.reason, .terminal)
        XCTAssertEqual(registry.outputCleanupOwnerTask(terminal), ownerTask)
        XCTAssertNil(registry.phase(of: try XCTUnwrap(registry.cleanupReservationSnapshot()).task(for: .owner)),
            "在途owner尚未退休时不能提前消费最终预签owner")
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
        XCTAssertNotNil(try fixture.coordinator.advance(owner: terminal))
    }

    func testSuspendReceiptAtOneSecondBoundaryForcesCleanupAndOnlyJoinsLateRecord() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let anchor = clock.read()
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .recovery, at: anchor, teardown: false))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(registry, stop)
        clock.set(anchor + 1_000_000_000)
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: true))
        let forced = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(forced.suspendConfirmed, "迟到准确receipt仍须结束原stop record")
        XCTAssertTrue(forced.suspendTimedOut, "恰到边界只能由强制cleanup胜出")
        XCTAssertTrue(forced.poisoned)
        XCTAssertFalse(forced.suspendPreparedPreserved, "迟到preserved hint不能逆转已到界的强制cleanup")
        XCTAssertEqual(forced.owner?.identity, owner.identity, "在途owner只能按原身份升级terminal")
        XCTAssertEqual(forced.owner?.reason, .terminal)
        XCTAssertEqual(registry.phase(of: stop.task), .terminal(.completed))
    }

    func testSuspendDeadlineOverflowForcesTerminalCleanupInsteadOfBecomingInfinite() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let anchor = UInt64.max - 500_000_000
        clock.set(anchor)
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce,
            reason: .recovery, at: anchor, teardown: false))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertTrue(registry.claimStart(stop.task))
        XCTAssertFalse(registry.timeoutOutputSuspend(stop),
            "时钟算术溢出不是正常业务到期，不能伪装成timeout成功")
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .clockOverflow)
        let forced = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(forced.poisoned)
        XCTAssertFalse(forced.suspendTimedOut)
        XCTAssertEqual(forced.owner, owner, "失败关闭保留准确在途owner责任，由终态reservation继续收敛")
        XCTAssertTrue(try XCTUnwrap(registry.cleanupReservationSnapshot()).terminal)
    }

    func testSuspendReceiptWaitsForRunningDescendantProducerRecord() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let current = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let prepare = try XCTUnwrap(current.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let child = try registry.createGroup(resource: current.reservation.workGroup.resourceIdentity,
            parent: current.reservation.workGroup)
        let descendant = try registry.enqueue(group: child, slot: .prepare,
            policy: .routeSpeculativeRateZero)
        XCTAssertTrue(registry.claimStart(descendant))
        _ = try XCTUnwrap(fixture.coordinator.begin(contextNonce: current.contextNonce,
            reason: .stop, at: fixture.stable.acquisition.clock.read()))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(registry, stop)

        XCTAssertFalse(stopSuspension.complete(in: registry, preparedPreserved: false),
            "准确workGroup descendant仍持有producer责任时不能确认drain")
        XCTAssertTrue(registry.complete(descendant))
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
    }

    func testSuspendTimeoutUsesEarlierExistingCleanupBudgetBoundary() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let firstAnchor = clock.read()
        let pause = try XCTUnwrap(fixture.coordinator.begin(contextNonce: original.contextNonce,
            reason: .pause, at: firstAnchor, teardown: true))
        let firstStop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let firstStopSuspension = try claimGraphSuspend(registry, firstStop)
        XCTAssertTrue(firstStopSuspension.complete(in: registry, preparedPreserved: true))
        XCTAssertTrue(registry.finishOutputPause(owner: pause))
        let budget = try XCTUnwrap(registry.outputResourceContextSnapshot()?.budget)
        clock.set(budget.deadlineInstant)
        let current = try XCTUnwrap(registry.outputResourceContextSnapshot())
        _ = try XCTUnwrap(fixture.coordinator.begin(contextNonce: current.contextNonce,
            reason: .stop, at: budget.deadlineInstant))
        let laterStop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertGreaterThan(laterStop.anchorInstant + 1_000_000_000, budget.deadlineInstant)
        XCTAssertTrue(registry.timeoutOutputSuspend(laterStop),
            "已有cleanup budget更早到界时必须夹紧新的1秒suspend窗口")
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.suspendTimedOut == true)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner?.reason, .terminal)
    }

    func testAudibleIntervalClosesOnlyWithSingleExactClaimAndPauseGetsNewStop() throws {
        let fixture = try OutputGraphFixture()
        let prepare = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(fixture.registry.claimStart(prepare))
        XCTAssertTrue(fixture.registry.completeOutputPrepare(prepare))
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(fixture.registry.beginOutputActivation(contextNonce: context.contextNonce))
        XCTAssertTrue(fixture.registry.claimStart(activation))
        let interval = try XCTUnwrap(fixture.registry.openOutputInterval(activation))
        XCTAssertNil(fixture.registry.openOutputInterval(activation))
        XCTAssertTrue(fixture.registry.complete(activation))
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce, reason: .pause, at: 1, teardown: false))
        let stopping = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let stop = try XCTUnwrap(stopping.suspend)
        let claim = try XCTUnwrap(stopping.closeClaim)
        XCTAssertEqual(claim.intervalKey, interval)
        let stopSuspension = try claimGraphSuspend(fixture.registry, stop)
        XCTAssertFalse(fixture.coordinator.completeSuspend(.init(suspendTicket: stop, closeClaim: nil,
            directlyConfirmedRateZero: true, preparedPreserved: true)))
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.interval, interval)
        XCTAssertFalse(fixture.coordinator.completeSuspend(.init(suspendTicket: stop, closeClaim: claim,
            directlyConfirmedRateZero: true, preparedPreserved: true)),
            "Even exact caller-supplied booleans cannot replace the backend's opaque proof")
        XCTAssertEqual(stopSuspension.closeClaim, claim)
        XCTAssertTrue(stopSuspension.complete(in: fixture.registry, preparedPreserved: true))
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot()?.interval)
        XCTAssertTrue(fixture.registry.finishOutputPause(owner: owner))
        XCTAssertNotNil(try fixture.coordinator.begin(contextNonce: context.contextNonce, reason: .stop, at: 2))
        XCTAssertNotEqual(fixture.registry.outputResourceContextSnapshot()?.suspend?.task, stop.task)
    }

    func testRefreshPreservesFinalSuspendAndFailureUsesExistingStickyTerminalOwner() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 64)
        let registry = ControlTaskRegistry(allocator: allocator)
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let reservation = try registry.reserveCleanup(resource: .session(session))
        let pause = try registry.enqueue(group: reservation.ticket.workGroup, slot: .suspend, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(pause))
        XCTAssertTrue(registry.complete(pause))
        XCTAssertTrue(registry.retire(pause))
        XCTAssertTrue(registry.refreshCleanupReservation(reservation.ticket))
        while !allocator.isExhausted { _ = try? allocator.next(in: .activation) }
        XCTAssertFalse(registry.refreshCleanupReservation(reservation.ticket))
        let terminal = registry.cleanupReservationSnapshot()?.terminalOwner
        XCTAssertEqual(terminal, registry.terminateCleanupReservation(reservation.ticket))
        XCTAssertThrowsError(try registry.enqueue(group: reservation.ticket.workGroup, slot: .activation, policy: .activationRequiresOpen))
        let finalSuspend = try registry.enqueueReservedCleanup(reservation.ticket, stage: .suspend)
        XCTAssertNotEqual(finalSuspend, pause)
        XCTAssertEqual(finalSuspend, reservation.task(for: .suspend))
        XCTAssertTrue(registry.claimStart(finalSuspend))
    }

}
