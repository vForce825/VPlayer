// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFAudio
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

extension XCTestCase {
    /// 组件测试也使用生产owned record，测试退出明确join，不保留裸Task旁路。
    func bindOwnedRelayForTesting(_ relay: OwnedPlaybackEventDrain.Relay, identity: PlaybackRunIdentity) throws {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let session = PlaybackSessionIdentity(sessionID: identity.sessionID, requestID: identity.requestID)
        let parent = try registry.createGroup(resource: .context(session: session, nonce: 1))
        let group = try registry.createGroup(resource: .session(session), parent: parent)
        let ticket = try registry.enqueue(group: group, slot: .accounting, policy: .routeNeutral)
        let cleanup = try registry.enqueue(group: parent, slot: .cancel, policy: .safetyBypass)
        XCTAssertTrue(registry.claimStart(cleanup))
        switch relay {
        case .pipeline(let value): XCTAssertTrue(registry.bindEventRelay(value, to: ticket))
        case .audio(let value): XCTAssertTrue(registry.bindEventRelay(value, to: ticket))
        }
        addTeardownBlock {
            XCTAssertTrue(registry.seal(group))
            let joined = await registry.joinEventRelay(ticket, from: cleanup)
            XCTAssertTrue(joined)
            XCTAssertTrue(registry.retire(ticket))
            XCTAssertTrue(registry.complete(cleanup))
            XCTAssertTrue(registry.retire(cleanup))
            XCTAssertTrue(registry.releaseGroup(group))
            XCTAssertTrue(registry.seal(parent))
            XCTAssertTrue(registry.releaseGroup(parent))
        }
    }
}

/// Owns a single typed native event payload slot for direct ring/payload round-trip tests.
final class ControlNativePayloadSlot {
    let payload: UnsafeMutableRawPointer
    let tag: UnsafeMutablePointer<UInt16>

    init() {
        PlaybackPipelineEventStorage.validateLayout()
        payload = .allocate(
            byteCount: PlaybackPipelineEventStorage.payloadStride,
            alignment: PlaybackPipelineEventStorage.payloadAlignment
        )
        tag = .allocate(capacity: 1)
        tag.initialize(to: PlaybackPipelineEventStorage.emptyTag)
    }

    func initialize(_ event: PlaybackPipelineEvent) {
        PlaybackPipelineEventStorage.initialize(event, at: payload, tag: tag)
    }

    func move() -> PlaybackPipelineEvent {
        PlaybackPipelineEventStorage.move(at: payload, tag: tag)
    }

    func clear() {
        PlaybackPipelineEventStorage.destroy(at: payload, tag: tag)
    }

    deinit {
        clear()
        tag.deinitialize(count: 1)
        tag.deallocate()
        payload.deallocate()
    }
}

final class ControlWeakObjectProbe: @unchecked Sendable {
    weak var value: AnyObject?
    init(_ value: AnyObject) { self.value = value }
}

func controlWaitSemaphore(_ semaphore: DispatchSemaphore, timeout: DispatchTime) -> DispatchTimeoutResult {
    semaphore.wait(timeout: timeout)
}

struct ControlExplicitResumeFixture {
    let registry: ControlTaskRegistry
    let sdk: FakeAudioSessionSDK
    let owner: PlaybackAudioSessionOwner
    let lease: PlaybackAudioSessionLease

    init() throws {
        let clock = OutputTestClock(100)
        registry = ControlTaskRegistry(allocator: .init(), clock: clock)
        sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let lane = owner.debugBlockingCallLane
        let fixture = try OutputGraphFixture(registry: registry, clock: clock, audioLane: lane)
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let leaseID = try XCTUnwrap(context.sessionReceipts?.active?.leaseID)
        lease = .init(id: leaseID, generation: leaseID)
        owner.monitor.emit(.interruptionBegan)
        _ = registry.outputResourceContextSnapshot()
        if let source = context.sourceTask {
            XCTAssertEqual(try registry.retireOutputControlRecord(source), .retired(followUp: nil))
        }
        let transition = try XCTUnwrap(fixture.coordinator.begin(
            contextNonce: context.contextNonce,
            reason: .recovery,
            at: clock.read(),
            teardown: false
        ))
        let stop = try XCTUnwrap(registry.outputResourceContextSnapshot()?.suspend)
        let suspension = try claimGraphSuspend(registry, stop)
        XCTAssertTrue(suspension.complete(in: registry, preparedPreserved: false))
        let retirement = try XCTUnwrap(fixture.coordinator.advance(owner: transition))
        XCTAssertTrue(registry.claimStart(retirement))
        XCTAssertTrue(fixture.coordinator.completeRetirement(retirement, lifecycle: fixture.lifecycle))
        guard case .settled(_, nil) = registry.settleOutputInterruptionDrain(owner: transition) else {
            throw ControlTaskRegistry.Failure.invalidGroup
        }
        XCTAssertEqual(try registry.retireOutputControlRecord(stop.task), .retired(followUp: nil))
        XCTAssertEqual(try registry.retireOutputControlRecord(retirement), .retired(followUp: nil))
        let cleanup = try XCTUnwrap(registry.outputCleanupOwnerTask(transition))
        XCTAssertTrue(registry.complete(cleanup))
        XCTAssertEqual(try registry.retireOutputControlRecord(cleanup), .retired(followUp: nil))
        owner.monitor.emit(.interruptionEnded(shouldResume: false))
        XCTAssertNotNil(registry.registeredOutputDrainProof())
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
    }
}

actor ControlOperationGate {
    private var entered = false
    private var released = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var completionWaiter: CheckedContinuation<Void, Never>?

    func enter() async {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        guard !released else { return }
        await withCheckedContinuation { completionWaiter = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    var hasEntered: Bool { entered }

    func release() {
        released = true
        completionWaiter?.resume()
        completionWaiter = nil
    }
}

final class ControlOutputConcurrency: @unchecked Sendable {
    private let lock = NSLock()
    private var audible: [PlaybackBackendIdentity] = []
    private var peak = 0
    var maximum: Int { lock.withLock { peak } }
    var current: Int { lock.withLock { audible.count } }

    func activate(_ identity: PlaybackBackendIdentity) {
        lock.withLock {
            if !audible.contains(identity) { audible.append(identity) }
            peak = max(peak, audible.count)
        }
    }

    func suspend(_ identity: PlaybackBackendIdentity) {
        lock.withLock { audible.removeAll { $0 == identity } }
    }
}

final class ControlPreparedBackend: PlaybackBackend,
    SampleBufferQuiescenceIssuerInstalling, @unchecked Sendable {
    let identity: PlaybackBackendIdentity
    let presentation: PlaybackPresentation? = .sampleBuffer(PlaybackPresentationContext())
    private let prepareGate: ControlOperationGate?
    private let retirementGate: ControlOperationGate?
    private let activationGate: ControlOperationGate?
    private let activationCompletionGate: ControlOperationGate?
    private let suspensionGate: ControlOperationGate?
    private let prepareFailure: PlaybackCoreError?
    private let sink: @Sendable (PlaybackPipelineEvent) -> Void
    private let outputConcurrency: ControlOutputConcurrency
    private let lock = NSLock()
    private var activations = 0
    private var lastActivation: ActivationEpoch?
    private var suspensions: [OutputLifecycleEpoch] = []
    private var retirements: [OutputLifecycleEpoch] = []
    private var quiescenceIssuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer?
    private var physicalRate: Float = 0

    init(
        identity: PlaybackBackendIdentity,
        prepareGate: ControlOperationGate?,
        retirementGate: ControlOperationGate?,
        sink: @escaping @Sendable (PlaybackPipelineEvent) -> Void,
        outputConcurrency: ControlOutputConcurrency,
        activationGate: ControlOperationGate? = nil,
        activationCompletionGate: ControlOperationGate? = nil,
        suspensionGate: ControlOperationGate? = nil,
        prepareFailure: PlaybackCoreError? = nil
    ) {
        self.identity = identity
        self.prepareGate = prepareGate
        self.retirementGate = retirementGate
        self.sink = sink
        self.outputConcurrency = outputConcurrency
        self.activationGate = activationGate
        self.activationCompletionGate = activationCompletionGate
        self.suspensionGate = suspensionGate
        self.prepareFailure = prepareFailure
    }

    var activationCount: Int { lock.withLock { activations } }
    var activationEpoch: ActivationEpoch? { lock.withLock { lastActivation } }
    var suspensionEpochs: [OutputLifecycleEpoch] { lock.withLock { suspensions } }
    var retirementEpochs: [OutputLifecycleEpoch] { lock.withLock { retirements } }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        _ = invocation.ticket
        await prepareGate?.enter()
        if let prepareFailure { throw prepareFailure }
    }

    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        _ = invocation.ticket
        await prepareGate?.enter()
    }

    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        await activationGate?.enter()
        let accepted = invocation.performPositiveRateSideEffect {
            outputConcurrency.activate(identity)
            lock.withLock {
                activations += 1
                lastActivation = invocation.activation
                physicalRate = 1
            }
        }
        if accepted { await activationCompletionGate?.enter() }
    }

    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async -> BackendSuspendResult {
        await suspensionGate?.enter()
        outputConcurrency.suspend(identity)
        lock.withLock {
            suspensions.append(invocation.lifecycle)
            physicalRate = 0
        }
        guard let proof = lock.withLock({
            quiescenceIssuer?.issue(
                backendIdentity: identity,
                invocation: invocation,
                observedRate: physicalRate,
                preparedPreserved: true
            )
        }) else { return .requiresRetirement }
        return .quiescent(proof)
    }

    func installSampleBufferQuiescenceIssuer(
        _ issuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer
    ) {
        lock.withLock { quiescenceIssuer = issuer }
    }

    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        lock.withLock { retirements.append(epoch) }
        await retirementGate?.enter()
        return .confirmedLocalOutputStopped
    }

    func emit(_ event: PlaybackPipelineEvent) { sink(event) }
}

final class ControlPreparedFactory: PlaybackBackendFactory, @unchecked Sendable {
    private let factoryGate: ControlOperationGate?
    private let activationGate: ControlOperationGate?
    private let activationCompletionGate: ControlOperationGate?
    private let suspensionGate: ControlOperationGate?
    private let firstPrepareFailure: PlaybackCoreError?
    private let prepareGate: ControlOperationGate?
    private let retirementGate: ControlOperationGate?
    private let lock = NSLock()
    private var created: [ControlPreparedBackend] = []
    let outputConcurrency = ControlOutputConcurrency()

    init(
        prepareGate: ControlOperationGate? = nil,
        retirementGate: ControlOperationGate? = nil,
        factoryGate: ControlOperationGate? = nil,
        activationGate: ControlOperationGate? = nil,
        activationCompletionGate: ControlOperationGate? = nil,
        suspensionGate: ControlOperationGate? = nil,
        firstPrepareFailure: PlaybackCoreError? = nil
    ) {
        self.prepareGate = prepareGate
        self.retirementGate = retirementGate
        self.factoryGate = factoryGate
        self.activationGate = activationGate
        self.activationCompletionGate = activationCompletionGate
        self.suspensionGate = suspensionGate
        self.firstPrepareFailure = firstPrepareFailure
    }

    var backends: [ControlPreparedBackend] { lock.withLock { created } }

    func releaseAllBackends() {
        lock.withLock { created.removeAll(keepingCapacity: false) }
    }

    func makeBackend(
        kind: PlaybackBackendKind,
        identity: PlaybackBackendIdentity,
        tuning: PlaybackTuning,
        channelID: String,
        url: URL,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void
    ) async throws -> any PlaybackBackend {
        await factoryGate?.enter()
        let backend = ControlPreparedBackend(
            identity: identity,
            prepareGate: prepareGate,
            retirementGate: retirementGate,
            sink: eventSink,
            outputConcurrency: outputConcurrency,
            activationGate: activationGate,
            activationCompletionGate: activationCompletionGate,
            suspensionGate: suspensionGate,
            prepareFailure: lock.withLock { created.isEmpty ? firstPrepareFailure : nil }
        )
        lock.withLock { created.append(backend) }
        return backend
    }
}

final class ControlSDKGate: PlaybackAudioSessionSDK, @unchecked Sendable {
    let base = FakeAudioSessionSDK(initialPorts: .hdmi)
    let categoryOrdinal: Int
    let entered: @Sendable () -> Void
    let gate = DispatchSemaphore(value: 0)

    init(categoryOrdinal: Int, entered: @escaping @Sendable () -> Void) {
        self.categoryOrdinal = categoryOrdinal
        self.entered = entered
    }

    func setPlaybackCategory(policy: AudioSessionActualPolicy) throws {
        try base.setPlaybackCategory(policy: policy)
        if base.lock.withLock({ base.categoryCallCount == categoryOrdinal }) { entered(); gate.wait() }
    }
    func setSupportsMultichannelContent() throws { try base.setSupportsMultichannelContent() }
    func activate() async throws -> Bool { try await base.activate() }
    func deactivate() async throws -> Bool { try await base.deactivate() }
    func currentRoute() -> any AudioSessionRouteSnapshot { base.currentRoute() }
    func fillRandomBytes(_ bytes: UnsafeMutableRawBufferPointer) -> Bool { base.fillRandomBytes(bytes) }
}

final class ControlBeforeBindingOwner: PlaybackAudioSessionOwner, @unchecked Sendable {
    let history = PlaybackStreamRecorder<PlaybackAudioSessionEventEnvelope>()

    override func startAcquisition(
        _ ticket: ControlTaskTicket,
        receiver: any PlaybackAudioSessionCompletionReceiving
    ) throws -> Bool {
        let started = try super.startAcquisition(ticket, receiver: receiver)
        if started, let envelope = monitor.emit(.interruptionEnded(shouldResume: true)) {
            history.append(envelope)
        }
        return started
    }
}

final class ControlRouteGetterGateSDK: PlaybackAudioSessionSDK, @unchecked Sendable {
    private let base = FakeAudioSessionSDK(initialPorts: .hdmi)
    private let lock = NSLock()
    private let firstRouteEntered: @Sendable () -> Void
    private let gate = DispatchSemaphore(value: 0)
    private var routeCalls = 0

    init(firstRouteEntered: @escaping @Sendable () -> Void) {
        self.firstRouteEntered = firstRouteEntered
    }

    var routeCallCount: Int { lock.withLock { routeCalls } }
    func releaseFirstRoute() { gate.signal() }
    func setPlaybackCategory(policy: AudioSessionActualPolicy) throws { try base.setPlaybackCategory(policy: policy) }
    func setSupportsMultichannelContent() throws { try base.setSupportsMultichannelContent() }
    func activate() async throws -> Bool { try await base.activate() }
    func deactivate() async throws -> Bool { try await base.deactivate() }
    func currentRoute() -> any AudioSessionRouteSnapshot {
        let ordinal = lock.withLock { routeCalls += 1; return routeCalls }
        if ordinal == 1 {
            firstRouteEntered()
            gate.wait()
        }
        return base.currentRoute()
    }
    func fillRandomBytes(_ bytes: UnsafeMutableRawBufferPointer) -> Bool { base.fillRandomBytes(bytes) }
}

struct ControlRuntimeFixture {
    let registry: ControlTaskRegistry
    let owner: PlaybackAudioSessionOwner
    let controller: PlaybackController
    let factory: ControlPreparedFactory
    let sdk: FakeAudioSessionSDK

    init(
        factory: ControlPreparedFactory = .init(),
        allocator: PlaybackIdentityAllocator = .init(),
        clock: any PlaybackMonotonicClock = DispatchPlaybackMonotonicClock(),
        notificationCenter: NotificationCenter = .default
    ) throws {
        registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let service = PlaybackAudioRouteService(
            registry: registry,
            owner: owner,
            notificationCenter: notificationCenter
        )
        controller = PlaybackController(
            registry: registry,
            audioSessionOwner: owner,
            routeService: service,
            backendFactory: factory
        )
        self.factory = factory
    }

    func request() -> PlaybackRequest {
        .init(
            sourceProfileID: UUID(),
            channelID: "runtime",
            streamURL: URL(string: "http://localhost/runtime.m3u8")!,
            title: "唯一所有权测试"
        )
    }
}

final class ControlCompletionObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    var value: Bool { lock.withLock { completed } }
    func complete() { lock.withLock { completed = true } }
}

final class ControlWeakRuntime {
    weak var controller: PlaybackController?
    weak var registry: ControlTaskRegistry?
    weak var runner: OwnedPlaybackCleanupTask?
}

final class ControlOrphanCleanupReceiver: PlaybackOwnedCleanupReceiving, Sendable {
    let controller: PlaybackController
    let gate: ControlOperationGate

    init(controller: PlaybackController, gate: ControlOperationGate) {
        self.controller = controller
        self.gate = gate
    }

    func performOwnedTerminalCleanup(
        owner: OutputTransitionOwnerTicket,
        task: ControlTaskTicket,
        terminalState: PlaybackState
    ) async {
        await controller.performOwnedTerminalCleanup(owner: owner, task: task, terminalState: terminalState)
        await gate.enter()
    }
}

func controlOwnedRecords(_ registry: ControlTaskRegistry) -> [OwnedPostIngressControlCommand] {
    registry.debugActiveCommandRecords
}

func controlOwnedRecordHasActiveTask(_ record: OwnedPostIngressControlCommand) -> Bool {
    switch record.payload {
    case .backendOperation(let op): return op.task != nil
    case .eventDrain(let drain): return drain.task != nil
    case .controllerCleanup(let cleanup): return cleanup.task != nil
    default: return false
    }
}

func controlCleanupBoundaryDiagnostic(_ registry: ControlTaskRegistry) -> String {
    registry.executor.sync {
        let context = registry.outputResourceContextSnapshot()
        let reservation = registry.cleanupReservationSnapshot()
        let safety = registry.executor.safetyIngress.snapshot
        let permit = registry.debugAudioSessionPermitInfo
        let admissionSession: UInt64?
        if case .coldStart(let admission) = registry.playbackRequestAdmissionSnapshot() {
            admissionSession = admission.identity.sessionIdentity.sessionID
        } else {
            admissionSession = nil
        }
        let state: String
        switch registry.playbackStateSnapshot() {
        case .failed: state = "failed"
        case .stopped: state = "stopped"
        default: state = "nonterminal"
        }
        let records = controlOwnedRecords(registry).map { record -> String in
            let payload: String
            switch record.payload {
            case .controllerCleanup(let runner):
                payload = "cleanup(owner=\(runner.owner.identity.nonce)/\(runner.owner.reason)," +
                    "task=\(runner.task != nil),join=\(runner.joinRequested)," +
                    "terminal=\(runner.terminalRequested),returned=\(runner.recoveryReturnCommitted))"
            case .eventDrain(let runner):
                payload = "drain(task=\(runner.task != nil),join=\(runner.joining))"
            case .backendOperation:
                payload = "backendOperation"
            case .audio(_, _, let result):
                payload = "audio(result=\(result != nil))"
            case .deactivation(_, let result):
                payload = "deactivation(result=\(result != nil))"
            case .resource:
                payload = "resource"
            case .factoryResult:
                payload = "factoryResult"
            case nil:
                payload = "none"
            }
            return "\(record.controlTaskTicket.nonce):\(record.slot):\(record.phase):\(payload):" +
                "claimed=\(record.resultClaimed),invalid=\(record.resultInvalidated)," +
                "transferred=\(record.activationResponsibilityTransferred)"
        }.joined(separator: ";")
        return "state=\(state),admission=\(String(describing: admissionSession))," +
            "session=\(String(describing: context?.sessionIdentity.sessionID))," +
            "reservation=\(String(describing: reservation?.ticket.nonce)),terminal=\(reservation?.terminal == true)," +
            "phase=\(String(describing: context?.phase)),owner=\(String(describing: context?.owner?.identity.nonce))/\(String(describing: context?.owner?.reason))," +
            "source=\(String(describing: context?.sourceTask?.nonce)),poisoned=\(context?.poisoned == true)," +
            "monitorStopped=\(context?.monitorStopped == true),delivery=\(context?.delivery != nil)," +
            "owned=\(registry.ownedResourceSnapshot() != nil),callbackDepth=\(safety.callbackDepth)," +
            "safetyFailure=\(String(describing: safety.failure)),permit=\(String(describing: permit?.recordNonce))/\(String(describing: permit?.operation))," +
            "records=[\(records)]"
    }
}
