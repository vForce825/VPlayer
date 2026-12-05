// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
@testable import VPlayerPlayback

final class OutputCleanupRetirementTests: XCTestCase {
    func testRetirementPrepareFailureKeepsOriginalRecordAndClosesCellBeforeReturning() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 1000, initialNamespace: .nonce)
        let (fixture, previous) = try quiescentResumeWaitingForOwner(allocator: allocator)
        let registry = fixture.registry
        XCTAssertEqual(registry.phase(of: previous), .terminal(.completed),
            "audio组合完成已自行退休；仍需验证真实末个非audio owner退休准备失败不丢原槽")
        var last = try allocator.next(in: .nonce)
        while last < UInt64.max - 1 { last = try allocator.next(in: .nonce) }
        do {
            let result = try registry.retireOutputControlRecord(previous)
            XCTAssertEqual(result, .rejected)
        } catch {
            // 准备错误也必须在本次返回以前由同一Cell接纳，不能等下一次barrier。
        }
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .identitySpaceExhausted)
        XCTAssertNotNil(registry.phase(of: previous), "准备失败不能提前丢掉原terminal record")
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertEqual(try registry.retireOutputControlRecord(previous), .retired(followUp: nil),
            "同CAS失败后仍允许准确原record纯清理，不能被user准入guard封死")
        XCTAssertNil(registry.phase(of: previous))
    }

    func testAutomaticTerminalUsesFirstCellFailureInstantInsteadOfDelayedCleanupInstant() throws {
        for confirmedPause in [false, true] {
            let pauseAnchor: UInt64 = 500
            let firstFailureInstant: UInt64 = 1_000
            let delayedTerminalInstant: UInt64 = 8_000_001_000
            let clock = OutputTestClock(pauseAnchor)
            let graph = try OutputGraphFixture(clock: clock)
            let registry = graph.registry
            let installed = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let prepare = try XCTUnwrap(installed.sourceTask)
            XCTAssertTrue(registry.claimStart(prepare))
            XCTAssertTrue(registry.completeOutputPrepare(prepare))
            if confirmedPause {
                _ = try graph.coordinator.begin(contextNonce: installed.contextNonce,
                    reason: .pause, at: pauseAnchor, teardown: false)
                let suspend = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
                XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner?.reason, .pause)
                let suspendSuspension = try claimGraphSuspend(registry, suspend)
                XCTAssertTrue(suspendSuspension.complete(in: registry, preparedPreserved: true))
                XCTAssertEqual(registry.outputResourceContextSnapshot()?.owner?.reason, .pause)
                XCTAssertNil(registry.outputResourceContextSnapshot()?.budget)
            }
            let scheduler = PlaybackDeadlineScheduler(registry: registry)
            let receiver = OutputNoopTerminalCleanupReceiver()
            registry.bindPlaybackRuntime(scheduler: scheduler, receiver: receiver)
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())

            registry.executor.sync {
                clock.set(firstFailureInstant)
                registry.executor.safetyIngress.beginRouteObservation(.init(
                    sessionIdentity: context.sessionIdentity,
                    monitorLifecycle: 1,
                    notificationRevision: 1,
                    reasonBits: 0b1100_0000,
                    topologyChangeHint: false,
                    outputConfigurationChanged: false,
                    observedRoute: nil))
                XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .invalidEvidence)
                clock.set(delayedTerminalInstant)
            }

            registry.notifyPlaybackProgress()
            let failed = try XCTUnwrap(registry.outputResourceContextSnapshot())
            XCTAssertTrue(failed.poisoned)
            XCTAssertEqual(failed.owner?.reason, .terminal)
            XCTAssertEqual(failed.budget?.anchorInstant,
                confirmedPause ? pauseAnchor : firstFailureInstant,
                "延迟自动终态须保留不晚于首次Cell失败的准确清理锚点，不能续杯")
            withExtendedLifetime((graph, scheduler, receiver)) {}
        }
    }

    func testRetirementClockOverflowClosesSameCellWithoutAllocatorStickyAndStillAllowsCleanup() throws {
        let (fixture, ownerTask) = try quiescentResumeWaitingForOwner()
        let registry = fixture.registry
        fixture.stable.acquisition.clock.set(UInt64.max)
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .rejected)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .clockOverflow,
            "新ordinary D的clock加法溢出不能等allocator sticky或下一次barrier")
        XCTAssertNotNil(registry.phase(of: ownerTask))
        XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
        XCTAssertNil(registry.phase(of: ownerTask))
    }

    func testRealConfigurationPhaseRejectsForgedReceiptConsistencyWithoutMutatingAuthority() throws {
        let fixture = try AcquiringOutputFixture()
        _ = try fixture.registry.beginOutputAcquisitionConfiguration(contextNonce: fixture.contextNonce, parent: fixture.parent)
        let current = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        var forged = current
        forged.processReceipt = .init(identity: .init(mediaServicesEpoch: 0, configurationGeneration: 1, receiptNonce: 123),
            actualPolicy: .longFormAudio, preferredFailureReason: nil, multichannelCapability: true,
            planDigest: current.configurationAttempt.plan, attemptLineage: current.configurationAttempt)
        XCTAssertFalse(forged.hasConsistentActivationConfiguration,
            "真实配置未完成时，外来process receipt不能成为可激活事实")
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase(), current)
        XCTAssertNil(fixture.registry.processAudioSessionReceiptSnapshot())
    }

    func testNotificationCrossingInFlightGetterReplacesReturnedRecordAndFinalReleaseReachesZero() throws {
        let fixture = try AcquiringOutputFixture()
        let activation = try fixture.configureAndActivate()
        let registry = fixture.registry
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else {
            return XCTFail("ordinary handoff失败")
        }
        let observation = try XCTUnwrap(handoff.routeObservation)
        let firstSource = try XCTUnwrap(handoff.sampler)
        let staleClaim = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: firstSource)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        fixture.clock.set(200)
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
            monitorLifecycle: observation.monitorLifecycle,
            notificationRevision: staleClaim.notificationRevision + 1,
            reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: false,
            observedRoute: staleClaim.observationHint))
        XCTAssertFalse(try completeGraphRoute(registry, staleClaim, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted,
            "通知穿越的旧getter只能结束自己的单次record，不能提交旧revision")
        guard case .pending(let resampling) = registry.outputRouteObservationSnapshot() else {
            return XCTFail("旧getter返回后必须继续pending")
        }
        let secondSource = try XCTUnwrap(resampling.sampler)
        XCTAssertNotEqual(secondSource, firstSource)
        XCTAssertNil(registry.phase(of: firstSource))
        XCTAssertEqual(registry.phase(of: secondSource), .queued)
        let current = try claimGraphRoute(registry, lane: fixture.lane, observation: observation, source: secondSource)
        fixture.clock.set(210)
        XCTAssertTrue(try completeGraphRoute(registry, current, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
        let arm = try XCTUnwrap(registry.armOutputRouteStability(observation: observation))
        fixture.clock.set(arm.deadlineInstant)
        XCTAssertNotNil(try registry.commitOutputRouteStability(arm))
        XCTAssertNil(registry.phase(of: activation), "组合完成已退休此准确原票")

        let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: retained.contextNonce, reason: .stop,
            at: fixture.clock.read()))
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let deactivate = try registry.enqueueCleanupDeactivation(reservation.ticket)
        XCTAssertEqual(try graphAudioCall(registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        XCTAssertNil(registry.phase(of: deactivate))
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var runner = try XCTUnwrap(registry.claimOwnedResourceReleaseRunner(release)) as OwnedOutputResourceRunner?
        XCTAssertNotNil(runner)
        XCTAssertTrue(registry.complete(release))
        runner = nil
        XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
        XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
        XCTAssertEqual(registry.occupancy.safetySlots, 0)
    }

    func testGenericResourceProducerCannotStartWithoutManagedAdmissionContext() throws {
        for slot: ControlTaskSlot in [.acquire, .factory] {
            let registry = ControlTaskRegistry(allocator: .init())
            let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
            let reservation = try registry.reserveCleanup(resource: .session(session))
            setTestRouteGate(true, registry: registry)
            let task = try registry.enqueue(group: reservation.ticket.workGroup, slot: slot,
                policy: slot == .acquire ? .routeNeutral : .routeSpeculativeRateZero)
            XCTAssertFalse(registry.claimStart(task), "没有真实admission/creation context，SDK不得开始")
            XCTAssertNil(registry.outputResourceContextSnapshot())
        }
    }

    func testRetainOwnerKeepsFinalReservationAndTerminalUpgradeJoinsExactRunningOwner() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let initial = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let reserved = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let recovery = try XCTUnwrap(fixture.coordinator.begin(contextNonce: initial.contextNonce,
            reason: .recovery, at: 200, teardown: false))
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(recovery))
        XCTAssertNotEqual(ownerTask, reserved.task(for: .owner), "可retain恢复不能先消费最终owner预签task")
        XCTAssertNil(registry.phase(of: reserved.task(for: .owner)))
        let stopTask = try XCTUnwrap(fixture.coordinator.advance(owner: recovery))
        XCTAssertEqual(registry.phase(of: ownerTask), .running)
        let terminal = try XCTUnwrap(fixture.coordinator.begin(contextNonce: initial.contextNonce,
            reason: .stop, at: 300))
        XCTAssertNil(registry.outputCleanupOwnerTask(recovery), "旧owner身份不能通过current查询续权")
        XCTAssertEqual(registry.outputCleanupOwnerTask(terminal), ownerTask)
        XCTAssertNil(registry.phase(of: reserved.task(for: .owner)), "在途owner升级只能join原record")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.budget?.anchorInstant, 200)
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertEqual(stop.task, stopTask)
        let stopSuspension = try claimGraphSuspend(registry, stop)
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        let teardown = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(registry.claimStart(teardown))
        XCTAssertNotNil(fixture.coordinator.completeTeardown(teardown, backend: fixture.lifecycle.backendIdentity,
            contextNonce: predecessor.contextNonce))
        let monitor = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(fixture.coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let deactivate = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        XCTAssertEqual(try graphAudioCall(registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        let release = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        var runner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(runner)
        runner = nil
        XCTAssertTrue(registry.complete(release))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertTrue(registry.releaseCleanupReservation(reserved.ticket))
    }

    func testRenewFailureBeforeOrDuringPreparationUsesOriginalReservationForCompleteFinalCleanup() throws {
        for exhaustedBeforeCall in [false, true] {
            let exhaustedNamespace: PlaybackIdentityNamespace = exhaustedBeforeCall ? .activation : .controlTask
            let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 128,
                initialNamespace: exhaustedNamespace)
            let fixture = try StableOutputFixture(allocator: allocator)
            let registry = fixture.registry
            let original = try XCTUnwrap(registry.cleanupReservationSnapshot())
            XCTAssertTrue(registry.seal(original.ticket.workGroup))
            let contextNonce = try XCTUnwrap(registry.outputResourceContextSnapshot()).contextNonce
            if exhaustedBeforeCall {
                while !allocator.isExhausted { _ = try? allocator.next(in: .activation) }
            } else {
                while try allocator.next(in: .controlTask) != UInt64.max {}
            }
            XCTAssertNil(try? registry.renewOutputCycle(contextNonce: contextNonce))
            XCTAssertTrue(allocator.isExhausted)
            XCTAssertEqual(registry.cleanupReservationSnapshot()?.ticket, original.ticket)
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            XCTAssertTrue(context.poisoned)
            XCTAssertEqual(context.disposition, .releaseAfterTeardown)
            XCTAssertNotNil(context.budget, "耗尽后不能丢掉最后清理期限")
            XCTAssertNotNil(registry.phase(of: original.task(for: .owner)))
            let owner = try XCTUnwrap(context.owner)
            let coordinator = OutputCleanupCoordinator(registry: registry)
            let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
            XCTAssertTrue(registry.claimStart(monitor))
            XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
            let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
            XCTAssertEqual(try graphAudioCall(registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
            let release = try XCTUnwrap(coordinator.advance(owner: owner))
            var runner = registry.claimOwnedResourceReleaseRunner(release)
            XCTAssertNotNil(runner)
            runner = nil
            XCTAssertTrue(registry.complete(release))
            XCTAssertTrue(registry.complete(original.task(for: .owner)))
            XCTAssertTrue(registry.releaseCleanupReservation(original.ticket))
            XCTAssertEqual(registry.occupancy.groups, 0)
            XCTAssertEqual(registry.occupancy.reservedSafetySlots, 0)
        }
    }

    func testRenewCycleJoinsRetiredDescendantRecordsAndRemovesSealedDescendantGroupsAtomically() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let original = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let child = try registry.createGroup(resource: original.ticket.workGroup.resourceIdentity,
            parent: original.ticket.workGroup)
        let task = try registry.enqueue(group: child, slot: .accounting, policy: .routeNeutral)
        XCTAssertTrue(registry.claimStart(task))
        XCTAssertTrue(registry.complete(task))
        XCTAssertTrue(registry.seal(original.ticket.workGroup))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertNil(try registry.renewOutputCycle(contextNonce: context.contextNonce),
            "terminal不是retired，旧descendant record尚在就不能换票")
        XCTAssertEqual(registry.cleanupReservationSnapshot()?.ticket, original.ticket)
        XCTAssertEqual(try registry.retireOutputControlRecord(task), .retired(followUp: nil))
        let renewed = try XCTUnwrap(registry.renewOutputCycle(contextNonce: context.contextNonce))
        XCTAssertNotEqual(renewed, original.ticket)
        XCTAssertEqual(registry.occupancy.groups, 2, "旧sealed descendant随同CAS退还，不遗留断开的group")
        XCTAssertThrowsError(try registry.enqueue(group: child, slot: .accounting, policy: .routeNeutral))
        XCTAssertThrowsError(try registry.enqueueReservedCleanup(original.ticket, stage: .owner))
    }

    func testManagedFactoryRejectsGenericOwnedResultInsteadOfLosingTypedJoinResponsibility() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let factory = try XCTUnwrap(registry.claimOutputSuccessor(try XCTUnwrap(rebase.successorClaim)))
        XCTAssertTrue(registry.claimStart(factory))
        let pending = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let ownership = OutputResourceOwnership(reservation: pending.reservation,
            contextNonce: pending.contextNonce, mediaServicesEpoch: 0, interruptionEpoch: 0,
            audioAdmissionFenceRevision: 0,
            payload: .monitor(.init(sessionIdentity: pending.sessionIdentity, lifecycle: 1,
                object: ResourceLifetimeSpy(ResourceLifetimeObservation(registry: registry)))))
        XCTAssertFalse(registry.completeWithOwnedResult(factory, ownership: ownership),
            "factory只接纳准确candidate/no-object typed结果，不接受任意资源包")
        XCTAssertEqual(registry.phase(of: factory), .running)
        XCTAssertTrue(try registry.completeOutputFactory(factory, candidate: nil))
    }

    func testGenericFactoryCompletionCannotInventNoObjectReceipt() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let factory = try XCTUnwrap(registry.claimOutputSuccessor(try XCTUnwrap(rebase.successorClaim)))
        XCTAssertTrue(registry.claimStart(factory))
        XCTAssertFalse(registry.complete(factory), "generic completion不能代替准确factory no-object结果")
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .rejected)
        XCTAssertTrue(try registry.completeOutputFactory(factory, candidate: nil))
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingSuccessorLease)
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
    }

    func testFactoryCandidateRemainsOwnedByOriginalRecordWhenInstallAndCleanupPreparationFail() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let claim = try XCTUnwrap(rebase.successorClaim)
        let factory = try XCTUnwrap(registry.claimOutputSuccessor(claim))
        XCTAssertTrue(registry.claimStart(factory))
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let blockedPrepare = try registry.enqueue(group: reservation.ticket.workGroup, slot: .prepare, policy: .routeSpeculativeRateZero)
        let blockedTeardown = try registry.enqueue(group: reservation.ticket.ownerGroup, slot: .teardown, policy: .safetyBypass)
        var candidate: ResourceLifetimeSpy? = ResourceLifetimeSpy(ResourceLifetimeObservation(registry: registry))
        weak var weakCandidate = candidate
        _ = try? registry.completeOutputFactory(factory, candidate: candidate)
        candidate = nil
        XCTAssertNotNil(weakCandidate, "安装与fallback准备都失败仍必须由原record持有准确candidate，不得锁外丢失")
        XCTAssertFalse(try registry.completeOutputFactory(factory, candidate: nil),
            "原候选已归档，二次无对象完成不能覆盖尚未settle的责任")
        XCTAssertNotNil(weakCandidate)
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .rejected)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingCreation,
            "无可安装的清理命令时不能半提交predecessor")
        XCTAssertNotNil(registry.phase(of: reservation.task(for: .owner)), "准备失败的终态owner仍有真实父record")
        XCTAssertEqual(try registry.retireOutputControlRecord(blockedPrepare), .retired(followUp: nil))
        XCTAssertTrue(registry.claimStart(blockedTeardown))
        XCTAssertTrue(registry.complete(blockedTeardown))
        XCTAssertEqual(try registry.retireOutputControlRecord(blockedTeardown), .retired(followUp: nil))
        XCTAssertTrue(try registry.settleOutputFactory(factory))
        XCTAssertFalse(try registry.settleOutputFactory(factory), "准确结果只能转移一次")
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(predecessor.phase, .predecessorCleanup)
        let teardown = try XCTUnwrap(predecessor.teardown)
        XCTAssertTrue(registry.claimStart(teardown))
        var disposal = registry.completeOutputTeardown(teardown, backendIdentity: try XCTUnwrap(predecessor.candidateBackendIdentity),
            contextNonce: predecessor.contextNonce)
        XCTAssertNotNil(disposal)
        XCTAssertNotNil(weakCandidate, "准确teardown之后先交付锁外disposal runner")
        disposal = nil
        XCTAssertNil(weakCandidate, "runner释放才释放候选对象")
        weakCandidate = nil
    }

    func testInstalledNonAllocatorSafetyFailureUsesOriginalTerminalCleanupChain() throws {
        let allocator = PlaybackIdentityAllocator()
        let fixture = try OutputGraphFixture(allocator: allocator)
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: context.sessionIdentity,
            monitorLifecycle: 1, notificationRevision: 1, reasonBits: 128, topologyChangeHint: false,
            outputConfigurationChanged: false, observedRoute: nil))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .invalidEvidence)
        XCTAssertFalse(allocator.isExhausted)
        let owner = try XCTUnwrap(try? fixture.coordinator.begin(contextNonce: context.contextNonce, reason: .stop, at: 200),
            "非allocator sticky failure也必须接管原清理票")
        XCTAssertEqual(owner.reason, .terminal)
        XCTAssertTrue(try XCTUnwrap(registry.outputResourceContextSnapshot()).poisoned)
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertEqual(try fixture.coordinator.begin(contextNonce: context.contextNonce, reason: .stop, at: 201), owner)
        let stopSuspension = try claimGraphSuspend(registry, stop)
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        let teardown = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(registry.claimStart(teardown))
        XCTAssertNotNil(fixture.coordinator.completeTeardown(teardown, backend: fixture.lifecycle.backendIdentity,
            contextNonce: predecessor.contextNonce))
        let monitor = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(fixture.coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let deactivate = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        XCTAssertEqual(try graphAudioCall(registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        let release = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
        var runner: OwnedOutputResourceRunner? = try XCTUnwrap(registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertNotNil(runner)
        runner = nil
        XCTAssertTrue(registry.complete(release))
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.failure, .invalidEvidence)
    }

    func testMonitorDeactivateAndReleaseTimeoutKeepOriginalRecordsJoinedAndPoisoned() throws {
        for stage in 1...3 {
            let fixture = try StableOutputFixture()
            let registry = fixture.registry
            let coordinator = OutputCleanupCoordinator(registry: registry)
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(coordinator.begin(contextNonce: context.contextNonce, reason: .stop,
                at: fixture.acquisition.clock.read()))
            let budget = try XCTUnwrap(registry.outputResourceContextSnapshot()?.budget)
            let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
            let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
            XCTAssertTrue(registry.claimStart(monitor))
            var blocked = monitor
            var runner: OwnedOutputResourceRunner?
            var deactivationRequest: AudioSessionBlockingCallRequest?
            if stage >= 2 {
                XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
                blocked = try XCTUnwrap(coordinator.advance(owner: owner))
                deactivationRequest = try claimGraphAudioCall(registry, lane: fixture.lane, blocked)
            }
            if stage == 3 {
                XCTAssertEqual(try completeGraphAudioCall(registry, lane: fixture.lane,
                    try XCTUnwrap(deactivationRequest), .deactivation(.succeeded)).disposition, .settled)
                blocked = try XCTUnwrap(coordinator.advance(owner: owner))
                runner = registry.claimOwnedResourceReleaseRunner(blocked)
                XCTAssertNotNil(runner)
            }
            fixture.acquisition.clock.set(budget.deadlineInstant)
            XCTAssertTrue(registry.timeoutOutputCleanup(budget), "阶段\(stage)必须保留原绝对预算并发布poison")
            XCTAssertTrue(try XCTUnwrap(registry.outputResourceContextSnapshot()).poisoned)
            XCTAssertEqual(registry.phase(of: blocked), .running)
            XCTAssertFalse(registry.releaseCleanupReservation(reservation.ticket))
            XCTAssertNil(try coordinator.advance(owner: owner))
            let terminal = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
            if stage == 1 {
                XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
                blocked = try XCTUnwrap(coordinator.advance(owner: terminal))
                deactivationRequest = try claimGraphAudioCall(registry, lane: fixture.lane, blocked)
            }
            if stage < 3 {
                XCTAssertEqual(try completeGraphAudioCall(registry, lane: fixture.lane,
                    try XCTUnwrap(deactivationRequest), .deactivation(.succeeded)).disposition, .settled)
                blocked = try XCTUnwrap(coordinator.advance(owner: terminal))
                runner = registry.claimOwnedResourceReleaseRunner(blocked)
                XCTAssertNotNil(runner)
            }
            runner = nil
            XCTAssertTrue(registry.complete(blocked))
            XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
            XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
        }
    }

    func testInstalledInitialOriginBecomesExactReplacementAndTwoSuccessorRoundsCannotResignOrDoubleClaim() throws {
        let fixture = try OutputGraphFixture()
        let registry = fixture.registry
        let clock = fixture.stable.acquisition.clock
        let semantic = try XCTUnwrap(fixture.stable.stable.authority.semanticIdentity)
        var previousClaim: OutputSuccessorClaim?
        for round in 1...2 {
            let installed = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let prepare = try XCTUnwrap(installed.sourceTask)
            XCTAssertTrue(registry.claimStart(prepare))
            XCTAssertTrue(registry.completeOutputPrepare(prepare))
            guard case .backend(_, let lifecycle?, _, _, _) = registry.ownedResourceSnapshot()?.payload else {
                return XCTFail("第\(round)轮必须持有准确installed lifecycle")
            }
            let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: installed.contextNonce,
                reason: .recovery, at: UInt64(300 + round), teardown: true))
            let suspend = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
            let suspendSuspension = try claimGraphSuspend(registry, suspend)
            XCTAssertTrue(suspendSuspension.complete(in: registry, preparedPreserved: false))
            let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
            XCTAssertTrue(registry.claimStart(retirement))
            XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: lifecycle))
            let retired = try XCTUnwrap(registry.outputResourceContextSnapshot())
            XCTAssertEqual(retired.phase, .predecessorCleanup,
                "已确定teardown时retirement确认必须同CAS进入predecessor，不能停在无lifecycle installed")
            XCTAssertEqual(retired.claimOrigin, .replacement(owner))
            XCTAssertNil(retired.teardown, "teardown command仍由advance在delivery/drain边界后准备")
            let teardown = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
            let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
            XCTAssertEqual(predecessor.contextNonce, retired.contextNonce,
                "advance不能二次消费predecessor conversion或重签context")
            XCTAssertEqual(predecessor.claimOrigin, retired.claimOrigin)
            XCTAssertTrue(registry.claimStart(teardown))
            XCTAssertNotNil(fixture.coordinator.completeTeardown(teardown, backend: lifecycle.backendIdentity,
                contextNonce: predecessor.contextNonce))
            let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
            XCTAssertEqual(retained.claimOrigin, .replacement(owner),
                "一旦真实backend安装并teardown，初始谱系必须收敛为准确replacement owner")
            XCTAssertEqual(try registry.retireOutputControlRecord(suspend.task), .retired(followUp: nil))
            XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
            XCTAssertEqual(try registry.retireOutputControlRecord(teardown), .retired(followUp: nil))
            let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
            XCTAssertTrue(registry.complete(ownerTask))
            XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
            XCTAssertNotNil(try registry.renewOutputCycle(contextNonce: retained.contextNonce))
            guard case .open(let open) = registry.outputRouteObservationSnapshot() else {
                return XCTFail("第\(round)轮teardown后必须保留准确route authority供真实getter重验")
            }
            clock.set(clock.read() + 10)
            registry.executor.safetyIngress.beginRouteObservation(.init(sessionIdentity: retained.sessionIdentity,
                monitorLifecycle: open.monitorLifecycle, notificationRevision: open.routeObservationRevision + 1,
                reasonBits: 1, topologyChangeHint: false, outputConfigurationChanged: false,
                observedRoute: semantic))
            guard case .pending(let pending) = registry.outputRouteObservationSnapshot() else {
                return XCTFail("第\(round)轮闭门后必须由具名通知建立新pending getter")
            }
            let sample = try claimGraphRoute(registry, lane: fixture.lane, observation: try XCTUnwrap(pending.ticket),
                source: try XCTUnwrap(pending.sampler))
            XCTAssertTrue(try completeGraphRoute(registry, sample, snapshot: GraphRouteSnapshot.builtIn).disposition == .accepted)
            let stability = try XCTUnwrap(registry.armOutputRouteStability(observation: sample.observation))
            clock.set(stability.deadlineInstant)
            let freshStable = try XCTUnwrap(registry.commitOutputRouteStability(stability))
            let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: retained.contextNonce,
                stableCommit: freshStable, owner: owner))
            XCTAssertEqual(try registry.rebaseRetainedOutput(contextNonce: rebase.contextNonce,
                stableCommit: freshStable, owner: owner), rebase,
                "同一当前stable/owner的重复rebase只能返回原准确实例，不能重签claim")
            let claim = try XCTUnwrap(rebase.successorClaim)
            if let previousClaim { XCTAssertNil(try registry.claimOutputSuccessor(previousClaim)) }
            let factory = try XCTUnwrap(registry.claimOutputSuccessor(claim))
            XCTAssertNil(try registry.claimOutputSuccessor(claim), "同一successor claim只能消费一次")
            XCTAssertTrue(registry.claimStart(factory))
            XCTAssertTrue(try registry.completeOutputFactory(factory,
                candidate: OutputGraphPlaybackBackend(identity: try XCTUnwrap(
                    registry.outputResourceContextSnapshot()?.candidateBackendIdentity))))
            XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
            previousClaim = claim
        }
    }

    func testQueuedAcquisitionCancellationProducesExactNotInvokedEmptyProof() throws {
        let registry = ControlTaskRegistry()
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(identity: .init(sessionIdentity: session, nonce: 1),
            kind: .coldStart, originInstant: 0, cap: 15_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        let acquire = try XCTUnwrap(registry.beginOutputAcquisition(session: session, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000))
        registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(OutputCleanupCoordinator(registry: registry).begin(contextNonce: context.contextNonce, reason: .terminal, at: 1))
        XCTAssertFalse(registry.claimStart(acquire))
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.acquisitionNoLeaseReceipt,
            .init(acquisitionTicket: acquire, outcome: .canceledBeforeClaim))
        guard case .reset(let proof) = try registry.issueOutputDrainProof(owner: owner, kind: .reset) else {
            return XCTFail("排队原record取消应由同CAS签发not-invoked责任")
        }
        XCTAssertEqual(proof.resultingResourceShape, .noResources)
    }

    func testAcquisitionTimeoutJoinsRunningSourceAndLateLeaseInheritsOriginalCleanupBudget() throws {
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(clock: clock)
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(identity: .init(sessionIdentity: session, nonce: 1),
            kind: .coldStart, originInstant: 0, cap: 15_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        let acquire = try XCTUnwrap(registry.beginOutputAcquisition(session: session, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000))
        XCTAssertNil(registry.outputResourceContextSnapshot()?.acquisitionDeadline)
        XCTAssertTrue(registry.claimStart(acquire))
        let deadline = try XCTUnwrap(registry.outputResourceContextSnapshot()?.acquisitionDeadline)
        XCTAssertEqual(deadline.anchorInstant, 100)
        XCTAssertEqual(deadline.deadlineInstant, 5_000_000_100)
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        clock.set(deadline.deadlineInstant)
        XCTAssertTrue(registry.timeoutOutputAcquisition(deadline))
        let timedOut = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(timedOut.poisoned)
        XCTAssertEqual(timedOut.disposition, .releaseAfterTeardown)
        XCTAssertEqual(timedOut.budget?.anchorInstant, deadline.deadlineInstant)
        XCTAssertEqual(registry.phase(of: acquire), .cancelRequested)
        XCTAssertFalse(registry.releaseCleanupReservation(reservation.ticket))
        XCTAssertNil(try registry.beginOutputAcquisition(session: session, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000))
        let lifetime = ResourceLifetimeObservation(registry: registry)
        let proof = AcquisitionConfiguredLeaseOwnershipProof(acquisitionTicket: acquire, sessionIdentity: session,
            leaseID: 1, contextNonce: reservation.contextNonce, ownershipNonce: 1)
        XCTAssertTrue(registry.completeWithOwnedResult(acquire, ownership: .init(reservation: reservation.ticket,
            contextNonce: reservation.contextNonce, mediaServicesEpoch: 0, interruptionEpoch: 0, audioAdmissionFenceRevision: 0,
            payload: .lease(.init(leaseID: 1, object: ResourceLifetimeSpy(lifetime),
                monitor: .init(sessionIdentity: session, lifecycle: 1, object: ResourceLifetimeSpy(lifetime)),
                deactivation: .confirmedInactive(.reservation(proof)))))))
        clock.set(6_000_000_100)
        XCTAssertTrue(try registry.settleOutputAcquisition(acquire))
        let late = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertEqual(late.phase, .leaseOnlyCleanup)
        XCTAssertTrue(late.poisoned)
        XCTAssertEqual(late.parentDeadline, parent)
        XCTAssertEqual(late.budget, timedOut.budget)
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(late.owner)
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertNotNil(registry.claimOwnedResourceReleaseRunner(release))
    }

    func testExplicitNoLeaseCompletionProvidesEmptyDrainEvidenceWhileGenericCompleteCannot() throws {
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(clock: clock)
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(identity: .init(sessionIdentity: session, nonce: 1),
            kind: .coldStart, originInstant: 0, cap: 15_000_000_000, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        let acquire = try XCTUnwrap(registry.beginOutputAcquisition(session: session, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000))
        XCTAssertTrue(registry.claimStart(acquire))
        registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(OutputCleanupCoordinator(registry: registry).begin(
            contextNonce: context.contextNonce, reason: .terminal, at: 200))
        XCTAssertFalse(registry.complete(acquire), "generic completion不能证明真实没有取得lease")
        XCTAssertNil(try registry.issueOutputDrainProof(owner: owner, kind: .reset))
        XCTAssertTrue(registry.completeOutputAcquisitionWithoutLease(acquire))
        guard case .reset(let proof) = try registry.issueOutputDrainProof(owner: owner, kind: .reset) else {
            return XCTFail("明确原source no-lease终态才能签发empty proof")
        }
        XCTAssertEqual(proof.resultingResourceShape, .noResources)
        XCTAssertEqual(registry.registeredOutputDrainProof(), .reset(proof))
        XCTAssertFalse(registry.releaseCleanupReservation(context.reservation),
            "准确no-lease仍不能越过尚未完成的最终owner")
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(registry.claimStart(ownerTask))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertTrue(registry.releaseCleanupReservation(context.reservation))
        XCTAssertNil(registry.outputResourceContextSnapshot())
        XCTAssertEqual(registry.occupancy.groups, 0)
    }

    func testLeaseWithoutMonitorSkipsMonitorStopButRequiresLeaseRunnerAndFinalOwnerBeforeEmpty() throws {
        let fixture = try OwnedResourceFixture()
        let registry = fixture.registry
        let acquire = fixture.acquisition
        XCTAssertTrue(registry.claimStart(acquire))
        var lease: ResourceLifetimeSpy? = ResourceLifetimeSpy(fixture.lifetime)
        weak var weakLease: ResourceLifetimeSpy?
        weakLease = lease
        XCTAssertTrue(registry.completeWithOwnedResult(acquire, ownership: .init(
            reservation: fixture.reservation.ticket, contextNonce: fixture.reservation.contextNonce,
            mediaServicesEpoch: 0, interruptionEpoch: 0, audioAdmissionFenceRevision: 0,
            payload: .lease(.init(leaseID: 1, object: try XCTUnwrap(lease), monitor: nil,
                deactivation: .confirmedInactive(.reservation(.init(acquisitionTicket: acquire,
                    sessionIdentity: fixture.session, leaseID: 1,
                    contextNonce: fixture.reservation.contextNonce, ownershipNonce: 1))))))))
        XCTAssertTrue(try registry.settleOutputAcquisition(acquire))
        XCTAssertEqual(try registry.retireOutputControlRecord(acquire), .retired(followUp: nil))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: context.contextNonce, reason: .stop, at: 200))
        let release = try XCTUnwrap(coordinator.advance(owner: owner),
            "无monitor的合法lease不得虚构monitor-stop SDK工作")
        XCTAssertEqual(release, fixture.reservation.task(for: .leaseRelease))
        XCTAssertNil(try registry.beginOutputMonitorDelivery(contextNonce: context.contextNonce))
        XCTAssertNil(try registry.beginOutputMonitorStop(contextNonce: context.contextNonce))
        var runner = try XCTUnwrap(registry.claimOwnedResourceReleaseRunner(release)) as OwnedOutputResourceRunner?
        XCTAssertNotNil(runner)
        lease = nil
        XCTAssertFalse(registry.releaseCleanupReservation(fixture.reservation.ticket),
            "runner强持有且原release record未终态时不得报告empty")
        XCTAssertTrue(registry.complete(release))
        XCTAssertFalse(registry.releaseCleanupReservation(fixture.reservation.ticket),
            "最终owner未完成时仍不得释放整张reservation")
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertTrue(registry.releaseCleanupReservation(fixture.reservation.ticket))
        XCTAssertNotNil(weakLease)
        runner = nil
        XCTAssertNil(weakLease)
    }

    func testMonitorOnlyRequiresDeliveryACKStopAndRunnerTerminalBeforeEmpty() throws {
        let fixture = try OwnedResourceFixture()
        let registry = fixture.registry
        let acquire = fixture.acquisition
        XCTAssertTrue(registry.claimStart(acquire))
        var monitor: ResourceLifetimeSpy? = ResourceLifetimeSpy(fixture.lifetime)
        weak var weakMonitor: ResourceLifetimeSpy?
        weakMonitor = monitor
        XCTAssertTrue(registry.completeWithOwnedResult(acquire, ownership: .init(
            reservation: fixture.reservation.ticket, contextNonce: fixture.reservation.contextNonce,
            mediaServicesEpoch: 0, interruptionEpoch: 0, audioAdmissionFenceRevision: 0,
            payload: .monitor(.init(sessionIdentity: fixture.session, lifecycle: 1,
                object: try XCTUnwrap(monitor))))))
        XCTAssertTrue(try registry.settleOutputAcquisition(acquire))
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .routeMonitorCleanup)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let delivery = try XCTUnwrap(registry.beginOutputMonitorDelivery(contextNonce: context.contextNonce))
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: context.contextNonce, reason: .stop, at: 200))
        XCTAssertNil(try coordinator.advance(owner: owner), "未ACK的delivery必须阻止monitor-stop登记")
        XCTAssertTrue(registry.acknowledgeOutputMonitorDelivery(delivery))
        let stop = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(stop))
        XCTAssertTrue(coordinator.completeMonitorStop(stop, lifecycle: try graphMonitorLifecycle(registry)))
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var runner = try XCTUnwrap(registry.claimOwnedResourceReleaseRunner(release)) as OwnedOutputResourceRunner?
        XCTAssertNotNil(runner)
        monitor = nil
        XCTAssertFalse(registry.releaseCleanupReservation(fixture.reservation.ticket))
        XCTAssertTrue(registry.complete(release))
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertTrue(registry.releaseCleanupReservation(fixture.reservation.ticket))
        XCTAssertNotNil(weakMonitor)
        runner = nil
        XCTAssertNil(weakMonitor)
    }

    func testNextSessionReusesActualProcessReceiptWithoutConfigurationCommands() throws {
        let first = try AcquiringOutputFixture()
        let registry = first.registry
        let activation = try first.configureAndActivate()
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else {
            return XCTFail("首次真实交接失败")
        }
        let process = try XCTUnwrap(registry.processAudioSessionReceiptSnapshot())
        XCTAssertNil(registry.phase(of: activation), "组合完成已退休此准确原票")
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: handoff.successorContextNonce, reason: .stop, at: 2))
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let deactivate = try registry.enqueueCleanupDeactivation(reservation.ticket)
        XCTAssertEqual(try graphAudioCall(registry, lane: first.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        XCTAssertNil(registry.phase(of: deactivate))
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var runner = try XCTUnwrap(registry.claimOwnedResourceReleaseRunner(release)) as OwnedOutputResourceRunner?
        XCTAssertNotNil(runner)
        XCTAssertTrue(registry.complete(release))
        runner = nil
        XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
        XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
        XCTAssertNil(registry.outputRouteObservationSnapshot(), "旧lease的route state不能跨session遗留")
        XCTAssertEqual(registry.processAudioSessionReceiptSnapshot(), process)
        let second = try AcquiringOutputFixture(registry: registry, sessionID: 2, audioLane: first.lane)
        XCTAssertNil(try registry.beginOutputAcquisitionConfiguration(contextNonce: second.contextNonce, parent: second.parent),
            "普通release/new play不能重跑仍有效的配置计划")
        let next = try XCTUnwrap(registry.beginOutputAcquisitionActivation(contextNonce: second.contextNonce))
        XCTAssertEqual(registry.registeredAudioSessionPhase()?.processReceipt, process)
        _ = try claimGraphAudioCall(registry, lane: first.lane, next)
    }

    func testAcquisitionOwnsOriginalParentBeforeAnyConfigurationAndRejectsReplacement() throws {
        let fixture = try AcquiringOutputFixture()
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.parentDeadline, fixture.parent)
        let forged: CurrentPlaybackOperationDeadlineTicket
        switch fixture.parent {
        case .coldStart(var value): value.accumulatedEffectiveTime = 1; forged = .coldStart(value)
        case .outputRecovery: return XCTFail("fixture应为原冻结cold-start")
        }
        XCTAssertNil(try fixture.registry.beginOutputAcquisitionConfiguration(
            contextNonce: fixture.contextNonce, parent: forged), "首次配置不能用旁路字段覆盖acquisition admission的parent")
        XCTAssertEqual(fixture.registry.occupancy.safetySlots, 0)
    }

    func testAcquisitionReadyBeganReturnsToAwaitingWithoutReconfiguring() throws {
        let fixture = try AcquiringOutputFixture()
        let first = try fixture.configureAndActivate()
        let receipt = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase()?.processReceipt)
        XCTAssertNil(fixture.registry.phase(of: first))
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        XCTAssertNil(try fixture.registry.beginOutputAcquisitionActivation(contextNonce: fixture.contextNonce))
        fixture.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        let next = try XCTUnwrap(fixture.registry.beginOutputAcquisitionActivation(contextNonce: fixture.contextNonce))
        XCTAssertNotEqual(next, first)
        XCTAssertEqual(fixture.registry.registeredAudioSessionPhase()?.processReceipt, receipt)
        XCTAssertEqual(try graphAudioCall(fixture.registry, lane: fixture.lane, next, .activation(nil)).disposition, .accepted)
        XCTAssertNotNil(fixture.registry.outputAcquisitionCommitSnapshot())
    }

    func testAcquisitionReadyStopTransfersWholeLeaseAndOriginalActiveAuthority() throws {
        let fixture = try AcquiringOutputFixture()
        let activation = try fixture.configureAndActivate()
        let disposition = fixture.registry.ownedDeactivationDisposition()
        let owner = try XCTUnwrap(OutputCleanupCoordinator(registry: fixture.registry).begin(
            contextNonce: fixture.contextNonce, reason: .stop, at: 10))
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertEqual(context.phase, .leaseOnlyCleanup)
        XCTAssertNotEqual(context.contextNonce, fixture.contextNonce)
        XCTAssertEqual(context.owner, owner)
        XCTAssertEqual(fixture.registry.ownedDeactivationDisposition(), disposition)
        XCTAssertNil(fixture.registry.phase(of: activation), "原已完成activation退休后，资源仍完整持有原active责任")
        XCTAssertNil(try fixture.registry.beginOutputAcquisitionActivation(contextNonce: context.contextNonce))
    }

    func testAcquisitionConfigurationAndActivationUseThreeSeparateAccurateRecords() throws {
        let fixture = try AcquiringOutputFixture()
        let registry = fixture.registry
        let category = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(
            contextNonce: fixture.contextNonce, parent: fixture.parent))
        let categoryResult = try graphAudioCall(registry, lane: fixture.lane, category, .configuration(.categorySucceeded))
        XCTAssertNil(registry.registeredAudioSessionPhase()?.processReceipt, "category成功不是完整process receipt")
        XCTAssertNil(registry.phase(of: category))
        let multichannel = try XCTUnwrap(categoryResult.followUp)
        XCTAssertNotEqual(category, multichannel)
        let capabilityRequest = try claimGraphAudioCall(registry, lane: fixture.lane, multichannel)
        let capabilityResult = try completeGraphAudioCall(registry, lane: fixture.lane, capabilityRequest,
            .configuration(.multichannelCapability(true)))
        XCTAssertEqual(capabilityResult.disposition, .accepted)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: capabilityRequest.permit,
            result: .configuration(.multichannelCapability(true))), lane: fixture.lane)), .rejected)
        XCTAssertNotNil(registry.registeredAudioSessionPhase()?.processReceipt)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingLeaseAcquisition)
        XCTAssertNil(registry.phase(of: multichannel))
        let activation = try XCTUnwrap(capabilityResult.followUp)
        XCTAssertNotEqual(activation, multichannel)
        let activationRequest = try claimGraphAudioCall(registry, lane: fixture.lane, activation)
        XCTAssertNil(registry.outputAcquisitionCommitSnapshot(), "未返回的SDK调用不能提供active事实")
        XCTAssertEqual(try completeGraphAudioCall(registry, lane: fixture.lane, activationRequest, .activation(nil)).disposition, .accepted)
        XCTAssertEqual(registry.executor.performAudioSessionCall(.complete(.init(permit: activationRequest.permit,
            result: .activation(nil)), lane: fixture.lane)), .rejected)
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .pendingLeaseAcquisition,
            "activation只进入ready，最终relay/context交接仍未发生")
    }

    func testTimeoutKeepsOriginalStopAndForcedRetirementJoinedUntilLateReceipt() throws {
        let fixture = try OutputGraphFixture()
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: context.contextNonce, reason: .stop, at: 100))
        let stop = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(fixture.registry, stop)
        fixture.stable.acquisition.clock.set(stop.anchorInstant + 1_000_000_000)
        XCTAssertTrue(fixture.registry.timeoutOutputSuspend(stop))
        XCTAssertEqual(fixture.registry.phase(of: stop.task), .running)
        XCTAssertTrue(try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()).poisoned)
        XCTAssertNil(try fixture.coordinator.advance(owner: owner), "旧owner不可在timeout抢占后继续")
        let terminal = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.owner)
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: terminal))
        XCTAssertTrue(fixture.registry.claimStart(retirement))
        XCTAssertFalse(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        XCTAssertTrue(stopSuspension.complete(in: fixture.registry, preparedPreserved: true))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        XCTAssertNotNil(try fixture.coordinator.advance(owner: terminal))
        XCTAssertTrue(try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()).poisoned)
    }

    func testConvertedLeaseJoinsExactActivationThenDeactivatesAfterMonitor() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let activation = fixture.ticket
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, activation)
        XCTAssertTrue(fixture.registry.transferActivationDisposition(activation))
        let coordinator = OutputCleanupCoordinator(registry: fixture.registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: phase.identity.contextNonce, reason: .stop, at: 1))
        let cleanup = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertEqual(cleanup.contextNonce, phase.identity.contextNonce,
            "真实图必须保留原context，才能join准确在途activation")
        XCTAssertEqual(cleanup.disposition, .releaseAfterTeardown)
        XCTAssertThrowsError(try fixture.registry.enqueueCleanupDeactivation(cleanup.reservation))
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(fixture.registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(fixture.registry)))
        XCTAssertNil(try coordinator.advance(owner: owner))
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .activation(nil)).disposition, .settled)
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner), "coordinator必须接管原record并自动安装唯一deactivate")
        XCTAssertNil(fixture.registry.phase(of: activation), "责任转移后原terminal音频record必须先退休以释放唯一slot")
        XCTAssertEqual(try graphAudioCall(fixture.registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertNotNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
    }

    func testRetainedPendingAcquisitionDoesNotStopMonitorBeforeReleaseDisposition() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let coordinator = OutputCleanupCoordinator(registry: fixture.registry)
        let owner = try XCTUnwrap(coordinator.begin(
            contextNonce: context.contextNonce, reason: .recovery, at: 1, teardown: false
        ))
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.disposition,
            .retainForSession(context.sessionIdentity))
        XCTAssertNil(try coordinator.advance(owner: owner),
            "保留中的pending acquisition不能因为cleanup advance而停止monitor")
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot()?.monitorStop)
        XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.monitorStopped == true)
    }

    func testStopRevokesOutputPermitInTheSameResourceCAS() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        fixture.registry.executor.sync {
            _ = fixture.registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) {
                $0.outputPermitPresent = true
                $0.readinessOpen = true
            }
        }
        XCTAssertNotNil(try OutputCleanupCoordinator(registry: fixture.registry).begin(
            contextNonce: fixture.reservation.contextNonce, reason: .stop, at: 10))
        XCTAssertFalse(fixture.registry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertFalse(fixture.registry.executor.safetyIngress.snapshot.readinessOpen)
    }

    func testFactoryNoObjectAfterReleaseWinsKeepsAccurateLeaseOnlyBarrier() throws {
        let fixture = try StableOutputFixture()
        let retained = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(fixture.registry.rebaseRetainedOutput(contextNonce: retained.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let claim = try XCTUnwrap(rebase.successorClaim)
        let factory = try XCTUnwrap(fixture.registry.claimOutputSuccessor(claim))
        XCTAssertTrue(fixture.registry.claimStart(factory))
        let pending = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertEqual(pending.phase, .pendingCreation)
        let owner = try XCTUnwrap(OutputCleanupCoordinator(registry: fixture.registry).begin(
            contextNonce: pending.contextNonce, reason: .stop, at: 20))
        XCTAssertTrue(try fixture.registry.completeOutputFactory(factory, candidate: nil))
        let cleanup = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertEqual(cleanup.phase, .leaseOnlyCleanup)
        XCTAssertEqual(cleanup.disposition, .releaseAfterTeardown)
        XCTAssertEqual(cleanup.owner, owner)
        XCTAssertNotEqual(cleanup.contextNonce, pending.contextNonce)
        XCTAssertNil(try fixture.registry.claimOutputSuccessor(claim))
        XCTAssertNotNil(fixture.registry.ownedResourceSnapshot())
    }

    func testRealCoordinatorJoinsOneStopRetirementTeardownAndRegistersParentOwner() throws {
        let fixture = try OutputGraphFixture()
        let installed = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let prepare = try XCTUnwrap(installed.sourceTask)
        XCTAssertTrue(fixture.registry.claimStart(prepare))
        XCTAssertTrue(fixture.registry.completeOutputPrepare(prepare))
        XCTAssertNil(fixture.registry.phase(of: prepare), "成功prepare由typed completion消费原record")
        let reservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let backend = fixture.lifecycle.backendIdentity
        let lifecycle = fixture.lifecycle
        let coordinator = fixture.coordinator
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: installed.contextNonce, reason: .stop, at: 10))
        let stop = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertEqual(try coordinator.begin(contextNonce: installed.contextNonce, reason: .pause, at: 99), owner)
        XCTAssertNotNil(fixture.registry.phase(of: reservation.task(for: .owner)), "清理owner必须登记在父group")
        let stopSuspension = try claimGraphSuspend(fixture.registry, stop)
        XCTAssertFalse(fixture.registry.complete(stop.task), "普通completion不得伪造静止")
        XCTAssertTrue(stopSuspension.complete(in: fixture.registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(try coordinator.advance(owner: owner), retirement)
        XCTAssertTrue(fixture.registry.claimStart(retirement))
        XCTAssertTrue(coordinator.completeRetirement(retirement, lifecycle: lifecycle))
        let teardown = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(try coordinator.advance(owner: owner), teardown)
        let predecessor = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertEqual(predecessor.phase, .predecessorCleanup)
        XCTAssertNotEqual(predecessor.contextNonce, reservation.contextNonce)
        XCTAssertTrue(fixture.registry.claimStart(teardown))
        XCTAssertNotNil(coordinator.completeTeardown(teardown, backend: backend, contextNonce: predecessor.contextNonce))
        XCTAssertNil(coordinator.completeTeardown(teardown, backend: backend, contextNonce: predecessor.contextNonce))
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.phase, .leaseOnlyCleanup)
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(fixture.registry.claimStart(monitor))
        XCTAssertFalse(coordinator.completeMonitorStop(monitor, lifecycle: 99))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(fixture.registry)))
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(try graphAudioCall(fixture.registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertNotNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertTrue(fixture.registry.complete(release))
    }

    func testBackendCannotBeReleasedBeforeAccurateTeardownConfirmation() throws {
        let fixture = try OutputGraphFixture()
        let reservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let release = try fixture.registry.enqueueReservedCleanup(reservation.ticket, stage: .leaseRelease)
        XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release),
            "真实backend仍未teardown，不能仅凭AudioSession inactive就释放整份资源")
        XCTAssertNotNil(fixture.registry.ownedResourceSnapshot())
    }

    func testLeaseCannotBeReleasedBeforeExactMonitorStops() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .retired(followUp: nil))
        let release = try fixture.registry.enqueueReservedCleanup(fixture.reservation.ticket, stage: .leaseRelease)
        XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release),
            "monitor尚未停止，不能提前释放lease并解析barrier")
    }

    func testCleanupMonitorCommandCannotBypassDeliveryACKUsingRawRegistryEntry() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        let delivery = try XCTUnwrap(fixture.registry.beginOutputMonitorDelivery(contextNonce: fixture.reservation.contextNonce))
        let monitor = try fixture.registry.enqueueReservedCleanup(fixture.reservation.ticket, stage: .monitorStop)
        XCTAssertFalse(fixture.registry.claimStart(monitor), "原始registry入口也必须尊重准确delivery ACK")
        XCTAssertTrue(fixture.registry.acknowledgeOutputMonitorDelivery(delivery))
    }

    func testEscapedResourceReadDoesNotRetainRealRegistrationBeyondAccurateRunner() throws {
        let clock = OutputTestClock(100)
        let registry = ControlTaskRegistry(allocator: .init(), clock: clock)
        let lifetime = ResourceLifetimeObservation(registry: registry)
        var strongBackend: OutputGraphPlaybackBackend?
        weak var registration: PlaybackAudioSessionRegistration?
        weak var backend: OutputGraphPlaybackBackend?
        let fixture = try OutputGraphFixture(registry: registry, clock: clock,
            backendFactory: { identity in
                let candidate = OutputGraphPlaybackBackend(identity: identity, observation: lifetime)
                strongBackend = candidate
                backend = candidate
                return candidate
            })
        registration = registry.audioSessionRegistration(for: fixture.stable.acquisition.acquisition)
        XCTAssertNotNil(registration)
        XCTAssertNotNil(strongBackend)
        strongBackend = nil
        let installed = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let prepare = try XCTUnwrap(installed.sourceTask)
        XCTAssertTrue(registry.claimStart(prepare))
        XCTAssertTrue(registry.completeOutputPrepare(prepare))
        XCTAssertNil(registry.phase(of: prepare), "成功prepare由typed completion消费原record")
        let escaped = registry.ownedResourceSnapshot()
        let coordinator = fixture.coordinator
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: installed.contextNonce, reason: .stop, at: 1))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let stopSuspension = try claimGraphSuspend(registry, stop)
        XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertTrue(coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
        XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let teardown = try XCTUnwrap(coordinator.advance(owner: owner))
        let predecessor = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(registry.claimStart(teardown))
        var disposal = coordinator.completeTeardown(teardown,
            backend: fixture.lifecycle.backendIdentity, contextNonce: predecessor.contextNonce)
        XCTAssertNotNil(disposal)
        XCTAssertNotNil(backend)
        disposal = nil
        XCTAssertNil(backend, "backend准确teardown后独立锁外释放，快照不持有对象")
        let monitorStop = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitorStop))
        XCTAssertTrue(try XCTUnwrap(registration).stop(monitorStop))
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(try graphAudioCall(registry, lane: fixture.stable.acquisition.lane,
            deactivate, .deactivation(.succeeded)).disposition, .settled)
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertNotNil(registration, "准确release runner领取前仍由资源图持有")
        var runner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(runner)
        XCTAssertNotNil(registration, "claim后由准确runner承接真实handle")
        XCTAssertTrue(registry.complete(release))
        XCTAssertFalse(registry.releaseCleanupReservation(reservation.ticket), "真实父owner未终态仍必须join")
        XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
        XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
        XCTAssertFalse(registry.executor.isIsolated)
        runner = nil
        XCTAssertNil(registration, "明确executor外释放runner后，真实handle不应再有其他所有者")
        withExtendedLifetime(escaped) {
            XCTAssertNotNil(escaped?.contextNonce)
            XCTAssertNil(registration, "只读快照不能成为另一份SDK所有者；weak不声称可独立测析构线程")
            XCTAssertNil(backend)
            XCTAssertEqual(lifetime.count, 1, "这里只由backend spy测析构线程，lease/monitor共用真实handle")
            XCTAssertFalse(lifetime.releasedOnExecutor)
        }
    }

    func testPureOwnedResourcesReleaseLeaseAndMonitorSpiesOutsideExecutor() throws {
        let fixture = try OwnedResourceFixture()
        let registry = fixture.registry
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try registry.settleOutputAcquisition(acquire))
        let escaped = registry.ownedResourceSnapshot()
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: fixture.reservation.contextNonce,
            reason: .stop, at: 100))
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var runner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(runner)
        XCTAssertEqual(fixture.lifetime.count, 0)
        XCTAssertTrue(registry.complete(release))
        XCTAssertTrue(registry.complete(fixture.reservation.task(for: .owner)))
        XCTAssertTrue(registry.releaseCleanupReservation(fixture.reservation.ticket))
        XCTAssertFalse(registry.executor.isIsolated)
        runner = nil
        withExtendedLifetime(escaped) {
            XCTAssertNotNil(escaped)
            XCTAssertEqual(fixture.lifetime.count, 2, "不采样的纯资源边界保留任意lease/monitor析构spy oracle")
            XCTAssertFalse(fixture.lifetime.releasedOnExecutor)
        }
    }

    func testConsumedCleanupOwnerRejectsStopPreparationWithoutClaimingPendingAcquisitionResult() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        let owner = try fixture.registry.enqueueReservedCleanup(fixture.reservation.ticket, stage: .owner)
        XCTAssertTrue(fixture.registry.claimStart(owner))
        XCTAssertTrue(fixture.registry.complete(owner))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(owner), .retired(followUp: nil))
        let before = fixture.registry.occupancy
        let beforeReservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        setTestRouteGate(true, registry: fixture.registry)
        XCTAssertThrowsError(try OutputCleanupCoordinator(registry: fixture.registry).begin(
            contextNonce: fixture.reservation.contextNonce, reason: .stop, at: 100))
        XCTAssertTrue(testRouteGate(registry: fixture.registry))
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .rejected,
            "组合失败必须由原record继续持有结果")
        XCTAssertEqual(fixture.registry.occupancy.ordinarySlots, before.ordinarySlots)
        XCTAssertEqual(fixture.registry.occupancy.safetySlots, before.safetySlots)
        XCTAssertEqual(fixture.registry.occupancy.reservedSafetySlots, before.reservedSafetySlots)
        XCTAssertEqual(fixture.registry.occupancy.groups, before.groups)
        XCTAssertNil(fixture.registry.phase(of: owner))
        assertSameReservation(beforeReservation, try XCTUnwrap(fixture.registry.cleanupReservationSnapshot()))
    }

    func testConfigurationCommandIdentityFailurePreservesSettledResourceAndContext() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 64,
            initialNamespace: .controlTask)
        let fixture = try OwnedResourceFixture(allocator: allocator)
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .retired(followUp: nil))
        setTestRouteGate(false, registry: fixture.registry)
        while try allocator.next(in: .controlTask) != UInt64.max {}
        let before = fixture.registry.occupancy
        let beforeReservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let beforeContext = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let parent = try XCTUnwrap(beforeContext.parentDeadline)
        XCTAssertThrowsError(try fixture.registry.beginOutputAcquisitionConfiguration(
            contextNonce: beforeContext.contextNonce, parent: parent))
        XCTAssertFalse(testRouteGate(registry: fixture.registry), "命令准备失败不改shadow或重新打开gate")
        XCTAssertTrue(allocator.isExhausted)
        XCTAssertNotNil(fixture.registry.ownedResourceSnapshot(), "已正式settle的资源不能因后继命令身份失败丢失")
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.contextNonce, beforeContext.contextNonce)
        XCTAssertEqual(fixture.registry.occupancy.ordinarySlots, before.ordinarySlots)
        XCTAssertEqual(fixture.registry.occupancy.safetySlots, before.safetySlots)
        XCTAssertEqual(fixture.registry.occupancy.reservedSafetySlots, before.reservedSafetySlots)
        XCTAssertEqual(fixture.registry.occupancy.groups, before.groups)
        let failedReservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        XCTAssertEqual(failedReservation.ticket, beforeReservation.ticket)
        XCTAssertTrue(failedReservation.terminal, "checked命令身份耗尽必须在同一Authority失败关闭")
        XCTAssertTrue(fixture.registry.outputResourceContextSnapshot()?.poisoned == true)
    }

    func testOwnedBackendResultCannotReplaceReservedBackendIdentity() throws {
        let fixture = try StableOutputFixture()
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let factory = try XCTUnwrap(registry.claimOutputSuccessor(try XCTUnwrap(rebase.successorClaim)))
        XCTAssertTrue(registry.claimStart(factory))
        let pending = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let expected = try XCTUnwrap(pending.candidateBackendIdentity)
        let wrong = PlaybackBackendIdentity(sessionIdentity: pending.sessionIdentity,
            backendGeneration: expected.backendGeneration + 1)
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let observation = ResourceLifetimeObservation(registry: registry)
        let payload = OutputOwnedResourcePayload.backend(.init(identity: wrong, object: ResourceLifetimeSpy(observation), lifecycle: nil,
            lease: .init(leaseID: 1, object: ResourceLifetimeSpy(observation),
                monitor: .init(sessionIdentity: pending.sessionIdentity, lifecycle: 1, object: ResourceLifetimeSpy(observation)),
                deactivation: .invalidatedByMediaServicesReset(mediaServicesEpoch: 0))))
        XCTAssertFalse(registry.completeWithOwnedResult(factory, ownership: .init(reservation: reservation.ticket,
            contextNonce: pending.contextNonce, mediaServicesEpoch: pending.mediaServicesEpoch,
            interruptionEpoch: pending.interruptionEpoch,
            audioAdmissionFenceRevision: pending.audioAdmissionFenceRevision, payload: payload)),
            "managed factory不能接纳调用方伪造的backend identity")
        XCTAssertEqual(registry.phase(of: factory), .running)
        XCTAssertTrue(try registry.completeOutputFactory(factory, candidate: ResourceLifetimeSpy(observation)))
        guard case .backend(let installed, _, _, _, _) = registry.ownedResourceSnapshot()?.payload else {
            return XCTFail("准确factory结果必须安装Authority预分配的backend")
        }
        XCTAssertEqual(installed, expected)
        XCTAssertNotEqual(installed, wrong)
        let prepare = try XCTUnwrap(registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertEqual(registry.phase(of: prepare), .queued,
            "candidate安装与唯一prepare必须由同一factory settle CAS发布")
        XCTAssertFalse(try registry.completeOutputFactory(factory, candidate: ResourceLifetimeSpy(observation)))
        XCTAssertFalse(try registry.settleOutputFactory(factory), "已安装candidate不能重放settle或再发prepare")
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
    }

    func testFactoryCheckedIdentityFailuresTransferCandidateOnlyIntoExactTerminalCleanup() throws {
        do {
            let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max,
                initialNamespace: .outputLifecycle)
            let fixture = try StableOutputFixture(allocator: allocator)
            let registry = fixture.registry
            let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: retained.contextNonce,
                stableCommit: fixture.stable, owner: nil))
            let claim = try XCTUnwrap(rebase.successorClaim)
            let beforeClaim = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
            let occupancy = registry.occupancy
            try registry.executor.sync {
                // Hold the executor across the claim and its local projection so
                // the already-registered asynchronous drain cannot win this check.
                XCTAssertThrowsError(try registry.claimOutputSuccessor(claim)) {
                    XCTAssertEqual($0 as? PlaybackIdentityAllocationError, .identitySpaceExhausted)
                }
                XCTAssertTrue(allocator.isExhausted)
                XCTAssertNil(registry.executor.safetyIngress.snapshot.failure)
                let unchanged = registry.outputResourceContextSnapshot()
                XCTAssertEqual(unchanged?.phase, .pendingSuccessorLease)
                XCTAssertEqual(unchanged?.contextNonce, beforeClaim.contextNonce)
                XCTAssertEqual(unchanged?.retainedRebase?.successorClaim, claim)
                XCTAssertNil(unchanged?.candidateBackendIdentity)
                XCTAssertNil(unchanged?.prepareTicket)
                XCTAssertEqual(unchanged?.sourceTask, beforeClaim.sourceTask)
                XCTAssertEqual(registry.occupancy.ordinarySlots, occupancy.ordinarySlots,
                    "The failed claim cannot publish a partial factory command")

                // Exhaustion is sticky across all allocator domains. The next
                // real barrier must revoke globally while preserving the exact
                // original cleanup reservation; a read-only getter must not do it.
                while true {
                    switch registry.executor.withSafetyIngressBarrier(
                        operationDescriptor: .cleanupOwnership, operation: { _ in () }) {
                    case .retry: continue
                    case .rejected: XCTFail("Terminal cleanup must remain admitted")
                    case .performed: break
                    }
                    break
                }
                let safety = registry.executor.safetyIngress.snapshot
                XCTAssertEqual(safety.failure, .identitySpaceExhausted)
                XCTAssertFalse(safety.outputPermitPresent)
                XCTAssertFalse(safety.readinessOpen)
                XCTAssertFalse(safety.routeObservationGateOpen)
                XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
                XCTAssertEqual(registry.outputResourceContextSnapshot()?.disposition, .releaseAfterTeardown)
                let terminalReservation = registry.cleanupReservationSnapshot()
                XCTAssertTrue(terminalReservation?.terminal == true)
                XCTAssertEqual(terminalReservation?.ticket, reservation.ticket)
                XCTAssertEqual(terminalReservation?.terminalOwner, reservation.terminalOwner)
                XCTAssertEqual(registry.outputResourceContextSnapshot()?.reservation, reservation.ticket)
            }
        }

        let allocator = PlaybackIdentityAllocator(initialIssuedValue: .max - 512,
            initialNamespace: .controlTask)
        let fixture = try StableOutputFixture(allocator: allocator)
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
        while try allocator.next(in: .controlTask) != .max {}
        XCTAssertTrue(try registry.completeOutputFactory(factory, candidate: candidate),
            "completion域身份失败也必须把SDK返回交给唯一准确终态清理责任")
        candidate = nil
        XCTAssertTrue(allocator.isExhausted)
        let failed = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(failed.poisoned)
        XCTAssertEqual(failed.disposition, .releaseAfterTeardown)
        XCTAssertEqual(failed.phase, .predecessorCleanup)
        let owner = try XCTUnwrap(failed.owner)
        XCTAssertEqual(owner.reason, .terminal)
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        XCTAssertEqual(registry.outputCleanupOwnerTask(owner), reservation.task(for: .owner))
        guard case .backend(let installed, nil, _, _, _) = registry.ownedResourceSnapshot()?.payload else {
            return XCTFail("identity失败只能安装无lifecycle的准确candidate cleanup")
        }
        XCTAssertEqual(installed, candidateIdentity)
        XCTAssertNotNil(weakCandidate)
        XCTAssertFalse(try registry.settleOutputFactory(factory))
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
        let teardown = try XCTUnwrap(failed.teardown)
        XCTAssertTrue(registry.claimStart(teardown))
        var disposal = registry.completeOutputTeardown(teardown, backendIdentity: candidateIdentity,
            contextNonce: failed.contextNonce)
        XCTAssertNotNil(disposal)
        disposal = nil
        XCTAssertNil(weakCandidate)
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: try graphMonitorLifecycle(registry)))
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(try graphAudioCall(registry, lane: fixture.lane, deactivate,
            .deactivation(.succeeded)).disposition, .settled)
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var runner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(runner)
        runner = nil
        XCTAssertTrue(registry.complete(release))
        XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
        XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
        XCTAssertEqual(registry.occupancy.groups, 0)
        XCTAssertEqual(registry.occupancy.reservedSafetySlots, 0)
    }

    func testManagedAcquisitionTransfersExactlyOnceAndBeginsOneConfigurationCommand() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        let parent = try XCTUnwrap(context.parentDeadline)
        let next = try XCTUnwrap(fixture.registry.beginOutputAcquisitionConfiguration(
            contextNonce: context.contextNonce, parent: parent))
        XCTAssertEqual(fixture.registry.ownedResourceSnapshot()?.reservation, fixture.reservation.ticket)
        XCTAssertEqual(fixture.registry.phase(of: acquire), .terminal(.completed))
        XCTAssertEqual(fixture.registry.phase(of: next), .queued)
        XCTAssertEqual(fixture.registry.occupancy.ordinarySlots, 1)
        XCTAssertEqual(fixture.registry.occupancy.safetySlots, 1)
        XCTAssertEqual(fixture.registry.occupancy.groups, 2)
        XCTAssertEqual(fixture.registry.occupancy.reservedSafetySlots, 7)
        assertSameReservation(fixture.reservation, try XCTUnwrap(fixture.registry.cleanupReservationSnapshot()))
        XCTAssertFalse(try fixture.registry.settleOutputAcquisition(acquire))
        XCTAssertThrowsError(try fixture.registry.beginOutputAcquisitionConfiguration(
            contextNonce: context.contextNonce, parent: parent), "在途配置不得二次发行或占用同一slot")
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .retired(followUp: nil))
        let completion = try graphAudioCall(fixture.registry, lane: fixture.lane, next, .configuration(.categorySucceeded))
        XCTAssertEqual(completion.disposition, .settled, "category仅更新真实progress，最终receipt须等multichannel")
        XCTAssertNotNil(completion.followUp)
        XCTAssertNil(fixture.registry.phase(of: next))
    }

    func testOwnedResultJoinsExistingReservedOwnerWithoutDoubleConsumption() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = fixture.acquisition
        XCTAssertTrue(fixture.registry.claimStart(acquire))
        let transition = try XCTUnwrap(OutputCleanupCoordinator(registry: fixture.registry).begin(
            contextNonce: fixture.reservation.contextNonce, reason: .stop, at: 100))
        let owner = try XCTUnwrap(fixture.registry.outputCleanupOwnerTask(transition))
        XCTAssertTrue(fixture.registry.claimStart(owner))
        let before = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        XCTAssertTrue(fixture.registry.completeWithOwnedResult(acquire, ownership: fixture.ownership(
            lease: ResourceLifetimeSpy(fixture.lifetime), monitor: ResourceLifetimeSpy(fixture.lifetime),
            acquisition: acquire)))
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        XCTAssertEqual(fixture.registry.phase(of: owner), .running)
        XCTAssertEqual(fixture.registry.occupancy.safetySlots, 1)
        XCTAssertEqual(fixture.registry.occupancy.reservedSafetySlots, 7)
        let after = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        XCTAssertEqual(after.ticket, before.ticket)
        XCTAssertTrue(after[.owner].consumed)
        XCTAssertFalse(try fixture.registry.settleOutputAcquisition(acquire), "迟到结果不能重复消费或再占owner")
        XCTAssertNil(fixture.registry.phase(of: acquire), "release-wins结算同CAS消费准确原acquisition record")
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .rejected)
    }

    func testCleanupParentCannotAdmitOrdinaryWorkEvenBeforeTerminal() throws {
        let registry = ControlTaskRegistry()
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let reservation = try registry.reserveCleanup(resource: .session(session))
        XCTAssertThrowsError(try registry.enqueue(group: reservation.ticket.ownerGroup, slot: .factory, policy: .routeSpeculativeRateZero))
        XCTAssertThrowsError(try registry.enqueue(group: reservation.ticket.ownerGroup, slot: .activation, policy: .activationRequiresOpen))
        XCTAssertEqual(registry.occupancy.ordinarySlots, 0)
        XCTAssertNotNil(registry.terminateCleanupReservation(reservation.ticket))
        XCTAssertThrowsError(try registry.enqueue(group: reservation.ticket.ownerGroup, slot: .acquire, policy: .routeNeutral))
    }

    func testLeaseReleaseRequiresOwnedRunnerAndJoinsRunningConfiguration() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let reservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let configure = fixture.ticket
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, configure)
        let release = try fixture.registry.enqueueReservedCleanup(reservation.ticket, stage: .leaseRelease)
        XCTAssertFalse(fixture.registry.claimStart(release), "有对象的lease release只能由准确owned runner领走")
        XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertNotNil(fixture.registry.terminateCleanupReservation(reservation.ticket))
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .configuration(.categorySucceeded))
        XCTAssertEqual(completion.disposition, .settled)
        XCTAssertNil(completion.followUp)
        XCTAssertNil(fixture.registry.phase(of: configure))
        try stopOwnedMonitor(fixture.registry)
        XCTAssertNotNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertThrowsError(try fixture.registry.enqueue(group: reservation.ticket.workGroup,
            slot: .factory, policy: .routeSpeculativeRateZero))
    }

    func testReservationIdentityFailureLeavesNoHalfInstalledGroupsOrCapacity() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 5)
        let registry = ControlTaskRegistry(allocator: allocator)
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        XCTAssertThrowsError(try registry.reserveCleanup(resource: .session(session)))
        XCTAssertTrue(allocator.isExhausted)
        XCTAssertEqual(registry.occupancy.groups, 0)
        XCTAssertEqual(registry.occupancy.safetySlots, 0)
        XCTAssertEqual(registry.occupancy.reservedSafetySlots, 0)
    }

    func testResourceAndReservedGroupCannotDisappearUntilOriginalRunnerTerminates() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .retired(followUp: nil))
        XCTAssertTrue(fixture.registry.seal(fixture.reservation.ticket.ownerGroup))
        XCTAssertFalse(fixture.registry.releaseGroup(fixture.reservation.ticket.ownerGroup))
        XCTAssertFalse(fixture.registry.releaseCleanupReservation(fixture.reservation.ticket))
    }

    func testReservedCapacityReturnsOnlyAfterResourceRunnerAndAllOriginalRecordsAreTerminal() throws {
        let fixture = try OwnedResourceFixture()
        let acquire = try fixture.completedAcquisition()
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(acquire))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(acquire), .retired(followUp: nil))
        try stopOwnedMonitor(fixture.registry)
        let release = try fixture.registry.enqueueReservedCleanup(fixture.reservation.ticket, stage: .leaseRelease)
        let runner = try XCTUnwrap(fixture.registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertEqual(runner.task, release)
        XCTAssertFalse(fixture.registry.releaseCleanupReservation(fixture.reservation.ticket))
        XCTAssertTrue(fixture.registry.complete(release))
        XCTAssertTrue(fixture.registry.releaseCleanupReservation(fixture.reservation.ticket))
        XCTAssertEqual(fixture.registry.occupancy.groups, 0)
        XCTAssertEqual(fixture.registry.occupancy.reservedSafetySlots, 0)
        XCTAssertEqual(fixture.registry.occupancy.safetySlots, 0)
        XCTAssertFalse(fixture.registry.releaseCleanupReservation(fixture.reservation.ticket))
        XCTAssertFalse(fixture.registry.complete(release))
    }

    func testSuccessfulActivationCombinationTransfersPhysicalResponsibilityBeforeRetiringOriginalRecord() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let activation = fixture.ticket
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, activation)
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(activation), .rejected)
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .activation(nil)).disposition, .accepted)
        XCTAssertNil(fixture.registry.phase(of: activation))
        XCTAssertNotNil(fixture.registry.outputAcquisitionCommitSnapshot(), "成功结果已进入真实ready资源")
        guard case .requiresDeactivate = fixture.registry.ownedDeactivationDisposition() else {
            return XCTFail("真实owner必须接管成功activation的deactivate责任")
        }
    }

    func testLateActivationSuccessTransfersToTypedDeactivationAndCannotReleaseEarly() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let reservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let activation = fixture.ticket
        let activationRequest = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, activation)
        XCTAssertTrue(fixture.registry.transferActivationDisposition(activation))
        let call = AudioSessionCallIdentity(record: activation, phaseIdentity: phase.identity)
        XCTAssertEqual(fixture.registry.ownedDeactivationDisposition(), .awaitingActivationOutcome(call))
        XCTAssertNotNil(fixture.registry.terminateCleanupReservation(reservation.ticket))
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane,
            activationRequest, .activation(nil)).disposition, .settled)
        XCTAssertEqual(fixture.registry.ownedDeactivationDisposition(), .requiresDeactivate(.returnedSuccess(call)))
        XCTAssertNil(fixture.registry.phase(of: activation))
        let release = try fixture.registry.enqueueReservedCleanup(reservation.ticket, stage: .leaseRelease)
        XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        try stopOwnedMonitor(fixture.registry)
        let deactivate = try fixture.registry.enqueueCleanupDeactivation(reservation.ticket)
        XCTAssertEqual(try fixture.registry.enqueueCleanupDeactivation(reservation.ticket), deactivate)
        let deactivationRequest = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, deactivate)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(deactivate, lane: fixture.lane)), .rejected)
        XCTAssertFalse(fixture.registry.complete(deactivate))
        XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertEqual(try completeGraphAudioCall(fixture.registry, lane: fixture.lane,
            deactivationRequest, .deactivation(.succeeded)).disposition, .settled)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: deactivationRequest.permit,
            result: .deactivation(.succeeded)), lane: fixture.lane)), .rejected)
        XCTAssertNil(fixture.registry.phase(of: deactivate))
        XCTAssertNotNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
    }

    func testOwnedResultTransfersExactlyOnceAndFinalReferencesLeaveLockWithOwnedRunner() throws {
        let fixture = try OwnedResourceFixture()
        let ticket = fixture.acquisition
        XCTAssertTrue(fixture.registry.claimStart(ticket))
        weak var weakLease: ResourceLifetimeSpy?
        weak var weakMonitor: ResourceLifetimeSpy?
        do {
            let lease = ResourceLifetimeSpy(fixture.lifetime)
            let monitor = ResourceLifetimeSpy(fixture.lifetime)
            weakLease = lease
            weakMonitor = monitor
            XCTAssertTrue(fixture.registry.completeWithOwnedResult(ticket,
                ownership: fixture.ownership(lease: lease, monitor: monitor, acquisition: ticket)))
        }
        XCTAssertNotNil(weakLease)
        XCTAssertNotNil(weakMonitor)
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(ticket), .rejected,
            "结果未转移前record不可退休")
        XCTAssertFalse(try fixture.registry.settleOutputAcquisition(fixture.reservation.task(for: .owner)),
            "非准确原acquisition ticket不能领取结果")
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(ticket))
        XCTAssertFalse(try fixture.registry.settleOutputAcquisition(ticket), "准确结果只能转移一次")
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(ticket), .retired(followUp: nil))
        try stopOwnedMonitor(fixture.registry)
        let release = try fixture.registry.enqueueReservedCleanup(fixture.reservation.ticket, stage: .leaseRelease)
        var runner = try XCTUnwrap(fixture.registry.claimOwnedResourceReleaseRunner(release)) as OwnedOutputResourceRunner?
        XCTAssertEqual(runner?.task, release)
        XCTAssertNil(fixture.registry.claimOwnedResourceReleaseRunner(release))
        XCTAssertEqual(fixture.lifetime.count, 0)
        XCTAssertTrue(fixture.registry.complete(release))
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(release), .retired(followUp: nil))
        XCTAssertNotNil(weakLease)
        runner = nil
        XCTAssertNil(weakLease)
        XCTAssertNil(weakMonitor)
        XCTAssertEqual(fixture.lifetime.count, 2)
        XCTAssertFalse(fixture.lifetime.releasedOnExecutor)
    }

    func testCanceledLateManagedAcquisitionSettlesOnlyIntoExactCleanupOwnership() throws {
        let fixture = try OwnedResourceFixture()
        let ticket = fixture.acquisition
        XCTAssertTrue(fixture.registry.claimStart(ticket))
        XCTAssertNotNil(fixture.registry.terminateCleanupReservation(fixture.reservation.ticket))
        do {
            let lease = ResourceLifetimeSpy(fixture.lifetime)
            let monitor = ResourceLifetimeSpy(fixture.lifetime)
            XCTAssertTrue(fixture.registry.completeWithOwnedResult(ticket,
                ownership: fixture.ownership(lease: lease, monitor: monitor, acquisition: ticket)))
        }
        XCTAssertTrue(try fixture.registry.settleOutputAcquisition(ticket),
            "取消后的迟到lease只能由原managed record转入清理责任")
        XCTAssertFalse(try fixture.registry.settleOutputAcquisition(ticket))
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.phase, .leaseOnlyCleanup)
        XCTAssertNil(fixture.registry.phase(of: ticket), "迟到结果转入lease-only时同CAS消费准确原record")
        XCTAssertEqual(try fixture.registry.retireOutputControlRecord(ticket), .rejected)
        XCTAssertEqual(fixture.lifetime.count, 0)
    }

    func testReservationRejectsInsufficientCapacityWithoutPartialGroupOrCommand() throws {
        let registry = ControlTaskRegistry()
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        for value in 0..<9 {
            let group = try registry.createGroup(resource: .context(session: session, nonce: UInt64(value)))
            _ = try registry.enqueue(group: group, slot: .sampler, policy: .safetyBypass)
        }
        XCTAssertThrowsError(try registry.reserveCleanup(resource: .session(session)))
        XCTAssertEqual(registry.occupancy.groups, 9)
        XCTAssertEqual(registry.occupancy.safetySlots, 9)
        XCTAssertEqual(registry.occupancy.reservedSafetySlots, 0)
    }

    func testReservationConsumesEightSafetyPositionsButCreatesNoExecutableRecord() throws {
        let registry = ControlTaskRegistry()
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let reservation = try registry.reserveCleanup(resource: .session(session))
        XCTAssertEqual(registry.occupancy.groups, 2)
        XCTAssertEqual(registry.occupancy.safetySlots, 0)
        XCTAssertEqual(registry.occupancy.reservedSafetySlots, 8)
        for stage in ReservedCleanupStage.allCases {
            XCTAssertNil(registry.phase(of: reservation.task(for: stage)))
            XCTAssertFalse(registry.claimStart(reservation.task(for: stage)))
        }
        for value in 0..<8 {
            let group = try registry.createGroup(resource: .context(session: session, nonce: UInt64(value)))
            _ = try registry.enqueue(group: group, slot: .sampler, policy: .safetyBypass)
        }
        let extra = try registry.createGroup(resource: .context(session: session, nonce: 99))
        XCTAssertThrowsError(try registry.enqueue(group: extra, slot: .sampler, policy: .safetyBypass))
        XCTAssertEqual(registry.occupancy.reservedSafetySlots + registry.occupancy.safetySlots, 16)
        XCTAssertThrowsError(try registry.reserveCleanup(resource: .context(session: session, nonce: 100)))
    }

    func testPreissuedCleanupStillClaimsAfterGlobalAllocatorExhaustionWithoutIssuingNewIdentity() throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 64)
        let registry = ControlTaskRegistry(allocator: allocator)
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let reservation = try registry.reserveCleanup(resource: .session(session))
        while !allocator.isExhausted { _ = try? allocator.next(in: .activation) }
        let owner = try XCTUnwrap(registry.terminateCleanupReservation(reservation.ticket))
        XCTAssertEqual(registry.terminateCleanupReservation(reservation.ticket), owner)
        XCTAssertThrowsError(try registry.enqueue(group: reservation.ticket.workGroup, slot: .factory,
            policy: .routeSpeculativeRateZero))
        for stage: ReservedCleanupStage in [.owner, .suspend, .retirement, .teardown, .monitorStop, .leaseRelease] {
            let ticket = try registry.enqueueReservedCleanup(reservation.ticket, stage: stage)
            XCTAssertEqual(ticket, reservation.task(for: stage))
            XCTAssertEqual(try registry.enqueueReservedCleanup(reservation.ticket, stage: stage), ticket)
            XCTAssertTrue(registry.claimStart(ticket))
            XCTAssertTrue(registry.complete(ticket))
            XCTAssertTrue(registry.retire(ticket))
            XCTAssertThrowsError(try registry.enqueueReservedCleanup(reservation.ticket, stage: stage))
        }
        XCTAssertTrue(allocator.isExhausted)
    }
}
