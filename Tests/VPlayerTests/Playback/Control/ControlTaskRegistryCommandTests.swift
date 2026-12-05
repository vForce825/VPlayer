// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Dispatch
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback


final class ControlTaskRegistryCommandTests: XCTestCase {
    func testRouteIngressCancelsQueuedActivationBeforeSideEffect() throws {
        let harness = try ControlCommandTestHarness()
        let command = try harness.enqueue(.activation, policy: .activationRequiresOpen)
        harness.ingressRouteChange()
        XCTAssertFalse(harness.run(command))
        XCTAssertEqual(harness.calls, 0)
        XCTAssertEqual(harness.registry.phase(of: command), .terminal(.canceled))
    }

    // 同一个安全slot只能被claim一次，关闭route不能阻止停止旧输出。
    func testSafetyCommandClaimsOnceWithClosedRouteGate() throws {
        let harness = try ControlCommandTestHarness()
        harness.ingressRouteChange()
        let command = try harness.enqueue(.suspend, policy: .safetyBypass)
        XCTAssertTrue(harness.run(command))
        XCTAssertFalse(harness.run(command))
        XCTAssertEqual(harness.calls, 1)
    }

    func testOpenRouteAllowsActivationAndCancellationKeepsRunningRecordUntilCompletion() throws {
        let harness = try ControlCommandTestHarness()
        harness.openRoute()
        let command = try harness.enqueue(.activation, policy: .activationRequiresOpen)
        XCTAssertTrue(harness.run(command))
        harness.ingressRouteChange()
        XCTAssertEqual(harness.registry.phase(of: command), .cancelRequested)
        XCTAssertTrue(harness.registry.complete(command))
        XCTAssertEqual(harness.registry.phase(of: command), .terminal(.canceled))
        XCTAssertFalse(harness.registry.complete(command))
    }

    func testSpeculativeWorkParksButNeutralAndSafetyWorkRunWhileRoutePending() throws {
        let harness = try ControlCommandTestHarness()
        let prepare = try harness.enqueue(.prepare, policy: .routeSpeculativeRateZero)
        let accounting = try harness.enqueue(.accounting, policy: .routeNeutral)
        XCTAssertFalse(harness.run(prepare))
        XCTAssertEqual(harness.registry.phase(of: prepare), .queued)
        XCTAssertTrue(harness.run(accounting))
        harness.openRoute()
        XCTAssertTrue(harness.run(prepare))
    }

    func testSystemChangeCancelsSpeculativeAndNeutralButNotCleanup() throws {
        let harness = try ControlCommandTestHarness()
        let factory = try harness.enqueue(.factory, policy: .routeSpeculativeRateZero)
        let acquire = try harness.enqueue(.acquire, policy: .routeNeutral)
        let stop = try harness.enqueue(.suspend, policy: .safetyBypass)
        harness.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        XCTAssertFalse(harness.run(factory))
        XCTAssertFalse(harness.run(acquire))
        XCTAssertTrue(harness.run(stop))
    }

    func testOrdinaryPoolCannotBorrowSafetyCapacity() throws {
        let registry = ControlTaskRegistry()
        var lastGroup: ControlTaskGroupTicket?
        for index in 0..<16 {
            let group = try registry.createGroup(resource: .context(session: testSession, nonce: UInt64(index)))
            _ = try registry.enqueue(group: group, slot: .factory, policy: .routeSpeculativeRateZero)
            lastGroup = group
        }
        let group = try registry.createGroup(resource: .context(session: testSession, nonce: 20))
        XCTAssertThrowsError(try registry.enqueue(group: group, slot: .factory, policy: .routeSpeculativeRateZero))
        let safety = try registry.enqueue(group: try XCTUnwrap(lastGroup), slot: .suspend, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(safety))
        XCTAssertThrowsError(try registry.enqueue(group: group, slot: .factory, policy: .safetyBypass))
    }

    func testTerminalRecordMustBeRetiredBeforeSlotCanBeReusedAndOldTicketNeverClaims() throws {
        let harness = try ControlCommandTestHarness()
        let first = try harness.enqueue(.suspend, policy: .safetyBypass)
        XCTAssertThrowsError(try harness.enqueue(.suspend, policy: .safetyBypass))
        XCTAssertTrue(harness.run(first))
        XCTAssertFalse(harness.registry.retire(first))
        XCTAssertTrue(harness.registry.complete(first))
        XCTAssertThrowsError(try harness.enqueue(.suspend, policy: .safetyBypass))
        XCTAssertTrue(harness.registry.retire(first))
        let second = try harness.enqueue(.suspend, policy: .safetyBypass)
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(harness.run(first))
        XCTAssertTrue(harness.run(second))
    }

    func testSealedGroupRejectsNewWorkAndJoinsRunningChildren() throws {
        let harness = try ControlCommandTestHarness()
        let command = try harness.enqueue(.suspend, policy: .safetyBypass)
        XCTAssertTrue(harness.run(command))
        XCTAssertTrue(harness.registry.seal(harness.group))
        XCTAssertFalse(harness.registry.isTerminal(harness.group))
        XCTAssertThrowsError(try harness.enqueue(.activation, policy: .activationRequiresOpen))
        XCTAssertTrue(harness.registry.complete(command))
        XCTAssertTrue(harness.registry.isTerminal(harness.group))
    }

    func testIdentityExhaustionDoesNotInstallPartialGroup() {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator(initialIssuedValue: UInt64.max))
        XCTAssertThrowsError(try registry.createGroup(resource: .session(testSession)))
    }

    func testSameResourceCannotObtainDuplicateSlotThroughSecondGroup() throws {
        let registry = ControlTaskRegistry()
        let first = try registry.createGroup(resource: .session(testSession))
        let second = try registry.createGroup(resource: .session(testSession))
        _ = try registry.enqueue(group: first, slot: .suspend, policy: .safetyBypass)
        XCTAssertThrowsError(try registry.enqueue(group: second, slot: .suspend, policy: .safetyBypass))
    }

    func testTicketsRejectForgedResourceOwnerAndForeignRegistry() throws {
        let harness = try ControlCommandTestHarness()
        let ticket = try harness.enqueue(.suspend, policy: .safetyBypass)
        let wrongOwner = ControlTaskOwnerTicket(resourceIdentity: harness.group.resourceIdentity,
                                                nonce: harness.group.ownerTicket.nonce + 1)
        let forged = ControlTaskGroupTicket(resourceIdentity: harness.group.resourceIdentity,
                                            ownerTicket: wrongOwner, nonce: harness.group.nonce)
        XCTAssertFalse(harness.registry.claimStart(ControlTaskTicket(group: forged, nonce: ticket.nonce)))
        XCTAssertThrowsError(try harness.registry.enqueue(group: forged, slot: .factory, policy: .routeSpeculativeRateZero))
        let wrongResource = ControlTaskGroupTicket(
            resourceIdentity: .context(session: testSession, nonce: 9_999),
            ownerTicket: harness.group.ownerTicket, nonce: harness.group.nonce)
        XCTAssertFalse(harness.registry.claimStart(ControlTaskTicket(group: wrongResource, nonce: ticket.nonce)))
        XCTAssertThrowsError(try harness.registry.enqueue(group: wrongResource,
            slot: .factory, policy: .routeSpeculativeRateZero))
        XCTAssertFalse(ControlTaskRegistry().claimStart(ticket))
        XCTAssertTrue(harness.run(ticket))
    }

    func testFrozenCommandRejectsInconsistentResourceBeforeInstallation() throws {
        let harness = try ControlCommandTestHarness()
        let valid = try harness.enqueue(.suspend, policy: .safetyBypass)
        let other = ControlResourceIdentity.context(session: testSession, nonce: 99_999)
        func install(_ group: ControlTaskGroupTicket) throws -> OwnedPostIngressControlCommand {
            try OwnedPostIngressControlCommand(controlTaskTicket: .init(group: group, nonce: valid.nonce),
                slot: .suspend, safetySnapshot: .cleanupOwnership, gatePolicy: .safetyBypass)
        }
        for group in [
            ControlTaskGroupTicket(resourceIdentity: other,
                ownerTicket: valid.group.ownerTicket, nonce: valid.group.nonce),
            ControlTaskGroupTicket(resourceIdentity: valid.group.resourceIdentity,
                ownerTicket: .init(resourceIdentity: other, nonce: valid.group.ownerTicket.nonce),
                nonce: valid.group.nonce)
        ] {
            XCTAssertThrowsError(try install(group))
            XCTAssertThrowsError(try harness.registry.createGroup(resource: other, parent: group))
            XCTAssertThrowsError(try harness.registry.enqueue(group: group,
                slot: .factory, policy: .routeSpeculativeRateZero))
        }
        XCTAssertTrue(harness.run(valid))
    }

    func testCleanupOwnerCanOnlyJoinDescendantAndCannotWaitForItself() throws {
        let registry = ControlTaskRegistry()
        let parent = try registry.createGroup(resource: .context(session: testSession, nonce: 1))
        let child = try registry.createGroup(resource: .context(session: testSession, nonce: 2), parent: parent)
        let unrelated = try registry.createGroup(resource: .context(session: testSession, nonce: 3))
        let cleanup = try registry.enqueue(group: parent, slot: .suspend, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(cleanup))
        let childWork = try registry.enqueue(group: child, slot: .suspend, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(childWork))
        XCTAssertTrue(registry.seal(child))
        XCTAssertFalse(registry.join(parent, from: cleanup))
        XCTAssertFalse(registry.join(unrelated, from: cleanup))
        XCTAssertFalse(registry.join(child, from: cleanup))
        XCTAssertTrue(registry.complete(childWork))
        XCTAssertTrue(registry.join(child, from: cleanup))
    }

    func testFrozenTicketRejectsEveryIdentityMutationAndPreservesDifferentParentResource() throws {
        let session = PlaybackSessionIdentity(sessionID: 401, requestID: UUID())
        let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 402)
        let lifecycle = OutputLifecycleEpoch(backendIdentity: backend, outputNonce: 403)
        let resource = ControlResourceIdentity.outputLifecycle(lifecycle)
        let registry = ControlTaskRegistry()
        let parent = try registry.createGroup(resource: .context(session: session, nonce: 404))
        let group = try registry.createGroup(resource: resource, parent: parent)
        let task = try registry.enqueue(group: group, slot: .suspend, policy: .safetyBypass)
        let changedSessionID = PlaybackSessionIdentity(sessionID: 999, requestID: session.requestID)
        let changedRequestID = PlaybackSessionIdentity(sessionID: session.sessionID, requestID: UUID())
        let resources: [ControlResourceIdentity] = [
            .outputLifecycle(.init(backendIdentity: .init(sessionIdentity: changedSessionID,
                backendGeneration: 402), outputNonce: 403)),
            .outputLifecycle(.init(backendIdentity: .init(sessionIdentity: changedRequestID,
                backendGeneration: 402), outputNonce: 403)),
            .outputLifecycle(.init(backendIdentity: .init(sessionIdentity: session,
                backendGeneration: 999), outputNonce: 403)),
            .outputLifecycle(.init(backendIdentity: backend, outputNonce: 999)),
            .backend(backend)
        ]
        var mutations = resources.map { changed in
            ControlTaskTicket(group: .init(resourceIdentity: changed,
                ownerTicket: .init(resourceIdentity: changed, nonce: group.ownerTicket.nonce),
                nonce: group.nonce), nonce: task.nonce)
        }
        mutations += [
            .init(group: .init(resourceIdentity: resource,
                ownerTicket: .init(resourceIdentity: resource, nonce: group.ownerTicket.nonce + 1),
                nonce: group.nonce), nonce: task.nonce),
            .init(group: .init(resourceIdentity: resource, ownerTicket: group.ownerTicket,
                nonce: group.nonce + 1), nonce: task.nonce),
            .init(group: group, nonce: task.nonce + 1)
        ]
        for (index, changed) in mutations.enumerated() {
            XCTAssertFalse(registry.claimStart(changed), "身份变异\(index)不能开启原命令")
            XCTAssertFalse(registry.requestCancel(changed), "身份变异\(index)不能取消原命令")
            XCTAssertFalse(registry.complete(changed), "身份变异\(index)不能退休原命令")
            XCTAssertNil(registry.phase(of: changed))
            let frozen = try OwnedPostIngressControlCommand(controlTaskTicket: changed,
                slot: .suspend, safetySnapshot: .cleanupOwnership, gatePolicy: .safetyBypass)
            XCTAssertEqual(frozen.controlTaskTicket, changed, "投影必须保存原错票，不能规范化成当前票")
        }
        XCTAssertTrue(registry.claimStart(task))
        let cleanup = try registry.enqueue(group: parent, slot: .suspend, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(cleanup))
        XCTAssertTrue(registry.seal(group))
        XCTAssertFalse(registry.join(group, from: task), "不能自join")
        XCTAssertFalse(registry.join(group, from: cleanup), "原子任务仍在运行")
        XCTAssertTrue(registry.complete(task))
        XCTAssertTrue(registry.join(group, from: cleanup), "parent必须保留自己的不同resource")
        let projected = try FrozenControlTaskGroupTicket(parent)
        XCTAssertEqual(projected.ticket, parent)
        let remainingResourceFields: [(ControlResourceIdentity, ControlResourceIdentity)] = [
            (.lease(session: session, leaseID: 501), .lease(session: session, leaseID: 502)),
            (.monitor(session: session, lifecycle: 503), .monitor(session: session, lifecycle: 504)),
            (.context(session: session, nonce: 505), .context(session: session, nonce: 506)),
            (.session(session), .session(changedSessionID)),
            (.session(session), .session(changedRequestID))
        ]
        for (original, changed) in remainingResourceFields {
            let ownerRegistry = ControlTaskRegistry()
            let ownedGroup = try ownerRegistry.createGroup(resource: original)
            let ownedTask = try ownerRegistry.enqueue(group: ownedGroup, slot: .suspend, policy: .safetyBypass)
            let forged = ControlTaskTicket(group: .init(resourceIdentity: changed,
                ownerTicket: .init(resourceIdentity: changed, nonce: ownedGroup.ownerTicket.nonce),
                nonce: ownedGroup.nonce), nonce: ownedTask.nonce)
            XCTAssertFalse(ownerRegistry.claimStart(forged))
            XCTAssertFalse(ownerRegistry.requestCancel(forged))
            XCTAssertFalse(ownerRegistry.complete(forged))
            XCTAssertTrue(ownerRegistry.claimStart(ownedTask))
        }
    }

    func testGroupCannotReleaseRunningChildOrAcceptChildAfterSeal() throws {
        let harness = try ControlCommandTestHarness()
        let command = try harness.enqueue(.suspend, policy: .safetyBypass)
        XCTAssertTrue(harness.run(command))
        XCTAssertFalse(harness.registry.releaseGroup(harness.group))
        XCTAssertTrue(harness.registry.seal(harness.group))
        XCTAssertThrowsError(try harness.registry.createGroup(resource: .session(testSession), parent: harness.group))
        XCTAssertTrue(harness.registry.complete(command))
        XCTAssertTrue(harness.registry.releaseGroup(harness.group))
        XCTAssertNil(harness.registry.phase(of: command))
        XCTAssertFalse(harness.registry.complete(command))
    }

    func testNotificationRouteHintsOnlyParkSpeculativeWorkUntilAuthoritativeSample() throws {
        let harness = try ControlCommandTestHarness()
        harness.ingressRouteChange(semantic: localRoute)
        let first = try harness.enqueue(.prepare, policy: .routeSpeculativeRateZero)
        harness.ingressRouteChange(semantic: localRoute)
        XCTAssertFalse(harness.run(first))
        XCTAssertEqual(harness.registry.phase(of: first), .queued)
        harness.openRoute()
        XCTAssertTrue(harness.run(first))
        harness.ingressRouteChange(semantic: airPlayRoute)
        XCTAssertEqual(harness.registry.phase(of: first), .running,
            "notification里的semantic只是hint；真实getter结果才有权撤销旧semantic工作")
    }

    func testTopologyHintWithoutChangedSemanticOnlyParksSpeculativeWork() throws {
        let harness = try ControlCommandTestHarness()
        harness.ingressRouteChange(semantic: localRoute)
        let ticket = try harness.enqueue(.prepare, policy: .routeSpeculativeRateZero)
        harness.ingressRouteChange(semantic: localRoute, topologyHint: true)
        XCTAssertFalse(harness.run(ticket))
        XCTAssertEqual(harness.registry.phase(of: ticket), .queued)
        harness.openRoute()
        XCTAssertTrue(harness.run(ticket))
    }

    func testEverySafetyOperationUsesSafetyPoolAndEligibleSpeculativeOperationParks() throws {
        let harness = try ControlCommandTestHarness()
        let safety: [ControlTaskSlot] = [.sampler, .cancel, .suspend, .retirement, .candidateCleanup,
                                        .committedCleanup, .teardown, .monitorStop, .leaseRelease]
        for slot in safety {
            let ticket = try harness.enqueue(slot, policy: .safetyBypass)
            if slot == .sampler {
                XCTAssertFalse(harness.run(ticket), "sampler仍占安全池，但无真实注册/组合lane不能裸claim")
                XCTAssertEqual(harness.registry.phase(of: ticket), .queued)
            } else { XCTAssertTrue(harness.run(ticket)) }
        }
        let factory = try harness.enqueue(.factory, policy: .routeSpeculativeRateZero)
        XCTAssertEqual(harness.registry.phase(of: factory), .queued,
            "factory仍占普通池；无正式admission时的claim拒绝由资源图测试覆盖")
        for slot: ControlTaskSlot in [.prepare, .candidateItem, .probe] {
            let ticket = try harness.enqueue(slot, policy: .routeSpeculativeRateZero)
            XCTAssertFalse(harness.run(ticket))
            XCTAssertEqual(harness.registry.phase(of: ticket), .queued)
        }
        XCTAssertEqual(harness.registry.occupancy.safetySlots, 9)
        XCTAssertEqual(harness.registry.occupancy.ordinarySlots, 4)
    }

    func testSafetyHardCapacityAndGroupCapacityRejectBeforeSideEffect() throws {
        let registry = ControlTaskRegistry()
        for index in 0..<16 {
            let group = try registry.createGroup(resource: .context(session: testSession, nonce: UInt64(index)))
            _ = try registry.enqueue(group: group, slot: .suspend, policy: .safetyBypass)
        }
        let extra = try registry.createGroup(resource: .context(session: testSession, nonce: 16))
        XCTAssertThrowsError(try registry.enqueue(group: extra, slot: .suspend, policy: .safetyBypass))
        _ = try registry.enqueue(group: extra, slot: .factory, policy: .routeSpeculativeRateZero)
        for index in 17..<32 {
            _ = try registry.createGroup(resource: .context(session: testSession, nonce: UInt64(index)))
        }
        XCTAssertThrowsError(try registry.createGroup(resource: .context(session: testSession, nonce: 32)))
    }

    func testRouteNeutralCanAcquireDuringExistingInterruptionButDataPlaneCannotStart() throws {
        let registry = ControlTaskRegistry()
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        let acquire = try beginManagedAcquisition(registry)
        let prepare = try registry.enqueue(group: acquire.group, slot: .prepare, policy: .routeSpeculativeRateZero)
        XCTAssertTrue(registry.claimStart(acquire))
        XCTAssertFalse(registry.claimStart(prepare))
        XCTAssertEqual(registry.phase(of: prepare), .terminal(.canceled),
            "已有interruption会取消数据面工作，但不能取消真实route-neutral reservation")
    }

    func testQueuedAndRunningReservationSurviveInterruptionEpochAndFenceChanges() throws {
        for running in [false, true] {
            let registry = ControlTaskRegistry()
            let acquire = try beginManagedAcquisition(registry)
            if running { XCTAssertTrue(registry.claimStart(acquire)) }
            registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            XCTAssertEqual(registry.phase(of: acquire), running ? .running : .queued)
            registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
            XCTAssertEqual(registry.phase(of: acquire), running ? .running : .queued)
            if !running { XCTAssertTrue(registry.claimStart(acquire)) }
            XCTAssertFalse(registry.claimStart(acquire), "同一真实acquisition只能取得一次SDK调用权")
            XCTAssertTrue(registry.completeOutputAcquisitionWithoutLease(acquire))
            XCTAssertEqual(registry.phase(of: acquire), .terminal(.completed))
        }
    }

    func testExplicitQueuedCancelIsTerminalWithoutSDKCompletion() throws {
        let harness = try ControlCommandTestHarness()
        let ticket = try harness.enqueue(.factory, policy: .routeSpeculativeRateZero)
        XCTAssertTrue(harness.registry.requestCancel(ticket))
        XCTAssertEqual(harness.registry.phase(of: ticket), .terminal(.canceled))
        XCTAssertFalse(harness.registry.complete(ticket))
        XCTAssertTrue(harness.registry.retire(ticket))
        XCTAssertEqual(harness.calls, 0)
    }

    func testPendingSpeculativeResultCannotCommitAndSameSemanticOnlyCommitsOnce() throws {
        let harness = try ControlCommandTestHarness()
        harness.ingressRouteChange(semantic: localRoute)
        harness.openRoute()
        let ticket = try harness.enqueue(.prepare, policy: .routeSpeculativeRateZero)
        XCTAssertTrue(harness.run(ticket))
        harness.ingressRouteChange(semantic: localRoute)
        XCTAssertTrue(harness.registry.complete(ticket))
        XCTAssertFalse(harness.registry.claimCompletedResult(ticket))
        harness.openRoute()
        XCTAssertTrue(harness.registry.claimCompletedResult(ticket))
        XCTAssertFalse(harness.registry.claimCompletedResult(ticket))
    }

    func testCompletedResultCannotCommitAfterSystemChangeOrGroupSeal() throws {
        for reset in [false, true] {
            let harness = try ControlCommandTestHarness()
            harness.openRoute()
            let ticket = try harness.enqueue(.prepare, policy: .routeSpeculativeRateZero)
            XCTAssertTrue(harness.run(ticket))
            XCTAssertTrue(harness.registry.complete(ticket))
            if reset {
                harness.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            } else {
                XCTAssertTrue(harness.registry.seal(harness.group))
            }
            XCTAssertFalse(harness.registry.claimCompletedResult(ticket))
        }
    }

    func testConcurrentRunnersProduceOneExternalCall() throws {
        let harness = try ControlCommandTestHarness()
        let registry = harness.registry
        let ticket = try harness.enqueue(.suspend, policy: .safetyBypass)
        let calls = ExternalControlCallSpy()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            if registry.claimStart(ticket) { calls.invoke(onControlExecutor: registry.executor.isIsolated) }
        }
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(calls.calledOnControlExecutor)
    }

    func testCallbackRevokesWhileAsyncDrainCannotRun() throws {
        let harness = try ControlCommandTestHarness()
        harness.openRoute()
        let ticket = try harness.enqueue(.activation, policy: .activationRequiresOpen)
        harness.registry.executor.sync {
            harness.ingressRouteChange()
            XCTAssertFalse(harness.registry.claimStart(ticket))
        }
        XCTAssertEqual(harness.registry.phase(of: ticket), .terminal(.canceled))
    }


    func testSafetyReserveActivatesPastEightSlots() throws {
        let registry = ControlTaskRegistry()
        for index in 0..<9 {
            let group = try registry.createGroup(resource: .context(session: testSession, nonce: UInt64(index)))
            _ = try registry.enqueue(group: group, slot: .suspend, policy: .safetyBypass)
            XCTAssertEqual(registry.occupancy.safetyReserveInUse, index >= 8)
        }
        XCTAssertEqual(registry.occupancy.safetySlots, 9)
        XCTAssertEqual(registry.occupancy.ordinarySlots, 0)
        XCTAssertEqual(registry.occupancy.groups, 9)
    }
}

private let testSession = PlaybackSessionIdentity(sessionID: 42, requestID: UUID())
private let localRoute = PlaybackRouteSemanticIdentity(ports: .hdmi, backend: .sampleBuffer,
    outputConfigurationIncarnation: OutputConfigurationIncarnation(rawValue: 1),
    endpointTopologyToken: EndpointTopologyToken(rawValue: 1))
private let airPlayRoute = PlaybackRouteSemanticIdentity(ports: .airPlay, backend: .hlsAVPlayer,
    outputConfigurationIncarnation: OutputConfigurationIncarnation(rawValue: 2),
    endpointTopologyToken: EndpointTopologyToken(rawValue: 2))

private func beginManagedAcquisition(_ registry: ControlTaskRegistry) throws -> ControlTaskTicket {
    let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(
        identity: .init(sessionIdentity: testSession, nonce: 1), kind: .coldStart,
        originInstant: 0, cap: 15_000_000_000, accumulatedEffectiveTime: 0,
        runningSince: nil, freezeGeneration: 0
    ))
    return try XCTUnwrap(registry.beginOutputAcquisition(
        session: testSession, parent: parent, resetRecoveryMandatorySuffix: 3_000_000_000
    ))
}

private final class ControlCommandTestHarness {
    let registry = ControlTaskRegistry()
    let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
    let group: ControlTaskGroupTicket
    var calls = 0

    init() throws {
        group = try registry.createGroup(resource: .session(session))
    }

    func enqueue(_ slot: ControlTaskSlot, policy: ControlGatePolicy) throws -> ControlTaskTicket {
        try registry.enqueue(group: group, slot: slot, policy: policy)
    }

    func ingressRouteChange(semantic: PlaybackRouteSemanticIdentity? = nil, topologyHint: Bool = false) {
        registry.executor.safetyIngress.beginRouteObservation(PlaybackRouteIngress(
            sessionIdentity: session, monitorLifecycle: 1, notificationRevision: 1,
            reasonBits: 1, topologyChangeHint: topologyHint, outputConfigurationChanged: false,
            observedRoute: semantic
        ))
    }

    func openRoute() {
        registry.executor.sync {
            while true {
                let result = registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership) {
                    $0.routeObservationGateOpen = true
                }
                if case .retry = result { continue }
                break
            }
        }
    }

    func run(_ ticket: ControlTaskTicket) -> Bool {
        guard registry.claimStart(ticket) else { return false }
        calls += 1
        return true
    }
}
