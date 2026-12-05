// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import Security
import XCTest
@testable import VPlayerPlayback

/// 测试只通过真实cell设置/读取gate，不提供生产资源决策旁路。
func setTestRouteGate(_ open: Bool, registry: ControlTaskRegistry) {
    registry.executor.sync {
        while true {
            switch registry.executor.withSafetyIngressBarrier(operationDescriptor: .resourceOwnership,
                operation: { $0.routeObservationGateOpen = open }) {
            case .retry: continue
            case .performed: return
            case .rejected: XCTFail("测试gate设置被拒绝"); return
            }
        }
    }
}

func testRouteGate(registry: ControlTaskRegistry) -> Bool {
    var open = false
    registry.executor.sync {
        while true {
            switch registry.executor.withSafetyIngressBarrier(operationDescriptor: .cleanupOwnership,
                operation: { $0.routeObservationGateOpen }) {
            case .retry: continue
            case .performed(let value): open = value; return
            case .rejected: XCTFail("清理只读barrier不应拒绝"); return
            }
        }
    }
    return open
}

/// fixture只驱动真实登记/完成入口；停止次序与资源是否可释放仍由生产图判断。
func stopOwnedMonitor(_ registry: ControlTaskRegistry) throws {
    let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
    let ticket = try XCTUnwrap(registry.beginOutputMonitorStop(contextNonce: context.contextNonce))
    XCTAssertTrue(registry.claimStart(ticket))
    XCTAssertTrue(OutputCleanupCoordinator(registry: registry).completeMonitorStop(ticket,
        lifecycle: try graphMonitorLifecycle(registry)))
}

func graphMonitorLifecycle(_ registry: ControlTaskRegistry) throws -> UInt64 {
    switch registry.ownedResourceSnapshot()?.payload {
    case .monitor(_, let lifecycle): return lifecycle
    case .lease(_, _, let lifecycle, _), .backend(_, _, _, let lifecycle, _): return try XCTUnwrap(lifecycle)
    default: throw ControlTaskRegistry.Failure.invalidGroup
    }
}

func assertSameReservation(_ lhs: CleanupReservation, _ rhs: CleanupReservation,
    file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(lhs.ticket, rhs.ticket, file: file, line: line)
    XCTAssertEqual(lhs.contextNonce, rhs.contextNonce, file: file, line: line)
    XCTAssertEqual(lhs.terminalOwner, rhs.terminalOwner, file: file, line: line)
    XCTAssertEqual(lhs.terminal, rhs.terminal, file: file, line: line)
    XCTAssertEqual(lhs.deactivationPhaseNonce, rhs.deactivationPhaseNonce, file: file, line: line)
    XCTAssertEqual(lhs.predecessorContextNonce, rhs.predecessorContextNonce, file: file, line: line)
    XCTAssertEqual(lhs.leaseOnlyContextNonce, rhs.leaseOnlyContextNonce, file: file, line: line)
    XCTAssertEqual(lhs.monitorOnlyContextNonce, rhs.monitorOnlyContextNonce, file: file, line: line)
    XCTAssertEqual(lhs.retainedSuccessorContextNonce, rhs.retainedSuccessorContextNonce, file: file, line: line)
    XCTAssertEqual(lhs.consumedConversions, rhs.consumedConversions, file: file, line: line)
    for stage in ReservedCleanupStage.allCases {
        XCTAssertEqual(lhs[stage].index, rhs[stage].index, file: file, line: line)
        XCTAssertEqual(lhs[stage].nonce, rhs[stage].nonce, file: file, line: line)
        XCTAssertEqual(lhs[stage].consumed, rhs[stage].consumed, file: file, line: line)
    }
}

final class ResourceLifetimeObservation: @unchecked Sendable {
    weak var registry: ControlTaskRegistry?
    private let lock = NSLock()
    private var storedCount = 0
    private var storedOnExecutor = false
    init(registry: ControlTaskRegistry) { self.registry = registry }
    var count: Int { lock.withLock { storedCount } }
    var releasedOnExecutor: Bool { lock.withLock { storedOnExecutor } }
    func released() {
        lock.withLock {
            storedCount += 1
            storedOnExecutor = storedOnExecutor || registry?.executor.isIsolated == true
        }
    }
}

final class ResourceLifetimeSpy: OwnedPlaybackResource {
    let observation: ResourceLifetimeObservation
    init(_ observation: ResourceLifetimeObservation) { self.observation = observation }
    deinit { observation.released() }
}

typealias OutputTestClock = ManualPlaybackClock

/// 图层SDK替代器只回送这次真实claim的完整原permit，不读取回调时的current来重造调用身份。
func claimGraphAudioCall(_ registry: ControlTaskRegistry, lane: AudioSessionBlockingCallLane, _ ticket: ControlTaskTicket,
    family: AudioSessionCallFamily = .audio) throws -> AudioSessionBlockingCallRequest {
    guard case .claimed(let request) = registry.executor.performAudioSessionCall(.claim(ticket, lane: lane, family: family)) else {
        XCTFail("准确queued AudioSession原票未能claim")
        throw ControlTaskRegistry.Failure.invalidGroup
    }
    return request
}

func completeGraphAudioCall(_ registry: ControlTaskRegistry, lane: AudioSessionBlockingCallLane, _ request: AudioSessionBlockingCallRequest,
    _ result: AudioSessionBlockingCallResult) throws -> AudioSessionBlockingCallCompletion {
    guard case .completed(let completion, _, _, _) = registry.executor.performAudioSessionCall(
        .complete(.init(permit: request.permit, result: result), lane: lane)) else {
        XCTFail("准确SDK结果未结清")
        throw ControlTaskRegistry.Failure.invalidGroup
    }
    return completion
}

func graphAudioCall(_ registry: ControlTaskRegistry, lane: AudioSessionBlockingCallLane, _ ticket: ControlTaskTicket,
    _ result: AudioSessionBlockingCallResult) throws -> AudioSessionBlockingCallCompletion {
    try completeGraphAudioCall(registry, lane: lane, claimGraphAudioCall(registry, lane: lane, ticket), result)
}

func graphOwnedDeactivation(_ registry: ControlTaskRegistry) -> AudioSessionDeactivationDisposition? {
    switch registry.ownedResourceSnapshot()?.payload {
    case .lease(_, _, _, let disposition), .backend(_, _, _, _, let disposition): return disposition
    default: return nil
    }
}

/// 图层事实替代只手工回送真实claim的结果，不执行owner链；新生命周期测试不使用此边界。
private final class GraphAudioSessionSDK: PlaybackAudioSessionSDK, Sendable {
    func setPlaybackCategory(policy: AudioSessionActualPolicy) throws {}
    func setSupportsMultichannelContent() throws {}
    func activate() async throws -> Bool { true }
    func deactivate() async throws -> Bool { true }
    func currentRoute() -> any AudioSessionRouteSnapshot { GraphEmptyRoute() }
    func fillRandomBytes(_ bytes: UnsafeMutableRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        return SecRandomCopyBytes(kSecRandomDefault, bytes.count, base) == errSecSuccess
    }
}
private final class GraphEmptyRoute: AudioSessionRouteSnapshot, Sendable {
    var endpointCount: Int { 0 }
    func endpoint(at index: Int) -> AudioSessionRouteEndpoint { preconditionFailure("空路由不存在端点") }
}
func bindGraphAudioSessionLane(_ registry: ControlTaskRegistry) throws -> AudioSessionBlockingCallLane {
    let lane = AudioSessionBlockingCallLane(sdk: GraphAudioSessionSDK())
    guard registry.bindAudioSessionLane(lane) else { throw ControlTaskRegistry.Failure.invalidGroup }
    return lane
}

/// 图层测试仍让真实lane投影产生有界端点证据；最终token由Authority签发。
struct GraphRouteCall {
    let request: AudioSessionBlockingCallRequest
    let observation: RouteObservationTicket
    let lane: AudioSessionBlockingCallLane
    // 原claim后的只读通知元数据，仅用于测试制造下一通知；不参与SDK权限或最终token发行。
    let notificationRevision: UInt64
    let observationHint: PlaybackRouteSemanticIdentity?
    var source: ControlTaskTicket { request.permit.record }
}

func claimGraphRoute(_ registry: ControlTaskRegistry, lane: AudioSessionBlockingCallLane,
    observation: RouteObservationTicket, source: ControlTaskTicket) throws -> GraphRouteCall {
    let request = try claimGraphAudioCall(registry, lane: lane, source, family: .sampler)
    XCTAssertEqual(request.permit.operation, .currentRoute)
    guard case .pending(let pending) = registry.outputRouteObservationSnapshot(), pending.ticket == observation,
          pending.sampler == source, pending.sampleInFlight else { throw ControlTaskRegistry.Failure.invalidGroup }
    return .init(request: request, observation: observation, lane: lane,
        notificationRevision: pending.latestNotificationRevision, observationHint: pending.latestObservation?.observedRoute)
}

final class GraphRouteSnapshot: AudioSessionRouteSnapshot, Sendable {
    let endpoints: [AudioSessionRouteEndpoint]
    init(_ endpoints: [AudioSessionRouteEndpoint]) { self.endpoints = endpoints }
    var endpointCount: Int { endpoints.count }
    func endpoint(at index: Int) -> AudioSessionRouteEndpoint { endpoints[index] }
    static var builtIn: GraphRouteSnapshot {
        .init([.init(uid: "图层内置输出", portType: AVAudioSession.Port.builtInSpeaker.rawValue as NSString, dataSource: .missing)])
    }
    static func ports(_ ports: PlaybackRoutePorts, endpointKey: String = "图层端点") -> GraphRouteSnapshot {
        let values: [(PlaybackRoutePorts, AVAudioSession.Port)] = [(.builtIn, .builtInSpeaker), (.hdmi, .HDMI),
            (.airPlay, .airPlay), (.bluetooth, .bluetoothA2DP), (.other, AVAudioSession.Port(rawValue: "其他"))]
        return .init(values.filter { ports.contains($0.0) }.map {
            .init(uid: "\(endpointKey)-\($0.1.rawValue)" as NSString,
                portType: $0.1.rawValue as NSString, dataSource: .missing)
        })
    }
}

func completeGraphRoute(_ registry: ControlTaskRegistry, _ call: GraphRouteCall,
    snapshot: any AudioSessionRouteSnapshot) throws -> AudioSessionBlockingCallCompletion {
    let registration = try XCTUnwrap(call.request.registration)
    let evidence = AudioSessionBlockingCallLane.project(snapshot, salt: registration.salt)
    return try completeGraphAudioCall(registry, lane: call.lane, call.request, .route(evidence))
}

/// Tests that need an active reset generation explicitly admit the user action first.
func prepareGraphResetActivationAfterUserResume(_ registry: ControlTaskRegistry,
    contextNonce: UInt64) throws -> ControlTaskTicket? {
    let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
    XCTAssertEqual(context.contextNonce, contextNonce)
    let lease = try XCTUnwrap(registry.audioSessionLease(session: context.sessionIdentity))
    return registry.prepareExplicitResume(for: lease)
}

/// A fresh current-epoch user action starts logical recovery; it grants no
/// physical activation or drain proof. Keep the reset-only parked state visible.
func authorizeGraphResetRecoveryClock(_ registry: ControlTaskRegistry,
    file: StaticString = #filePath, line: UInt = #line) throws {
    let before = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot(), file: file, line: line)
    XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired,
        file: file, line: line)
    XCTAssertNil(before.runningSince, file: file, line: line)
    XCTAssertNil(before.deadlineArm, file: file, line: line)
    XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)),
        .acceptedWaiting, file: file, line: line)
    let after = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot(), file: file, line: line)
    XCTAssertEqual(after.ticketIdentity, before.ticketIdentity, file: file, line: line)
    XCTAssertEqual(after.accumulatedEffectiveTime, before.accumulatedEffectiveTime, file: file, line: line)
    XCTAssertEqual(after.runningSince, registry.clock.nowNanoseconds, file: file, line: line)
    XCTAssertNotNil(after.deadlineArm, file: file, line: line)
    XCTAssertFalse(registry.executor.safetyIngress.snapshot.outputPermitPresent, file: file, line: line)
}

struct ResetAcquiringOutputFixture {
    let clock: OutputTestClock
    let registry: ControlTaskRegistry
    let lane: AudioSessionBlockingCallLane
    let acquire: ControlTaskTicket
    let parentIdentity: PlaybackProgressBudgetTicket.Identity
    init(allocator: PlaybackIdentityAllocator = .init(),
        clock: OutputTestClock = .init(100), freshUserPlayback: Bool = false) throws {
        self.clock = clock
        registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        lane = try bindGraphAudioSessionLane(registry)
        let root = try capturedResetRoot(registry)
        let proof = try XCTUnwrap(registry.issueEmptyOutputResetDrainProof(root: root))
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired,
            "reset alone must keep recovery parked until a fresh user action")
        let parent: CurrentPlaybackOperationDeadlineTicket
        if freshUserPlayback {
            parent = try registry.admitPlaybackRequest(requestID: UUID())
            guard case .coldStart(let admittedParent) = parent else {
                throw ControlTaskRegistry.Failure.invalidGroup
            }
            parentIdentity = admittedParent.identity
            XCTAssertEqual(registry.playbackRequestAdmissionSnapshot(), parent)
            XCTAssertFalse(registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        } else {
            parentIdentity = .init(sessionIdentity: .init(sessionID: 1, requestID: UUID()), nonce: 1)
            parent = .coldStart(.init(identity: parentIdentity,
                kind: .coldStart, originInstant: 50, cap: 40_000_000_000,
                accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        }
        let session = parentIdentity.sessionIdentity
        let parentCap: UInt64
        switch parent {
        case .coldStart(let budget), .outputRecovery(let budget): parentCap = budget.cap
        }
        XCTAssertGreaterThan(parentCap, 30_000_000_000)
        guard parentCap > 30_000_000_000 else { throw ControlTaskRegistry.Failure.invalidGroup }
        acquire = try XCTUnwrap(registry.beginResetOutputAcquisition(session: session, parent: parent,
            admission: .init(proof: proof, mandatorySuffix: 30_000_000_000, inheritedRouteAvailabilityConstraint: nil)))
        let state = try XCTUnwrap(registry.resetPreRouteDeadlineSnapshot())
        XCTAssertEqual(state.boundaryEffectiveElapsed, parentCap - 30_000_000_000)
        XCTAssertEqual(registry.phase(of: acquire), .queued)
        XCTAssertNil(registry.outputResourceContextSnapshot()?.acquisitionDeadline,
            "logical recovery authorization must not start an unclaimed physical acquire deadline")
        if freshUserPlayback {
            XCTAssertEqual(state.runningSince, clock.read())
            XCTAssertNotNil(state.deadlineArm)
        } else {
            XCTAssertNil(state.runningSince)
            XCTAssertNil(state.deadlineArm)
        }
    }
    func acceptLease() throws {
        XCTAssertTrue(registry.claimStart(acquire))
        let salt = try XCTUnwrap(lane.makeEndpointSalt())
        XCTAssertNotNil(try registry.registerAudioSessionLease(acquire, salt: salt))
    }
    func configureAndHandoff(capability: Bool = true) throws {
        try acceptLease()
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let parent = try XCTUnwrap(context.parentDeadline)
        let category = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(contextNonce: context.contextNonce, parent: parent))
        let categoryCompletion = try graphAudioCall(registry, lane: lane, category, .configuration(.categorySucceeded))
        let multichannel = try XCTUnwrap(categoryCompletion.followUp)
        let completed = try graphAudioCall(registry, lane: lane, multichannel, .configuration(.multichannelCapability(capability)))
        XCTAssertEqual(completed.disposition, .accepted)
        XCTAssertNil(completed.followUp, "inactive配置不会偷偷启动activation")
        XCTAssertNil(registry.phase(of: category))
        XCTAssertNil(registry.phase(of: multichannel))
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed = try registry.commitAcquisitionRelayAndContext(token) else { return XCTFail("inactive交接失败") }
    }
    @discardableResult
    func activateResetAndCommit() throws -> ControlTaskTicket {
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(registry, contextNonce: context.contextNonce))
        let completion = try graphAudioCall(registry, lane: lane, activation, .activation(nil))
        XCTAssertEqual(completion.disposition, .accepted)
        let sampler = try XCTUnwrap(completion.followUp)
        XCTAssertEqual(registry.phase(of: sampler), .queued)
        XCTAssertNil(registry.phase(of: activation))
        return activation
    }
}

struct AcquiringOutputFixture {
    let registry: ControlTaskRegistry
    let lane: AudioSessionBlockingCallLane
    let clock: OutputTestClock
    let contextNonce: UInt64
    let parent: CurrentPlaybackOperationDeadlineTicket
    let acquisition: ControlTaskTicket
    init(registry suppliedRegistry: ControlTaskRegistry? = nil, sessionID: UInt64 = 1, requestID: UUID = UUID(),
        clock: OutputTestClock = .init(100), parentCap: UInt64 = 15_000_000_000,
        resetRecoveryMandatorySuffix: UInt64 = 3_000_000_000, audioLane: AudioSessionBlockingCallLane? = nil) throws {
        let registry = suppliedRegistry ?? ControlTaskRegistry(allocator: .init(), clock: clock)
        self.registry = registry
        self.lane = try audioLane ?? bindGraphAudioSessionLane(registry)
        guard registry.bindAudioSessionLane(lane) else { throw ControlTaskRegistry.Failure.invalidGroup }
        self.clock = clock
        let session = PlaybackSessionIdentity(sessionID: sessionID, requestID: requestID)
        parent = .coldStart(.init(identity: .init(sessionIdentity: session, nonce: 1), kind: .coldStart,
            originInstant: 0, cap: parentCap, accumulatedEffectiveTime: 0, runningSince: nil, freezeGeneration: 0))
        acquisition = try XCTUnwrap(registry.beginOutputAcquisition(session: session, parent: parent,
            resetRecoveryMandatorySuffix: resetRecoveryMandatorySuffix))
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.parentDeadline, parent)
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        contextNonce = reservation.contextNonce
        XCTAssertTrue(registry.claimStart(acquisition))
        let salt = try XCTUnwrap(lane.makeEndpointSalt())
        XCTAssertNotNil(try registry.registerAudioSessionLease(acquisition, salt: salt))
    }

    func prepareActivation(capability: Bool = true,
        actualPolicy: AudioSessionActualPolicy = .longFormAudio) throws -> ControlTaskTicket {
        let category = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(contextNonce: contextNonce, parent: parent))
        let preferredFailure = AudioSessionFixedFailure(domain: .audioSession, code: -1)
        var completion = try graphAudioCall(registry, lane: lane, category,
            .configuration(actualPolicy == .longFormAudio ? .categorySucceeded : .failed(preferredFailure)))
        XCTAssertNil(registry.phase(of: category))
        if actualPolicy == .default {
            let fallback = try XCTUnwrap(completion.followUp)
            completion = try graphAudioCall(registry, lane: lane, fallback, .configuration(.categorySucceeded))
            XCTAssertNil(registry.phase(of: fallback))
        }
        let multichannel = try XCTUnwrap(completion.followUp)
        completion = try graphAudioCall(registry, lane: lane, multichannel, .configuration(.multichannelCapability(capability)))
        XCTAssertEqual(completion.disposition, .accepted)
        XCTAssertNil(registry.phase(of: multichannel))
        let activation = try XCTUnwrap(completion.followUp)
        XCTAssertEqual(registry.phase(of: activation), .queued)
        return activation
    }

    func configureAndActivate(actualPolicy: AudioSessionActualPolicy = .longFormAudio) throws -> ControlTaskTicket {
        let activation = try prepareActivation(actualPolicy: actualPolicy)
        let completion = try graphAudioCall(registry, lane: lane, activation, .activation(nil))
        XCTAssertEqual(completion.disposition, .accepted)
        XCTAssertNil(completion.followUp)
        XCTAssertNotNil(registry.outputAcquisitionCommitSnapshot())
        XCTAssertNil(registry.phase(of: activation))
        return activation
    }
}

/// 旧4b oracle共享的真实准备链；仅选择SDK测试输入，不登记外来phase或proof。
struct ActualAudioConfigurationFixture {
    let registry: ControlTaskRegistry
    let lane: AudioSessionBlockingCallLane
    let ticket: ControlTaskTicket
    private let contextNonce: UInt64
    private let parent: CurrentPlaybackOperationDeadlineTicket
    private let resetInactive: Bool

    init(resetInactive: Bool = false, resetAcquisition: Bool = false) throws {
        self.resetInactive = resetInactive
        if resetInactive {
            let fixture = try ResetAcquiringOutputFixture()
            try fixture.configureAndHandoff()
            registry = fixture.registry
            lane = fixture.lane
            _ = try capturedResetRoot(registry)
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(OutputCleanupCoordinator(registry: registry).begin(contextNonce: context.contextNonce,
                reason: .recovery, at: fixture.clock.read(), teardown: true))
            let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
            XCTAssertTrue(registry.claimStart(ownerTask))
            XCTAssertTrue(registry.complete(ownerTask))
            XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
            ticket = try XCTUnwrap(registry.beginRetainedOutputResetConfiguration(owner: owner, mandatorySuffix: 3_000_000_000))
            let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
            contextNonce = retained.contextNonce
            parent = try XCTUnwrap(retained.parentDeadline)
        } else if resetAcquisition {
            let fixture = try ResetAcquiringOutputFixture()
            try fixture.acceptLease()
            registry = fixture.registry
            lane = fixture.lane
            let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
            contextNonce = context.contextNonce
            parent = try XCTUnwrap(context.parentDeadline)
            ticket = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(contextNonce: contextNonce, parent: parent))
        } else {
            let fixture = try AcquiringOutputFixture()
            registry = fixture.registry
            lane = fixture.lane
            contextNonce = fixture.contextNonce
            parent = fixture.parent
            ticket = try XCTUnwrap(registry.beginOutputAcquisitionConfiguration(contextNonce: contextNonce, parent: parent))
        }
    }

    func next() throws -> ControlTaskTicket? {
        if resetInactive { return try registry.beginOutputRetainedResetConfigurationStep(contextNonce: contextNonce) }
        return try registry.beginOutputAcquisitionConfiguration(contextNonce: contextNonce, parent: parent)
    }
}

struct ActualAudioActivationFixture {
    let allocator = PlaybackIdentityAllocator()
    let registry: ControlTaskRegistry
    let lane: AudioSessionBlockingCallLane
    let ticket: ControlTaskTicket
    let kind: Int

    init(kind: Int, capability: Bool = true) throws {
        self.kind = kind
        if kind == 0 {
            let clock = OutputTestClock(100)
            let fixture = try AcquiringOutputFixture(
                registry: ControlTaskRegistry(allocator: allocator, clock: clock), clock: clock)
            registry = fixture.registry
            lane = fixture.lane
            ticket = try fixture.prepareActivation(capability: capability)
        } else {
            let fixture = try ResetAcquiringOutputFixture(allocator: allocator)
            try fixture.configureAndHandoff(capability: capability)
            registry = fixture.registry
            lane = fixture.lane
            if kind == 1 {
                ticket = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(registry,
                    contextNonce: try XCTUnwrap(registry.outputResourceContextSnapshot()).contextNonce))
            } else {
                let previous = try fixture.activateResetAndCommit()
                XCTAssertNil(registry.phase(of: previous), "组合完成已退休原activation，sampler后继仍由新原票承接")
                fixture.clock.set(200)
                registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
                fixture.clock.set(300)
                registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
                ticket = try XCTUnwrap(registry.beginOutputReactivation(
                    contextNonce: try XCTUnwrap(registry.outputResourceContextSnapshot()).contextNonce,
                    mandatorySuffix: 1_000_000_000))
            }
        }
    }

}

struct ActualOrdinaryReactivationFixture {
    let registry: ControlTaskRegistry
    let lane: AudioSessionBlockingCallLane
    let ticket: ControlTaskTicket
    let proof: InterruptionDrainProof

    init(drainBeforeEnded: Bool) async throws {
        var preparedProof: InterruptionDrainProof?
        let fixture = try StableOutputFixture()
        registry = fixture.registry
        lane = fixture.acquisition.lane
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let retained = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: retained.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let factory = try XCTUnwrap(registry.claimOutputSuccessor(try XCTUnwrap(rebase.successorClaim)))
        XCTAssertTrue(registry.claimStart(factory))
        let identity = try XCTUnwrap(registry.outputResourceContextSnapshot()?.candidateBackendIdentity)
        let backend = TrackingPlaybackBackend(identity: identity, kind: .sampleBuffer, harness: nil)
        XCTAssertTrue(try registry.completeOutputFactory(factory, candidate: backend))
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        _ = registry.outputResourceContextSnapshot()
        if let source = context.sourceTask { XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil)) }
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: context.contextNonce, reason: .recovery,
            at: fixture.acquisition.clock.read(), teardown: false))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let cleanup = try XCTUnwrap(registry.claimOutputBackendCleanup(stop.task, owner: owner))
        let invocation = try XCTUnwrap(cleanup.suspendInvocation)
        let suspended = await cleanup.backend.suspendOutput(invocation: invocation)
        guard case .quiescent = suspended else { throw ControlTaskRegistry.Failure.invalidGroup }
        XCTAssertTrue(registry.completeOutputSuspend(suspended, invocation: invocation, backend: cleanup.backend))
        let retirement = try XCTUnwrap(coordinator.advance(owner: owner))
        let retiring = try XCTUnwrap(registry.claimOutputBackendCleanup(retirement, owner: owner))
        let retirementResult = await retiring.backend.retireOutput(epoch: invocation.lifecycle)
        XCTAssertEqual(retirementResult, .confirmedLocalOutputStopped)
        XCTAssertTrue(coordinator.completeRetirement(retirement, lifecycle: invocation.lifecycle))
        if drainBeforeEnded {
            guard case .settled(let value, nil) = registry.settleOutputInterruptionDrain(owner: owner) else { throw ControlTaskRegistry.Failure.invalidGroup }
            preparedProof = value
        }
        XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
        XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
        XCTAssertTrue(registry.complete(ownerTask))
        XCTAssertEqual(try registry.retireOutputControlRecord(ownerTask), .retired(followUp: nil))
        registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        if drainBeforeEnded {
            ticket = try XCTUnwrap(registry.beginOutputReactivation(contextNonce: context.contextNonce, mandatorySuffix: 1_000_000_000))
        } else {
            guard case .settled(let value, let followUp) = registry.settleOutputInterruptionDrain(owner: owner) else { throw ControlTaskRegistry.Failure.invalidGroup }
            preparedProof = value
            ticket = try XCTUnwrap(followUp)
        }
        proof = try XCTUnwrap(preparedProof)
    }
}

final class OutputNoopTerminalCleanupReceiver: PlaybackOwnedCleanupReceiving, @unchecked Sendable {
    func performOwnedTerminalCleanup(owner: OutputTransitionOwnerTicket,
        task: ControlTaskTicket, terminalState: PlaybackState) async {}
}

/// A control-layer backend with a real registry-installed issuer and owned rate state.
/// It does not turn caller booleans into authority or expose an issuer constructor.
final class OutputGraphPlaybackBackend: PlaybackBackend,
    SampleBufferQuiescenceIssuerInstalling, @unchecked Sendable {
    let identity: PlaybackBackendIdentity
    var presentation: PlaybackPresentation? { nil }
    private let lock = NSLock()
    private var physicalRate: Float = 0
    private var issuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer?
    private let observation: ResourceLifetimeObservation?

    init(identity: PlaybackBackendIdentity, observation: ResourceLifetimeObservation? = nil) {
        self.identity = identity
        self.observation = observation
    }

    func installSampleBufferQuiescenceIssuer(
        _ issuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer
    ) {
        lock.withLock { self.issuer = issuer }
    }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {}
    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {}
    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        guard invocation.performPositiveRateSideEffect({
            lock.withLock { physicalRate = 1 }
        }) else { throw PlaybackCoreError.outputActivationRejected }
    }

    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async
        -> BackendSuspendResult {
        stopAndReadBack(invocation: invocation, preparedPreserved: true)
    }

    func stopAndReadBack(invocation: ControlTaskRegistry.BackendSuspendInvocation,
                        preparedPreserved: Bool) -> BackendSuspendResult {
        lock.withLock {
            physicalRate = 0
            guard let proof = issuer?.issue(backendIdentity: identity,
                invocation: invocation, observedRate: physicalRate,
                preparedPreserved: preparedPreserved) else { return .requiresRetirement }
            return .quiescent(proof)
        }
    }

    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        lock.withLock { physicalRate = 0; issuer = nil }
        return .confirmedLocalOutputStopped
    }

    deinit { observation?.released() }
}

/// Keeps the original claimed invocation, but does not extend backend lifetime beyond
/// the registry's owner. This matters to tests that verify exact teardown release.
final class OutputGraphSuspension {
    private weak var backend: OutputGraphPlaybackBackend?
    private let invocation: ControlTaskRegistry.BackendSuspendInvocation
    var closeClaim: PotentiallyAudibleOutputCloseClaim? { invocation.closeClaim }

    fileprivate init(backend: OutputGraphPlaybackBackend,
                     invocation: ControlTaskRegistry.BackendSuspendInvocation) {
        self.backend = backend
        self.invocation = invocation
    }

    func complete(in registry: ControlTaskRegistry, preparedPreserved: Bool) -> Bool {
        guard let backend else { return false }
        let result = backend.stopAndReadBack(invocation: invocation,
                                             preparedPreserved: preparedPreserved)
        return registry.completeOutputSuspend(result, invocation: invocation, backend: backend)
    }
}

func claimGraphSuspend(_ registry: ControlTaskRegistry, _ ticket: OutputSuspendTicket,
                       file: StaticString = #filePath, line: UInt = #line) throws
    -> OutputGraphSuspension {
    let owner = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner,
                             file: file, line: line)
    let cleanup = try XCTUnwrap(registry.claimOutputBackendCleanup(ticket.task, owner: owner),
                               file: file, line: line)
    let invocation = try XCTUnwrap(cleanup.suspendInvocation, file: file, line: line)
    XCTAssertEqual(invocation.suspendTicket, ticket, file: file, line: line)
    let backend = try XCTUnwrap(cleanup.backend as? OutputGraphPlaybackBackend,
                               file: file, line: line)
    return OutputGraphSuspension(backend: backend, invocation: invocation)
}

typealias OutputGraphFixture = OutputGraphTestFixture

struct OutputGraphTestFixture {
    let stable: StableOutputFixture
    let registry: ControlTaskRegistry
    let coordinator: OutputCleanupCoordinator
    let lifecycle: OutputLifecycleEpoch
    var lane: AudioSessionBlockingCallLane { stable.lane }
    init(allocator: PlaybackIdentityAllocator = .init(), registry suppliedRegistry: ControlTaskRegistry? = nil,
        clock: OutputTestClock = .init(100),
        backendObject: (any OwnedPlaybackResource)? = nil,
        backendFactory: ((PlaybackBackendIdentity) -> any OwnedPlaybackResource)? = nil,
        audioLane: AudioSessionBlockingCallLane? = nil) throws {
        stable = try StableOutputFixture(allocator: allocator, registry: suppliedRegistry, clock: clock,
            audioLane: audioLane)
        registry = stable.registry
        coordinator = .init(registry: registry)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: stable.stable, owner: nil))
        let claim = try XCTUnwrap(rebase.successorClaim)
        let factory = try XCTUnwrap(registry.claimOutputSuccessor(claim))
        XCTAssertTrue(registry.claimStart(factory))
        let identity = try XCTUnwrap(registry.outputResourceContextSnapshot()?.candidateBackendIdentity)
        let candidate = backendObject ?? backendFactory?(identity)
            ?? OutputGraphPlaybackBackend(identity: identity)
        XCTAssertTrue(try registry.completeOutputFactory(factory, candidate: candidate))
        XCTAssertEqual(try registry.retireOutputControlRecord(factory), .retired(followUp: nil))
        guard case .backend(_, let current, _, _, _) = registry.ownedResourceSnapshot()?.payload else {
            throw ControlTaskRegistry.Failure.invalidGroup
        }
        lifecycle = try XCTUnwrap(current)
    }
}

func capturedResetRoot(_ registry: ControlTaskRegistry) throws -> MediaServicesResetRootIdentity {
    var ingress: PendingResetIngress?
    registry.executor.sync {
        registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        ingress = registry.executor.safetyIngress.snapshot.system.latestResetIngress
    }
    let value = try XCTUnwrap(ingress)
    return .init(resetTicket: value.rootIdentity, mediaServicesEpoch: value.mediaServicesEpoch)
}

func userControlRequest(_ registry: ControlTaskRegistry, kind: OutputUserControlKind) throws -> OutputUserControlRequest {
    let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
    let snapshot = registry.executor.safetyIngress.snapshot
    return .init(kind: kind, sessionIdentity: context.sessionIdentity, expectedOwner: context.owner,
        contextNonce: context.contextNonce, interruptionEpoch: snapshot.interruptionEpoch,
        mediaServicesEpoch: snapshot.mediaServicesEpoch, resetPreRouteBinding: context.resetPreRouteBinding)
}

func forgedStableCommit(session: PlaybackSessionIdentity) -> StableRouteCommitIdentity {
    .init(epoch: 1, authority: .init(sessionIdentity: session, monitorLifecycle: 1,
        mediaServicesEpoch: 0, interruptionEpoch: 0, audioSessionConfigurationGeneration: 0,
        audioSessionActivationNonce: 1, audioAdmissionFenceRevision: 0, routeObservationRevision: 0,
        semanticIdentity: .init(ports: .builtIn, backend: .sampleBuffer,
            outputConfigurationIncarnation: .init(rawValue: 1), endpointTopologyToken: .init(rawValue: 1)),
        configurationTransitionIdentity: nil, postConfigurationStageIdentity: nil, systemOpenConfigurationGeneration: 0))
}

func rawOrdinaryRouteDeadlineArm(_ registry: ControlTaskRegistry) -> RouteUnavailableDeadlineArmTicket? {
    registry.debugOrdinaryRouteDeadlineArm
}

struct StableOutputFixture {
    let acquisition: AcquiringOutputFixture
    let stable: StableRouteCommitIdentity
    var registry: ControlTaskRegistry { acquisition.registry }
    var lane: AudioSessionBlockingCallLane { acquisition.lane }
    init(allocator: PlaybackIdentityAllocator = .init(), registry suppliedRegistry: ControlTaskRegistry? = nil,
        clock: OutputTestClock = .init(100), audioLane: AudioSessionBlockingCallLane? = nil,
        requestID: UUID = UUID()) throws {
        let ownerRegistry = suppliedRegistry ?? ControlTaskRegistry(allocator: allocator, clock: clock)
        acquisition = try AcquiringOutputFixture(registry: ownerRegistry, requestID: requestID,
            clock: clock, audioLane: audioLane)
        let registry = acquisition.registry
        let activation = try acquisition.configureAndActivate()
        let token = try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else { throw ControlTaskRegistry.Failure.invalidGroup }
        let observation = try XCTUnwrap(handoff.routeObservation)
        let sampler = try XCTUnwrap(handoff.sampler)
        let claim = try claimGraphRoute(registry, lane: acquisition.lane, observation: observation, source: sampler)
        XCTAssertEqual(try completeGraphRoute(registry, claim, snapshot: GraphRouteSnapshot.builtIn).disposition, .accepted)
        let timer = try XCTUnwrap(registry.armOutputRouteStability(observation: observation))
        acquisition.clock.set(timer.deadlineInstant)
        stable = try XCTUnwrap(registry.commitOutputRouteStability(timer))
        XCTAssertNil(registry.phase(of: activation), "组合activation完成已退休原票，稳定候选保留的是sampler原票")
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        XCTAssertTrue(registry.seal(context.reservation.workGroup))
        XCTAssertNotNil(try registry.renewOutputCycle(contextNonce: context.contextNonce))
    }
}

struct OwnedResourceFixture {
    let registry: ControlTaskRegistry
    let lane: AudioSessionBlockingCallLane
    let reservation: CleanupReservation
    let acquisition: ControlTaskTicket
    let lifetime: ResourceLifetimeObservation
    let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
    init(allocator: PlaybackIdentityAllocator = .shared) throws {
        registry = ControlTaskRegistry(allocator: allocator, clock: ManualPlaybackClock(100))
        lane = try bindGraphAudioSessionLane(registry)
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(identity: .init(sessionIdentity: session, nonce: 1),
            kind: .coldStart, originInstant: 0, cap: 40_000_000_000, accumulatedEffectiveTime: 0,
            runningSince: nil, freezeGeneration: 0))
        acquisition = try XCTUnwrap(registry.beginOutputAcquisition(session: session, parent: parent,
            resetRecoveryMandatorySuffix: 30_000_000_000))
        reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        lifetime = ResourceLifetimeObservation(registry: registry)
    }
    func completedAcquisition() throws -> ControlTaskTicket {
        let acquire = acquisition
        XCTAssertTrue(registry.claimStart(acquire))
        XCTAssertTrue(registry.completeWithOwnedResult(acquire, ownership: ownership(
            lease: ResourceLifetimeSpy(lifetime), monitor: ResourceLifetimeSpy(lifetime), acquisition: acquire)))
        return acquire
    }
    func ownership(lease: any OwnedPlaybackResource, monitor: any OwnedPlaybackResource,
                   acquisition: ControlTaskTicket) -> OutputResourceOwnership {
        .init(reservation: reservation.ticket, contextNonce: reservation.contextNonce,
            mediaServicesEpoch: 0, interruptionEpoch: 0, audioAdmissionFenceRevision: 0,
            payload: .lease(.init(leaseID: 1, object: lease,
                monitor: .init(sessionIdentity: session, lifecycle: 1, object: monitor),
                deactivation: .confirmedInactive(.reservation(.init(acquisitionTicket: acquisition,
                    sessionIdentity: session, leaseID: 1, contextNonce: reservation.contextNonce, ownershipNonce: 1))))))
    }
}

func quiescentResumeWaitingForOwner(issueProof: Bool = true, resume: Bool = true,
    allocator: PlaybackIdentityAllocator = .init()) throws -> (OutputGraphFixture, ControlTaskTicket) {
    let fixture = try OutputGraphFixture(allocator: allocator)
    let registry = fixture.registry
    let initial = try XCTUnwrap(registry.outputResourceContextSnapshot())
    registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
    _ = registry.outputResourceContextSnapshot()
    if let prepare = initial.sourceTask {
        XCTAssertEqual(try registry.retireOutputControlRecord(prepare), .retired(followUp: nil))
    }
    let owner = try XCTUnwrap(fixture.coordinator.begin(contextNonce: initial.contextNonce,
        reason: .recovery, at: fixture.stable.acquisition.clock.read(), teardown: false))
    let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
    let stopSuspension = try claimGraphSuspend(registry, stop)
    XCTAssertTrue(stopSuspension.complete(in: registry, preparedPreserved: false))
    let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: owner))
    XCTAssertTrue(registry.claimStart(retirement))
    XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
    registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: false))
    if resume { XCTAssertEqual(registry.performOutputUserControl(try userControlRequest(registry, kind: .resume)), .acceptedWaiting) }
    XCTAssertNil(registry.registeredOutputDrainProof())
    if issueProof {
        guard case .settled(_, let followUp) = registry.settleOutputInterruptionDrain(owner: owner) else {
            throw ControlTaskRegistry.Failure.invalidGroup
        }
        XCTAssertNil(followUp, "原记录尚未退休不能提前轮换新cycle")
    }
    XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
    XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
    let ownerTask = try XCTUnwrap(registry.outputCleanupOwnerTask(owner))
    XCTAssertTrue(registry.complete(ownerTask))
    return (fixture, ownerTask)
}
