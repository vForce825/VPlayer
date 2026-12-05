// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
@testable import VPlayerPlayback

final class OutputCleanupRouteWindowTests: XCTestCase {
    func testRawAvailableEmptyOrUnknownPortsFailsClosedAndSettlesOnlyOriginalCall() throws {
        for invalidPorts in [PlaybackRoutePorts(), PlaybackRoutePorts(rawValue: 128)] {
            let fixture = try AcquiringOutputFixture()
            _ = try fixture.configureAndActivate()
            let registry = fixture.registry
            let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
            guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("真实handoff失败") }
            let call = try claimGraphRoute(registry, lane: fixture.lane,
                observation: try XCTUnwrap(handoff.routeObservation), source: try XCTUnwrap(handoff.sampler))
            let registration = try XCTUnwrap(call.request.registration)
            guard case .available(_, let fingerprint, _) = AudioSessionBlockingCallLane.project(
                GraphRouteSnapshot.builtIn, salt: registration.salt) else { return XCTFail("真实SDK端点投影必须有效") }
            let result = AudioSessionBlockingCallResult.route(.available(ports: invalidPorts, endpointFingerprint: fingerprint))
            let completion = try completeGraphAudioCall(registry, lane: fixture.lane, call.request, result)
            XCTAssertEqual(completion.disposition, .failed)
            XCTAssertEqual(completion.failure, .invalidEvidence)
            XCTAssertNil(completion.followUp)
            XCTAssertEqual(registry.phase(of: call.source), .terminal(.canceled))
            XCTAssertFalse(testRouteGate(registry: registry))
            XCTAssertThrowsError(try registry.armOutputRouteStability(observation: call.observation),
                "sticky failure拒绝后续普通准入，不存在可稳定提交的候选")
            XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: call.request.permit,
                result: result), lane: fixture.lane)), .rejected, "畸形返回已结清，不能复用原permit补发事实")
        }
    }

    func testRawMixedPortsChooseHLSAndAirPlayDefaultPolicyInstallsTerminalCleanup() throws {
        let longForm = try AcquiringOutputFixture()
        let activation = try longForm.configureAndActivate()
        let registry = longForm.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else {
            return XCTFail("long-form真实handoff失败")
        }
        let claim = try claimGraphRoute(registry, lane: longForm.lane,
            observation: try XCTUnwrap(handoff.routeObservation), source: try XCTUnwrap(handoff.sampler))
        let mixed = GraphRouteSnapshot.ports([.hdmi, .airPlay])
        XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: mixed).disposition, .accepted)
        let accepted = try XCTUnwrap(registry.armOutputRouteStability(observation: claim.observation))
        XCTAssertEqual(accepted.authority.semanticIdentity?.ports, [.hdmi, .airPlay])
        XCTAssertEqual(accepted.authority.semanticIdentity?.backend, .hlsAVPlayer,
            "raw结果不能附带caller backend，含AirPlay只能由Authority选择HLS")
        XCTAssertNil(registry.phase(of: activation))

        let fallback = try AcquiringOutputFixture()
        let fallbackActivation = try fallback.configureAndActivate(actualPolicy: .default)
        let fallbackRegistry = fallback.registry
        let fallbackToken = try XCTUnwrap(fallbackRegistry.outputAcquisitionCommitSnapshot())
        guard case .committed(let fallbackHandoff) = try fallbackRegistry.commitAcquisitionRelayAndContext(fallbackToken) else {
            return XCTFail("default真实handoff失败")
        }
        XCTAssertEqual(fallbackRegistry.processAudioSessionReceiptSnapshot()?.actualPolicy, .default)
        let fallbackClaim = try claimGraphRoute(fallbackRegistry, lane: fallback.lane,
            observation: try XCTUnwrap(fallbackHandoff.routeObservation), source: try XCTUnwrap(fallbackHandoff.sampler))
        XCTAssertEqual(try completeGraphRoute(fallbackRegistry, fallbackClaim, snapshot: mixed).disposition, .accepted)
        XCTAssertFalse(fallbackRegistry.executor.safetyIngress.snapshot.routeObservationGateOpen,
            "unsupported AirPlay必须闭门完成稳定确认，不能临时开放backend准入")
        let stability = try XCTUnwrap(fallbackRegistry.armOutputRouteStability(observation: fallbackClaim.observation))
        fallback.clock.set(stability.deadlineInstant)
        XCTAssertThrowsError(try fallbackRegistry.commitOutputRouteStability(stability)) { error in
            XCTAssertEqual(error as? PlaybackBackendSelectionError, .airPlayLongFormUnavailable)
        }
        let terminal = try XCTUnwrap(fallbackRegistry.outputResourceContextSnapshot())
        XCTAssertTrue(terminal.poisoned)
        XCTAssertEqual(terminal.disposition, .releaseAfterTeardown)
        XCTAssertEqual(terminal.owner?.reason, .terminal)
        XCTAssertTrue(terminal.relayClosing)
        XCTAssertTrue(terminal.teardownRequested)
        XCTAssertTrue(try XCTUnwrap(fallbackRegistry.cleanupReservationSnapshot()).terminal)
        XCTAssertNotNil(terminal.owner.flatMap(fallbackRegistry.outputCleanupOwnerTask))
        XCTAssertFalse(fallbackRegistry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertFalse(fallbackRegistry.executor.safetyIngress.snapshot.routeObservationGateOpen)
        let reservation = try XCTUnwrap(fallbackRegistry.cleanupReservationSnapshot())
        let owner = try XCTUnwrap(terminal.owner)
        let coordinator = OutputCleanupCoordinator(registry: fallbackRegistry)
        let monitorStop = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(fallbackRegistry.claimStart(monitorStop))
        XCTAssertTrue(coordinator.completeMonitorStop(monitorStop, lifecycle: try graphMonitorLifecycle(fallbackRegistry)))
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(try graphAudioCall(fallbackRegistry, lane: fallback.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var releaseRunner = fallbackRegistry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(releaseRunner)
        releaseRunner = nil
        XCTAssertTrue(fallbackRegistry.complete(release))
        XCTAssertNil(fallbackRegistry.phase(of: fallbackActivation),
            "lease清理推进已在准确terminal+责任转移后退休唯一audio record")
        XCTAssertEqual(try fallbackRegistry.retireOutputControlRecord(fallbackClaim.source), .retired(followUp: nil))
        XCTAssertTrue(fallbackRegistry.complete(reservation.task(for: .owner)))
        XCTAssertTrue(fallbackRegistry.releaseCleanupReservation(reservation.ticket))
        XCTAssertNil(fallbackRegistry.ownedResourceSnapshot())
        XCTAssertNil(fallbackRegistry.cleanupReservationSnapshot())
        XCTAssertEqual(fallbackRegistry.occupancy.groups, 0)
        XCTAssertEqual(fallbackRegistry.occupancy.safetySlots, 0)
    }

    func testOpenRouteNotificationCreatesOneSamplerAndTypedSemanticControlsWakeCancelAndEarliestWindow() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let speculativePrepare = try XCTUnwrap(context.sourceTask)
        guard case .open(let firstOpen) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("fixture必须从已稳定open route开始")
        }
        let firstInstant = clock.read() + 10
        clock.set(firstInstant)
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
            monitorLifecycle: firstOpen.monitorLifecycle, notificationRevision: firstOpen.routeObservationRevision + 1,
            reasonBits: 1, topologyChangeHint: false, outputConfigurationChanged: false,
            observedRoute: firstOpen.semanticIdentity))
        guard case .pending(let firstPending) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("open后的新通知必须原子建立pending、唯一sampler和D")
        }
        let firstObservation = try XCTUnwrap(firstPending.ticket)
        let firstSampler = try XCTUnwrap(firstPending.sampler)
        XCTAssertEqual(firstPending.deadline?.identity.deadlineAnchorInstant, firstInstant)
        XCTAssertEqual(firstPending.deadline?.deadlineInstant, firstInstant + 3_000_000_000)
        let sameClaim = try claimGraphRoute(registry, lane: fixture.lane, observation: firstObservation, source: firstSampler)
        let sameSemanticInstant = firstInstant + 10
        clock.set(sameSemanticInstant)
        XCTAssertEqual(try completeGraphRoute(registry, sameClaim, snapshot: GraphRouteSnapshot.builtIn).disposition, .accepted)
        XCTAssertTrue(registry.claimStart(speculativePrepare),
            "相同typed semantic重新开gate后必须唤醒原parked speculative工作")
        let firstArm = try XCTUnwrap(registry.armOutputRouteStability(observation: firstObservation))
        XCTAssertEqual(firstArm.anchorInstant, sameSemanticInstant, "稳定窗必须从首个匹配typed getter事实开始")
        clock.set(firstArm.deadlineInstant - 1)
        XCTAssertNil(try registry.commitOutputRouteStability(firstArm))
        clock.set(firstArm.deadlineInstant)
        _ = try XCTUnwrap(registry.commitOutputRouteStability(firstArm))

        guard case .open(let secondOpen) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("同semantic稳定后必须重新open")
        }
        clock.set(firstArm.deadlineInstant + 10)
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
            monitorLifecycle: secondOpen.monitorLifecycle, notificationRevision: secondOpen.routeObservationRevision + 1,
            reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: true,
            observedRoute: nil))
        guard case .pending(let secondPending) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("第二次open通知也必须取得新且唯一的sampler")
        }
        let changedClaim = try claimGraphRoute(registry, lane: fixture.lane, observation: try XCTUnwrap(secondPending.ticket),
            source: try XCTUnwrap(secondPending.sampler))
        clock.set(firstArm.deadlineInstant + 20)
        XCTAssertEqual(try completeGraphRoute(registry, changedClaim, snapshot: GraphRouteSnapshot.ports(.airPlay)).disposition, .accepted)
        XCTAssertEqual(registry.phase(of: speculativePrepare), .cancelRequested,
            "只有不同的typed getter semantic才能取消原running speculative工作")
    }

    func testOpenRouteCoalescedNotificationsKeepFirstCallbackDeadlineAcrossDelayedDrain() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        guard case .open(let open) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("fixture必须从open route开始")
        }
        let firstInstant = clock.read() + 10
        let secondInstant = firstInstant + 20
        let drainInstant = firstInstant + 2_000_000_000
        registry.executor.sync {
            clock.set(firstInstant)
            registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                monitorLifecycle: open.monitorLifecycle, notificationRevision: open.routeObservationRevision + 1,
                reasonBits: 1, topologyChangeHint: false, outputConfigurationChanged: false,
                observedRoute: open.semanticIdentity))
            clock.set(secondInstant)
            registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                monitorLifecycle: open.monitorLifecycle, notificationRevision: open.routeObservationRevision + 2,
                reasonBits: 2, topologyChangeHint: true, outputConfigurationChanged: true,
                observedRoute: open.semanticIdentity))
            clock.set(drainInstant)
        }
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("延迟drain也必须建立一个合并pending")
        }
        XCTAssertEqual(pending.firstEventObservedInstant, firstInstant)
        XCTAssertEqual(pending.deadline?.identity.deadlineAnchorInstant, firstInstant)
        XCTAssertEqual(pending.deadline?.deadlineInstant, firstInstant + 3_000_000_000,
            "D必须从首callback算，不能从延迟drain时刻续杯")
        XCTAssertEqual(pending.latestNotificationRevision, open.routeObservationRevision + 2)
        XCTAssertEqual(pending.reasons.rawValue & 3, 3)
        XCTAssertTrue(pending.topologyChangeHint)
        XCTAssertTrue(pending.outputConfigurationChanged)
        XCTAssertNotNil(pending.ticket)
        XCTAssertNotNil(pending.sampler)
    }

    func testOpenRouteNotificationCoalescedWithSystemBoundaryCannotReuseOldCallbackInstantForDeadline() throws {
        for reset in [false, true] {
            let fixture = try OutputGraphFixture()
            let registry = fixture.registry
            let clock = fixture.stable.acquisition.clock
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            guard case .open(let open) = registry.outputRouteObservationSnapshot() else {
                return XCTFail("fixture必须从open route开始")
            }
            let firstInstant = clock.read() + 10
            registry.executor.sync {
                clock.set(firstInstant)
                registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                    monitorLifecycle: open.monitorLifecycle, notificationRevision: open.routeObservationRevision + 1,
                    reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: true,
                    observedRoute: open.semanticIdentity))
                clock.set(firstInstant + 100)
                registry.executor.safetyIngress.performSyncIngress(reset ? .mediaServicesReset : .interruptionBegan)
            }
            let state = registry.outputRouteObservationSnapshot()
            if case .pending(let pending) = state {
                XCTAssertNil(pending.deadline, "跨system边界不得用边界前callback instant造普通D")
                XCTAssertNil(pending.sampler, "跨system边界必须由对应恢复链重新发行sampler")
            }
            XCTAssertNil(registry.ordinaryRouteDeadlineArmSnapshot())
            XCTAssertFalse(registry.executor.safetyIngress.snapshot.routeObservationGateOpen)
        }
    }

    func testTypedRouteSemanticChangesAdvanceFenceAndReturningValueCannotRestoreOldAuthority() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let clock = fixture.acquisition.clock
        let initialFence = registry.executor.safetyIngress.snapshot.audioAdmissionFenceRevision
        let semanticA = try XCTUnwrap(fixture.stable.authority.semanticIdentity)

        func publish(_ raw: GraphRouteSnapshot) throws -> StableRouteCommitIdentity? {
            guard case .open(let open) = registry.outputRouteObservationSnapshot() else {
                throw ControlTaskRegistry.Failure.invalidGroup
            }
            clock.set(clock.read() + 10)
            registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: open.sessionIdentity,
                monitorLifecycle: open.monitorLifecycle, notificationRevision: open.routeObservationRevision + 1,
                reasonBits: 1, topologyChangeHint: false, outputConfigurationChanged: false,
                observedRoute: open.semanticIdentity))
            guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else {
                throw ControlTaskRegistry.Failure.invalidGroup
            }
            let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: try XCTUnwrap(pending.ticket),
                source: try XCTUnwrap(pending.sampler))
            XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: raw).disposition, .accepted)
            guard raw.endpointCount > 0 else { return nil }
            let ticket = try XCTUnwrap(registry.armOutputRouteStability(observation: claim.observation))
            clock.set(ticket.deadlineInstant)
            return try XCTUnwrap(registry.commitOutputRouteStability(ticket))
        }

        let sameA = try XCTUnwrap(publish(.builtIn))
        XCTAssertEqual(sameA.authority.semanticIdentity, semanticA)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.audioAdmissionFenceRevision, initialFence,
            "相同typed semantic不得推进fence")
        _ = try XCTUnwrap(publish(.ports(.airPlay)))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.audioAdmissionFenceRevision, initialFence + 1)
        let returnedA = try XCTUnwrap(publish(.builtIn))
        XCTAssertNotEqual(returnedA.authority.semanticIdentity?.endpointTopologyToken, semanticA.endpointTopologyToken,
            "相同原始A回归时须发行新endpoint身份，不能复活旧A")
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.audioAdmissionFenceRevision, initialFence + 2,
            "A→B→A也必须保留两次真实变化，不能凭值相等恢复旧权威")
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertNil(try registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: sameA, owner: nil), "旧A票不能在值回到A以后复活")
        XCTAssertNotNil(try registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: returnedA, owner: nil))
        XCTAssertNil(try publish(.init([])))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.audioAdmissionFenceRevision, initialFence + 3,
            "available→none也是typed权威变化")
    }

    func testRouteFreezePreparationFailureClosesSameCellAndTerminalsReturnedSource() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 1000, initialNamespace: .freezeGeneration)
        let fixture = try ResetAcquiringOutputFixture(allocator: allocator)
        try fixture.configureAndHandoff()
        _ = try fixture.activateResetAndCommit()
        let registry = fixture.registry
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("真实route任务缺失") }
        let source = try XCTUnwrap(pending.sampler)
        let claim = try claimGraphRoute(registry, lane: fixture.lane,
            observation: try XCTUnwrap(pending.ticket), source: source)
        let before = registry.executor.safetyIngress.snapshot.freezeGeneration
        var last = try allocator.next(in: .freezeGeneration)
        while last < UInt64.max { last = try allocator.next(in: .freezeGeneration) }
        fixture.clock.set(200)
        XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot([])).disposition, .failed)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .identitySpaceExhausted)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.freezeGeneration, before, "失败不能发布半freeze候选")
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.routeObservationGateOpen)
        XCTAssertEqual(registry.phase(of: source), .terminal(.canceled),
            "getter已实际返回，checked准备失败必须同CAS结束原source而非等待第二次回调")
        XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil))
    }

    func testOrdinaryLateSampleArmAndStableCommitUseStrictAdjacentThreeSecondBoundary() throws {
        for path in 0..<3 {
            for delta: Int64 in [-1_000_000, 0, 1_000_000] {
                let fixture = try AcquiringOutputFixture()
                _ = try fixture.configureAndActivate()
                let registry = fixture.registry
                let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
                guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token),
                      let observation = handoff.routeObservation, let source = handoff.sampler,
                      let deadline = handoff.routeDeadline else { return XCTFail("真实ordinary D/sampler缺失") }
                let boundary = deadline.deadlineInstant
                let target = delta < 0 ? boundary - UInt64(-delta) : boundary + UInt64(delta)
                let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
                if path == 0 {
                    fixture.clock.set(target)
                    XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted, delta < 0)
                    if delta >= 0 {
                        XCTAssertEqual(registry.phase(of: source), .terminal(.canceled),
                            "迟到ordinary getter已经返回，不能留下running/cancelRequested")
                        XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil))
                    }
                } else {
                    fixture.clock.set(100)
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
                    XCTAssertFalse(context.poisoned, "path=\(path)：ordinary 2.999秒仍须接纳准确事实")
                } else {
                    XCTAssertTrue(context.poisoned, "path=\(path)：ordinary 3.000/3.001秒必须由terminal owner胜出")
                    XCTAssertEqual(context.owner?.reason, .terminal)
                    XCTAssertFalse(testRouteGate(registry: registry))
                }
            }
        }
    }

    func testPendingStabilityNotificationInstallsFreshSingleUseSamplerWithoutRenewingBoundary() throws {
        func makePending(post: Bool) throws -> (ControlTaskRegistry, AudioSessionBlockingCallLane, OutputTestClock, PendingRouteObservation, UInt64) {
            if post {
                let fixture = try ResetAcquiringOutputFixture()
                try fixture.configureAndHandoff()
                _ = try fixture.activateResetAndCommit()
                guard case .pending(let pending) = fixture.registry.outputRouteObservationSnapshot() else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                let stage = try XCTUnwrap(fixture.registry.postConfigurationRouteDeadlineSnapshot())
                let runningSince = try XCTUnwrap(stage.runningSince)
                return (fixture.registry, fixture.lane, fixture.clock, pending,
                    runningSince + stage.budget.maximumEffectiveDuration - stage.budget.accumulatedEffectiveTime)
            }
            let fixture = try AcquiringOutputFixture()
            _ = try fixture.configureAndActivate()
            let token = try XCTUnwrap(fixture.registry.outputAcquisitionCommitSnapshot())
            guard case .committed = try fixture.registry.commitAcquisitionRelayAndContext(token),
                  case .pending(let pending) = fixture.registry.outputRouteObservationSnapshot() else {
                throw ControlTaskRegistry.Failure.invalidGroup
            }
            return (fixture.registry, fixture.lane, fixture.clock, pending, try XCTUnwrap(pending.deadline).deadlineInstant)
        }

        for post in [false, true] {
            for resultKind in 0..<3 {
                let (registry, lane, clock, initial, originalBoundary) = try makePending(post: post)
                let observation = try XCTUnwrap(initial.ticket)
                let firstSource = try XCTUnwrap(initial.sampler)
                let firstSample = try claimGraphRoute(registry, lane: lane, observation: observation, source: firstSource)
                let firstSampleInstant = clock.read() + 10
                clock.set(firstSampleInstant)
                XCTAssertEqual(try completeGraphRoute(registry, firstSample, snapshot: GraphRouteSnapshot.builtIn).disposition, .accepted)
                XCTAssertEqual(registry.phase(of: firstSource), .terminal(.completed),
                    "每个currentRoute请求返回都必须terminal自己的单次record")

                let oldArm = resultKind == 0 ? nil : try XCTUnwrap(registry.armOutputRouteStability(observation: observation))
                let notificationInstant = firstSampleInstant + 10
                clock.set(notificationInstant)
                let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
                registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                    monitorLifecycle: observation.monitorLifecycle,
                    notificationRevision: firstSample.notificationRevision + 1,
                    reasonBits: 1, topologyChangeHint: resultKind != 0,
                    outputConfigurationChanged: resultKind == 1,
                    observedRoute: nil))
                guard case .pending(let resampling) = registry.outputRouteObservationSnapshot() else {
                    return XCTFail("稳定窗内通知必须保持pending")
                }
                XCTAssertEqual(resampling.ticket, observation, "通知不能重签观察票或外层预算")
                XCTAssertEqual(post ? originalBoundary : resampling.deadline?.deadlineInstant, originalBoundary)
                let secondSource = try XCTUnwrap(resampling.sampler)
                XCTAssertNotEqual(secondSource, firstSource, "每次currentRoute必须绑定新且不可复用的sampler record")
                XCTAssertEqual(registry.phase(of: secondSource), .queued)
                XCTAssertNil(registry.phase(of: firstSource))
                if let oldArm {
                    clock.set(oldArm.deadlineInstant)
                    XCTAssertNil(try registry.commitOutputRouteStability(oldArm), "新通知必须使旧稳定票永久失权")
                }

                let secondSample = try claimGraphRoute(registry, lane: lane, observation: observation, source: secondSource)
                let secondSampleInstant = max(clock.read(), notificationInstant) + 10
                clock.set(secondSampleInstant)
                let secondResult = resultKind == 2 ? GraphRouteSnapshot([]) : resultKind == 1 ? .ports(.airPlay) : .builtIn
                let secondCompletion = try completeGraphRoute(registry, secondSample, snapshot: secondResult)
                XCTAssertEqual(secondCompletion.disposition, .accepted)
                if resultKind == 2 {
                    guard case .pending(let nonePending) = registry.outputRouteObservationSnapshot() else {
                        return XCTFail("none必须继续等待原边界")
                    }
                    XCTAssertEqual(post ? originalBoundary : nonePending.deadline?.deadlineInstant, originalBoundary)
                    let retrySource = try XCTUnwrap(nonePending.sampler)
                    XCTAssertNotEqual(retrySource, secondSource, "none后的下一次getter也必须取得新单次record")
                    clock.set(originalBoundary)
                    XCTAssertEqual(secondCompletion.followUp, retrySource)
                    XCTAssertEqual(registry.executor.performAudioSessionCall(.claim(retrySource, lane: lane, family: .sampler)), .rejected)
                    XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
                } else {
                    let currentArm = try XCTUnwrap(registry.armOutputRouteStability(observation: observation))
                    XCTAssertEqual(currentArm.anchorInstant,
                        resultKind == 0 ? firstSampleInstant : secondSampleInstant,
                        "只有semantic变化才重置120ms窗口")
                    clock.set(currentArm.deadlineInstant)
                    XCTAssertNotNil(try registry.commitOutputRouteStability(currentArm))
                    XCTAssertNil(registry.phase(of: secondSource))
                }
            }
        }
    }

    func testRouteSamplerCancellationDiscardsIdleRecordButJoinsInFlightGetter() throws {

        do {
            let fixture = try AcquiringOutputFixture()
            _ = try fixture.configureAndActivate()
            let token = try XCTUnwrap(fixture.registry.outputAcquisitionCommitSnapshot())
            guard case .committed(let handoff) = try fixture.registry.commitAcquisitionRelayAndContext(token) else {
                return XCTFail("ordinary handoff失败")
            }
            let observation = try XCTUnwrap(handoff.routeObservation)
            let source = try XCTUnwrap(handoff.sampler)
            let claim = try claimGraphRoute(fixture.registry, lane: fixture.lane, observation: observation, source: source)
            XCTAssertTrue(try completeGraphRoute(fixture.registry, claim, snapshot: GraphRouteSnapshot([])).disposition == .accepted)
            guard case .pending(let retry) = fixture.registry.outputRouteObservationSnapshot() else {
                return XCTFail("none必须留下下一次单次getter")
            }
            let idle = try XCTUnwrap(retry.sampler)
            XCTAssertNotEqual(idle, source)
            XCTAssertEqual(fixture.registry.phase(of: idle), .queued)
            fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            guard case .pending(let canceled) = fixture.registry.outputRouteObservationSnapshot() else {
                return XCTFail("began后必须保留pending壳")
            }
            XCTAssertNil(canceled.sampler, "没有在途getter时取消必须当场清掉idle sampler绑定")
            XCTAssertNil(fixture.registry.phase(of: idle), "idle queued取消不能等待不存在的completion")
        }

        do {
            let fixture = try AcquiringOutputFixture()
            _ = try fixture.configureAndActivate()
            let token = try XCTUnwrap(fixture.registry.outputAcquisitionCommitSnapshot())
            guard case .committed(let handoff) = try fixture.registry.commitAcquisitionRelayAndContext(token) else {
                return XCTFail("ordinary handoff失败")
            }
            let observation = try XCTUnwrap(handoff.routeObservation)
            let source = try XCTUnwrap(handoff.sampler)
            let claim = try claimGraphRoute(fixture.registry, lane: fixture.lane, observation: observation, source: source)
            fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            XCTAssertEqual(fixture.registry.phase(of: source), .cancelRequested,
                "真实在途getter必须保持原责任等待返回")
            XCTAssertFalse(try completeGraphRoute(fixture.registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
            XCTAssertEqual(fixture.registry.phase(of: source), .terminal(.canceled))
            guard case .pending(let joined) = fixture.registry.outputRouteObservationSnapshot() else {
                return XCTFail("began后必须保留pending壳")
            }
            XCTAssertFalse(joined.sampleInFlight)
            XCTAssertNil(joined.sampler, "原getter返回后必须结束准确绑定，不能留下cancelRequested死等")
            XCTAssertEqual(try fixture.registry.retireOutputControlRecord(source), .retired(followUp: nil))
        }
    }

    func testReturnedRouteSampleReplacementIdentityFailureTerminalsExactSourceBeforeFailClosedCleanup() throws {

        for staleReturn in [false, true] {
            let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max - 256,
                initialNamespace: .controlTask)
            let clock = OutputTestClock(100)
            let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
            let fixture = try AcquiringOutputFixture(registry: registry, clock: clock)
            _ = try fixture.configureAndActivate()
            let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
            guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else {
                return XCTFail("ordinary handoff失败")
            }
            let observation = try XCTUnwrap(handoff.routeObservation)
            let source = try XCTUnwrap(handoff.sampler)
            let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
            if staleReturn {
                let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
                registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                    monitorLifecycle: observation.monitorLifecycle,
                    notificationRevision: claim.notificationRevision + 1,
                    reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false,
                    observedRoute: claim.observationHint))
            }
            while try allocator.next(in: .controlTask) != .max {}

            XCTAssertFalse(try completeGraphRoute(registry, claim, snapshot: staleReturn ? GraphRouteSnapshot.builtIn : GraphRouteSnapshot([])).disposition == .accepted)
            XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .identitySpaceExhausted)
            XCTAssertEqual(registry.phase(of: source), .terminal(.canceled),
                "本次getter已经返回；后继准备失败也不能留下cancelRequested等待不存在的第二次回调")
            guard case .pending(let failed) = registry.outputRouteObservationSnapshot() else {
                return XCTFail("失败关闭仍须保留原观察壳供准确清理")
            }
            XCTAssertFalse(failed.sampleInFlight)
            XCTAssertNil(failed.sampler)
            XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil),
                "准备失败不能先删原槽，但同CAS终态后必须允许准确原source纯退休")
            XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
            let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
            XCTAssertTrue(reservation.terminal)
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.disposition, .releaseAfterTeardown)
            XCTAssertTrue(registry.outputResourceContextSnapshot()?.teardownRequested == true,
                "资源失败关闭必须进入原预签terminal清理边界，不能依赖新的身份或SDK回调")
        }
    }

    func testStaleInFlightRouteSampleRechecksOriginalOrdinaryPostAndParentBoundaryBeforeReplacement() throws {

        func makeStaleClaim(boundaryKind: Int) throws ->
            (ControlTaskRegistry, OutputTestClock, PendingRouteObservation, ControlTaskTicket, GraphRouteCall, UInt64) {
            if boundaryKind == 2 {
                let fixture = try AcquiringOutputFixture(parentCap: 500_000_000,
                    resetRecoveryMandatorySuffix: 100_000_000)
                _ = try fixture.configureAndActivate()
                let token = try XCTUnwrap(fixture.registry.outputAcquisitionCommitSnapshot())
                guard case .committed(let handoff) = try fixture.registry.commitAcquisitionRelayAndContext(token) else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                let observation = try XCTUnwrap(handoff.routeObservation)
                let none = try claimGraphRoute(fixture.registry, lane: fixture.lane, observation: observation,
                    source: try XCTUnwrap(handoff.sampler))
                fixture.clock.set(200)
                XCTAssertTrue(try completeGraphRoute(fixture.registry, none, snapshot: GraphRouteSnapshot([])).disposition == .accepted)
                guard case .pending(let retry) = fixture.registry.outputRouteObservationSnapshot() else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                let available = try claimGraphRoute(fixture.registry, lane: fixture.lane, observation: observation,
                    source: try XCTUnwrap(retry.sampler))
                fixture.clock.set(300)
                XCTAssertTrue(try completeGraphRoute(fixture.registry, available, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
                let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
                fixture.clock.set(310)
                fixture.registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                    monitorLifecycle: observation.monitorLifecycle,
                    notificationRevision: available.notificationRevision + 1,
                    reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false,
                    observedRoute: nil))
                guard case .pending(let idle) = fixture.registry.outputRouteObservationSnapshot() else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                let source = try XCTUnwrap(idle.sampler)
                let claim = try claimGraphRoute(fixture.registry, lane: fixture.lane, observation: observation, source: source)
                fixture.clock.set(320)
                fixture.registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                    monitorLifecycle: observation.monitorLifecycle,
                    notificationRevision: claim.notificationRevision + 1,
                    reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false,
                    observedRoute: nil))
                guard case .coldStart(let parent) = fixture.registry.outputResourceContextSnapshot()?.parentDeadline else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                let boundary = try XCTUnwrap(parent.runningSince) + parent.cap - parent.accumulatedEffectiveTime
                return (fixture.registry, fixture.clock, idle, source, claim, boundary)
            }

            let registry: ControlTaskRegistry
            let lane: AudioSessionBlockingCallLane
            let clock: OutputTestClock
            let pending: PendingRouteObservation
            let boundary: UInt64
            if boundaryKind == 1 {
                let fixture = try ResetAcquiringOutputFixture()
                try fixture.configureAndHandoff()
                _ = try fixture.activateResetAndCommit()
                registry = fixture.registry
                lane = fixture.lane
                clock = fixture.clock
                guard case .pending(let value) = registry.outputRouteObservationSnapshot() else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                pending = value
                let stage = try XCTUnwrap(registry.postConfigurationRouteDeadlineSnapshot())
                boundary = try XCTUnwrap(stage.runningSince) + stage.budget.maximumEffectiveDuration -
                    stage.budget.accumulatedEffectiveTime
            } else {
                let fixture = try AcquiringOutputFixture()
                _ = try fixture.configureAndActivate()
                let token = try XCTUnwrap(fixture.registry.outputAcquisitionCommitSnapshot())
                guard case .committed = try fixture.registry.commitAcquisitionRelayAndContext(token),
                      case .pending(let value) = fixture.registry.outputRouteObservationSnapshot() else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                registry = fixture.registry
                lane = fixture.lane
                clock = fixture.clock
                pending = value
                boundary = try XCTUnwrap(value.deadline).deadlineInstant
            }
            let observation = try XCTUnwrap(pending.ticket)
            let source = try XCTUnwrap(pending.sampler)
            let claim = try claimGraphRoute(registry, lane: lane, observation: observation, source: source)
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            clock.set(200)
            registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
                monitorLifecycle: observation.monitorLifecycle,
                notificationRevision: claim.notificationRevision + 1,
                reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false,
                observedRoute: nil))
            return (registry, clock, pending, source, claim, boundary)
        }

        for boundaryKind in 0..<3 {
            for delta: Int64 in [-1_000_000, 0, 1_000_000] {
                let (registry, clock, pending, source, claim, boundary) = try makeStaleClaim(boundaryKind: boundaryKind)
                clock.set(delta < 0 ? boundary - UInt64(-delta) : boundary + UInt64(delta))
                XCTAssertFalse(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
                guard case .pending(let after) = registry.outputRouteObservationSnapshot() else {
                    return XCTFail("旧getter返回后必须保留准确观察壳")
                }
                if delta < 0 {
                    XCTAssertFalse(registry.outputResourceContextSnapshot()?.poisoned == true)
                    let replacement = try XCTUnwrap(after.sampler)
                    XCTAssertNotEqual(replacement, source)
                    XCTAssertEqual(registry.phase(of: replacement), .queued)
                    XCTAssertNil(registry.phase(of: source))
                    XCTAssertEqual(after.ticket, pending.ticket)
                } else {
                    XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true,
                        "旧getter返回时已到原边界，必须本CAS terminal而非登记新SDK请求")
                    XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner?.reason, .terminal)
                    XCTAssertEqual(registry.phase(of: source), .terminal(.canceled))
                    XCTAssertFalse(after.sampleInFlight)
                    XCTAssertNil(after.sampler)
                }
            }
        }
    }

    func testRepeatedStabilityArmRechecksOrdinaryPostAndEarlierParentBoundaries() throws {

        func assertRepeatedArm(post: Bool, delta: Int64) throws {
            let registry: ControlTaskRegistry
            let lane: AudioSessionBlockingCallLane
            let clock: OutputTestClock
            let pending: PendingRouteObservation
            let boundary: UInt64
            if post {
                let fixture = try ResetAcquiringOutputFixture()
                try fixture.configureAndHandoff()
                _ = try fixture.activateResetAndCommit()
                registry = fixture.registry
                lane = fixture.lane
                clock = fixture.clock
                guard case .pending(let value) = registry.outputRouteObservationSnapshot() else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                pending = value
                let stage = try XCTUnwrap(registry.postConfigurationRouteDeadlineSnapshot())
                boundary = try XCTUnwrap(stage.runningSince) + stage.budget.maximumEffectiveDuration -
                    stage.budget.accumulatedEffectiveTime
            } else {
                let fixture = try AcquiringOutputFixture()
                _ = try fixture.configureAndActivate()
                let token = try XCTUnwrap(fixture.registry.outputAcquisitionCommitSnapshot())
                guard case .committed = try fixture.registry.commitAcquisitionRelayAndContext(token),
                      case .pending(let value) = fixture.registry.outputRouteObservationSnapshot() else {
                    throw ControlTaskRegistry.Failure.invalidGroup
                }
                registry = fixture.registry
                lane = fixture.lane
                clock = fixture.clock
                pending = value
                boundary = try XCTUnwrap(value.deadline).deadlineInstant
            }
            let observation = try XCTUnwrap(pending.ticket)
            let claim = try claimGraphRoute(registry, lane: lane, observation: observation, source: try XCTUnwrap(pending.sampler))
            clock.set(200)
            XCTAssertTrue(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
            let first = try XCTUnwrap(registry.armOutputRouteStability(observation: observation))
            clock.set(delta < 0 ? boundary - UInt64(-delta) : boundary + UInt64(delta))
            let repeated = try registry.armOutputRouteStability(observation: observation)
            if delta < 0 {
                XCTAssertEqual(repeated, first, "2.999秒必须幂等返回原准确票")
                XCTAssertFalse(registry.outputResourceContextSnapshot()?.poisoned == true)
            } else {
                XCTAssertNil(repeated, "3.000/3.001秒不得返回已经无权的旧票")
                XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
                XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner?.reason, .terminal)
            }
        }

        for post in [false, true] {
            for delta: Int64 in [-1_000_000, 0, 1_000_000] {
                try assertRepeatedArm(post: post, delta: delta)
            }
        }

        for delta: Int64 in [-1_000_000, 0, 1_000_000] {
            let fixture = try AcquiringOutputFixture(parentCap: 500_000_000,
                resetRecoveryMandatorySuffix: 100_000_000)
            _ = try fixture.configureAndActivate()
            let token = try XCTUnwrap(fixture.registry.outputAcquisitionCommitSnapshot())
            guard case .committed(let handoff) = try fixture.registry.commitAcquisitionRelayAndContext(token) else {
                return XCTFail("更早parent的handoff失败")
            }
            let observation = try XCTUnwrap(handoff.routeObservation)
            let noneClaim = try claimGraphRoute(fixture.registry, lane: fixture.lane, observation: observation,
                source: try XCTUnwrap(handoff.sampler))
            fixture.clock.set(200)
            XCTAssertTrue(try completeGraphRoute(fixture.registry, noneClaim, snapshot: GraphRouteSnapshot([])).disposition == .accepted)
            guard case .pending(let retry) = fixture.registry.outputRouteObservationSnapshot() else {
                return XCTFail("none后必须保留原观察窗口")
            }
            let availableClaim = try claimGraphRoute(fixture.registry, lane: fixture.lane, observation: observation,
                source: try XCTUnwrap(retry.sampler))
            fixture.clock.set(300)
            XCTAssertTrue(try completeGraphRoute(fixture.registry, availableClaim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
            let first = try XCTUnwrap(fixture.registry.armOutputRouteStability(observation: observation))
            guard case .coldStart(let parent) = fixture.registry.outputResourceContextSnapshot()?.parentDeadline else {
                return XCTFail("更早parent缺失")
            }
            let parentBoundary = try XCTUnwrap(parent.runningSince) + parent.cap - parent.accumulatedEffectiveTime
            XCTAssertLessThan(parentBoundary, try XCTUnwrap(handoff.routeDeadline).deadlineInstant)
            fixture.clock.set(delta < 0 ? parentBoundary - UInt64(-delta) : parentBoundary + UInt64(delta))
            let repeated = try fixture.registry.armOutputRouteStability(observation: observation)
            if delta < 0 {
                XCTAssertEqual(repeated, first)
            } else {
                XCTAssertNil(repeated, "更早parent到界同样必须在重复arm入口终态收敛")
                XCTAssertTrue(fixture.registry.outputResourceContextSnapshot()?.poisoned == true)
            }
        }
    }

    func testOrdinaryDeadlineAndArmRemainOwnedThroughStabilityWindowUntilCommit() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token),
              let observation = handoff.routeObservation, let source = handoff.sampler else { return XCTFail("真实sampler缺失") }
        let arm = try XCTUnwrap(registry.ordinaryRouteDeadlineArmSnapshot())
        let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
        XCTAssertTrue(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
        XCTAssertEqual(registry.ordinaryRouteDeadlineArmSnapshot(), arm, "样本成功不能提前完成尚在120ms稳定期的D")
        _ = try capturedResetRoot(registry)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.resetInheritedRouteAvailabilityConstraint?.ordinaryAbsolute?.timerArmIdentity,
            arm.armNonce)
    }

    func testLateSamplerAfterRecoveryCancellationRetiresExactOriginalResponsibility() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("交接失败") }
        let source = try XCTUnwrap(handoff.sampler)
        let observation = try XCTUnwrap(handoff.routeObservation)
        let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        _ = try OutputCleanupCoordinator(registry: registry).begin(contextNonce: handoff.successorContextNonce, reason: .recovery, at: 200)
        XCTAssertEqual(registry.phase(of: source), .cancelRequested)
        XCTAssertFalse(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
        XCTAssertEqual(registry.phase(of: source), .terminal(.canceled), "结果不提交，但实际SDK责任已经结束，不得永远阻塞旧group")
        XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil))
        XCTAssertNil(try registry.armOutputRouteStability(observation: observation))
    }

    func testRealStableClaimRebasesAndCreatesExactlyOneFactoryWithoutRawEpochAuthority() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: fixture.stable, owner: nil), "真实stable才能具名rebase并签一次lease claim")
        XCTAssertNotEqual(rebase.contextNonce, context.contextNonce)
        let claim = try XCTUnwrap(rebase.successorClaim)
        XCTAssertNotNil(try registry.claimOutputSuccessor(claim))
        XCTAssertNil(try registry.claimOutputSuccessor(claim))
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingCreation)
        XCTAssertEqual(registry.occupancy.groups, 2)
    }

    func testStableCommitRequiresRealSamplerAndFullLockedClockWindow() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("交接失败") }
        let observation = try XCTUnwrap(handoff.routeObservation)
        let source = try XCTUnwrap(handoff.sampler)
        XCTAssertNil(try registry.armOutputRouteStability(observation: observation))
        let claim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: source)
        let evidence = AudioSessionBlockingCallLane.project(GraphRouteSnapshot.builtIn,
            salt: try XCTUnwrap(claim.request.registration).salt)
        let completed = try completeGraphAudioCall(registry, lane: fixture.lane, claim.request, .route(evidence))
        XCTAssertEqual(completed.disposition, .accepted)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: claim.request.permit,
            result: .route(evidence)), lane: fixture.lane)), .rejected, "准确原request只能完成一次")
        let stability = try XCTUnwrap(registry.armOutputRouteStability(observation: observation))
        let semantic = try XCTUnwrap(stability.authority.semanticIdentity)
        XCTAssertEqual(semantic.ports, .builtIn)
        XCTAssertEqual(semantic.backend, .sampleBuffer)
        XCTAssertEqual(stability.deadlineInstant - stability.anchorInstant, 120_000_000)
        XCTAssertNil(try registry.commitOutputRouteStability(stability))
        fixture.clock.set(stability.deadlineInstant - 1)
        XCTAssertNil(try registry.commitOutputRouteStability(stability))
        fixture.clock.set(stability.deadlineInstant)
        let stable = try XCTUnwrap(registry.commitOutputRouteStability(stability))
        XCTAssertEqual(stable.authority.semanticIdentity, semantic)
        XCTAssertEqual(stable.authority.audioSessionActivationNonce, stability.authority.audioSessionActivationNonce)
        XCTAssertNil(try registry.commitOutputRouteStability(stability), "稳定票只能消费一次")
        XCTAssertTrue(testRouteGate(registry: registry))
    }

    func testExpiredAcquisitionRejectsConfigurationClaimAndHandoffBeforeTimerDelivery() throws {
        let fixture = try AcquiringOutputFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let deadline = try XCTUnwrap(context.acquisitionDeadline)
        let configuration = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(
            contextNonce: context.contextNonce, parent: fixture.parent))
        fixture.clock.set(deadline.deadlineInstant)
        XCTAssertFalse(registry.claimStart(configuration), "计时事件尚未投递也不得开始过期SDK调用")
        XCTAssertNil(try registry.beginOutputAcquisitionConfiguration(contextNonce: context.contextNonce, parent: fixture.parent))

        let ready = try AcquiringOutputFixture()
        _ = try ready.configureAndActivate()
        let token = try XCTUnwrap(ready.registry.outputAcquisitionCommitSnapshot())
        ready.clock.set(try XCTUnwrap(ready.registry.outputResourceContextSnapshot()?.acquisitionDeadline).deadlineInstant)
        XCTAssertEqual(try ready.registry.commitAcquisitionRelayAndContext(token), .rejected)
        XCTAssertNil(ready.registry.processAudioSessionReceiptSnapshot())
    }

    func testHandoffClockOverflowCannotPublishAnyReceiptRelayOrRouteWindow() throws {
        let clock = OutputTestClock(UInt64.max - 5_000_000_001)
        let fixture = try AcquiringOutputFixture(clock: clock)
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        clock.set(UInt64.max - 2_000_000_000)
        XCTAssertThrowsError(try registry.commitAcquisitionRelayAndContext(token)) {
            XCTAssertEqual($0 as? PlaybackSafetyFailure, .clockOverflow)
        }
        XCTAssertEqual(registry.outputAcquisitionCommitSnapshot(), token)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.committedRelay)
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot())
        XCTAssertNil(registry.outputRouteObservationSnapshot())
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingLeaseAcquisition)
        assertSameReservation(try XCTUnwrap(registry.cleanupReservationSnapshot()), reservation)
    }

    func testCommittedPendingKeepsOriginalWindowAndSamplerWhenFirstCallbackArrives() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("交接失败") }
        fixture.clock.set(1_000)
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: token.relayIdentity.sessionIdentity,
            monitorLifecycle: token.relayIdentity.monitorLifecycle, notificationRevision: 1,
            reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false, observedRoute: nil))
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("缺少原pending") }
        XCTAssertEqual(pending.ticket, handoff.routeObservation)
        XCTAssertEqual(pending.deadline, handoff.routeDeadline, "首callback不能清掉/重锚已经存在的3秒窗口")
        XCTAssertEqual(pending.sampler, handoff.sampler)
        XCTAssertEqual(pending.latestNotificationRevision, 1)
        XCTAssertTrue(pending.resamplePending)
    }

    func testHandoffRetiresOriginalAcquisitionRecord() throws {
        let fixture = try AcquiringOutputFixture()
        let registry = fixture.registry
        _ = try fixture.configureAndActivate()
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("交接失败") }
        XCTAssertNil(registry.phase(of: token.relayIdentity.acquisitionTicket), "交接成功同CAS退休原acquisition记录")
    }

    func testHandoffUsesClockSampleInsideQueuedCASInsteadOfCallerInstant() throws {
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(clock: clock)
        let fixture = try AcquiringOutputFixture(registry: registry)
        _ = try fixture.configureAndActivate()
        let expected = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        registry.executor.submit { entered.signal(); release.wait() }
        guard entered.wait(timeout: .now() + 3) == .success else { release.signal(); return XCTFail("未进入确定性队列屏障") }
        let finished = expectation(description: "交接CAS完成")
        registry.executor.submit {
            do {
                guard case .committed(let value) = try registry.commitAcquisitionRelayAndContext(expected) else {
                    XCTFail("交接失败"); finished.fulfill(); return
                }
                XCTAssertEqual(value.routeDeadline?.identity.deadlineAnchorInstant, 500)
                XCTAssertEqual(value.routeDeadline?.deadlineInstant, 3_000_000_500)
            } catch { XCTFail("交接异常：\(error)") }
            finished.fulfill()
        }
        clock.set(500)
        release.signal()
        wait(for: [finished], timeout: 3)
    }

    func testAcquisitionRoutePendingBeforeHandoffHasNoTicketsAndPreservesFoldedFields() throws {
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(clock: clock)
        let fixture = try AcquiringOutputFixture(registry: registry)
        let session = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sessionIdentity)
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: session, monitorLifecycle: 1,
            notificationRevision: 1, reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false, observedRoute: nil))
        _ = registry.outputResourceContextSnapshot() // 确定性消费首窗口，再发送后继，不能依赖调度合并。
        clock.set(200)
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: session, monitorLifecycle: 1,
            notificationRevision: 2, reasonBits: 2, topologyChangeHint: false, outputConfigurationChanged: true, observedRoute: nil))
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("acquisition也必须持有同一pending state") }
        XCTAssertNil(pending.ticket)
        XCTAssertNil(pending.deadline)
        XCTAssertNil(pending.sampler)
        XCTAssertEqual(pending.firstEventObservedInstant, 100)
        XCTAssertEqual(pending.latestNotificationRevision, 2)
        XCTAssertEqual(pending.reasons.rawValue, 3)
        XCTAssertTrue(pending.topologyChangeHint)
        XCTAssertTrue(pending.outputConfigurationChanged)
        XCTAssertFalse(pending.sampleInFlight)
        XCTAssertTrue(pending.resamplePending)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.parentDeadline, fixture.parent)
    }

    func testAcquisitionHandoffCapacityFailureLeavesReceiptRelayAndResourcesUncommitted() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let expected = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        while registry.occupancy.safetySlots + registry.occupancy.reservedSafetySlots < 16 {
            let group = try registry.createGroup(resource: .context(session: expected.relayIdentity.sessionIdentity,
                nonce: UInt64(registry.occupancy.groups)))
            _ = try registry.enqueue(group: group, slot: .suspend, policy: .safetyBypass)
        }
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        XCTAssertThrowsError(try registry.commitAcquisitionRelayAndContext(expected))
        XCTAssertEqual(registry.outputAcquisitionCommitSnapshot(), expected)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingLeaseAcquisition)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.committedRelay)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts)
        XCTAssertNil(registry.processAudioSessionReceiptSnapshot())
        XCTAssertNil(registry.outputRouteObservationSnapshot())
        assertSameReservation(try XCTUnwrap(registry.cleanupReservationSnapshot()), reservation)
    }

    func testAcquisitionRouteCursorAdvanceReturnsFreshSnapshotWithoutPublishingPartialHandoff() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let expected = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: expected.relayIdentity.sessionIdentity,
            monitorLifecycle: expected.relayIdentity.monitorLifecycle, notificationRevision: 1,
            reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false, observedRoute: nil))
        guard case .retry(let fresh) = try registry.commitAcquisitionRelayAndContext(expected) else {
            return XCTFail("route cursor前进只返回新快照，不切relay")
        }
        XCTAssertGreaterThan(fresh.ownerEventCursor, expected.ownerEventCursor)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.committedRelay)
        guard case .pending(let before) = registry.outputRouteObservationSnapshot() else { return XCTFail("预交接pending必须保留") }
        XCTAssertNil(before.deadline)
        XCTAssertNil(before.ticket)
        fixture.clock.set(200)
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(fresh) else {
            return XCTFail("重折叠后原active receipt仍可合法交接")
        }
        XCTAssertEqual(handoff.routeDeadline?.identity.deadlineAnchorInstant, 200)
        guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else { return XCTFail("需要pending权威采样") }
        XCTAssertEqual(pending.latestObservation?.notificationRevision, 1)
        XCTAssertTrue(pending.topologyChangeHint)
        XCTAssertEqual(pending.reasons.rawValue, 257)
    }

    func testAcquisitionHandoffAtomicallyInstallsSuccessorAndFirstAuthoritativeSamplerWindow() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.configureAndActivate()
        let registry = fixture.registry
        let expected = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        let result = try registry.commitAcquisitionRelayAndContext(expected)
        guard case .committed(let handoff) = result else { return XCTFail("ready必须与权威采样资源一次交接") }
        XCTAssertEqual(handoff.committed, expected)
        XCTAssertNotEqual(handoff.successorContextNonce, expected.contextNonce)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingSuccessorLease)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.contextNonce, handoff.successorContextNonce)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.parentDeadline, fixture.parent)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.sessionReceipts?.process, registry.processAudioSessionReceiptSnapshot())
        XCTAssertNotNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.committedRelay, expected)
        XCTAssertEqual(handoff.routeDeadline?.identity.deadlineAnchorInstant, 100)
        XCTAssertEqual(handoff.routeDeadline?.deadlineInstant, 3_000_000_100)
        XCTAssertEqual(handoff.routeObservation?.sessionIdentity, expected.relayIdentity.sessionIdentity)
        let sampler = try XCTUnwrap(handoff.sampler)
        XCTAssertEqual(registry.phase(of: sampler), .queued)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.routeObservationGateOpen)
        XCTAssertEqual(try registry.commitAcquisitionRelayAndContext(expected), .rejected)
        _ = try claimGraphRoute(registry, lane: fixture.lane,
            observation: try XCTUnwrap(handoff.routeObservation), source: sampler)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.claim(sampler, lane: fixture.lane, family: .sampler)), .rejected,
            "同一准确sampler不能重复claim")
    }

    func testReservationCannotSkipConfigurationActivationAndRelayHandoff() throws {
        let registry = ControlTaskRegistry()
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(
            identity: .init(sessionIdentity: session, nonce: 1), kind: .coldStart, originInstant: 0,
            cap: 15_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        let acquisition = try XCTUnwrap(registry.beginOutputAcquisition(session: session, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000))
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.parentDeadline, parent)
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        XCTAssertTrue(registry.claimStart(acquisition))
        let lifetime = ResourceLifetimeObservation(registry: registry)
        let proof = AcquisitionConfiguredLeaseOwnershipProof(acquisitionTicket: acquisition,
            sessionIdentity: session, leaseID: 1, contextNonce: reservation.contextNonce, ownershipNonce: 1)
        XCTAssertTrue(registry.completeWithOwnedResult(acquisition, ownership: .init(
            reservation: reservation.ticket, contextNonce: reservation.contextNonce,
            mediaServicesEpoch: 0, interruptionEpoch: 0, audioAdmissionFenceRevision: 0,
            payload: .lease(.init(leaseID: 1, object: ResourceLifetimeSpy(lifetime),
                monitor: .init(sessionIdentity: session, lifecycle: 1, object: ResourceLifetimeSpy(lifetime)),
                deactivation: .confirmedInactive(.reservation(proof)))))))
        XCTAssertTrue(try registry.settleOutputAcquisition(acquisition))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(context.phase, .pendingLeaseAcquisition,
            "reservation只取得lease；没有配置、激活和relay原子交接不能变successor")
        XCTAssertEqual(context.contextNonce, reservation.contextNonce)
        XCTAssertEqual(registry.cleanupReservationSnapshot()?.consumedConversions, 0,
            "不得提前消费retained-successor转换身份")
        setTestRouteGate(true, registry: registry)
        XCTAssertNil(try registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: forgedStableCommit(session: context.sessionIdentity), owner: nil))
    }

    func testPendingFactoryResultCannotCommitAfterRouteClosesAndSameCASPreparesExactCleanup() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: retained.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let factory = try XCTUnwrap(registry.claimOutputSuccessor(try XCTUnwrap(rebase.successorClaim)))
        XCTAssertTrue(registry.claimStart(factory))
        let pending = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let candidateIdentity = try XCTUnwrap(pending.candidateBackendIdentity)
        let lifetime = ResourceLifetimeObservation(registry: registry)
        var candidate: ResourceLifetimeSpy? = ResourceLifetimeSpy(lifetime)
        weak var weakCandidate: ResourceLifetimeSpy?
        weakCandidate = candidate
        setTestRouteGate(false, registry: registry)
        XCTAssertTrue(try registry.completeOutputFactory(factory, candidate: candidate),
            "SDK返回与route关闭竞争时，结果必须在同一typed CAS转入准确清理")
        candidate = nil
        XCTAssertFalse(testRouteGate(registry: registry))
        XCTAssertEqual(registry.phase(of: factory), .terminal(.canceled))
        XCTAssertFalse(try registry.settleOutputFactory(factory), "原factory结果只能结算一次")
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(predecessor.phase, .predecessorCleanup)
        XCTAssertEqual(predecessor.candidateBackendIdentity, candidateIdentity)
        let teardown = try XCTUnwrap(predecessor.teardown)
        XCTAssertTrue(registry.claimStart(teardown))
        var disposal = registry.completeOutputTeardown(teardown, backendIdentity: candidateIdentity,
            contextNonce: predecessor.contextNonce)
        XCTAssertNotNil(disposal)
        XCTAssertNotNil(weakCandidate)
        disposal = nil
        XCTAssertNil(weakCandidate)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingSuccessorLease)
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
    }

}
