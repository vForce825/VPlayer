// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFAudio
import AVFoundation
import Dispatch
import Foundation
import XCTest
@testable import VPlayerPlayback

/// Drains one round-trip through the serial `ControlTaskRegistry` executor without sleeping.
func controlExecutorFence(_ registry: ControlTaskRegistry) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        registry.executor.submit { continuation.resume() }
    }
}

/// Deterministically waits for a control-plane condition without using `Task.sleep`.
/// Each iteration yields the cooperative executor and optionally drains the audio blocking lane
/// and serial control executor so enqueued work progresses immediately.
func waitForControlCondition(
    isolation: isolated (any Actor)? = #isolation,
    timeout: Duration = .seconds(3),
    registry: ControlTaskRegistry? = nil,
    owner: PlaybackAudioSessionOwner? = nil,
    _ condition: () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        if let owner {
            await owner.debugBlockingCallLane.debugDrainSyncQueue()
        }
        if let registry {
            await controlExecutorFence(registry)
        }
        await Task.yield()
    }
    return await condition()
}

/// Asserts that a control-plane condition becomes true within a bounded timeout without `Task.sleep`.
func requireControlCondition(
    _ message: @autoclosure () -> String,
    isolation: isolated (any Actor)? = #isolation,
    timeout: Duration = .seconds(3),
    registry: ControlTaskRegistry? = nil,
    owner: PlaybackAudioSessionOwner? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () async -> Bool
) async {
    let satisfied = await waitForControlCondition(
        isolation: isolation,
        timeout: timeout,
        registry: registry,
        owner: owner,
        condition
    )
    if !satisfied {
        XCTFail(message(), file: file, line: line)
    }
}

/// Drives deterministic `PlaybackRecoveryCoordinator` timeout waits on a `ManualPlaybackClock`
/// with zero real-time `Task.sleep` and full Swift task cancellation support.
final class ManualClockTimeoutDriver: @unchecked Sendable {
    private struct PendingWait {
        let id: UInt64
        let deadline: UInt64
        let continuation: CheckedContinuation<Void, any Error>
    }

    let clock: ManualPlaybackClock
    private let lock = NSLock()
    private var nextID: UInt64 = 0
    private var pending: [PendingWait] = []
    private var recordedDurations: [UInt64] = []
    private var cancelledCountStorage = 0
    private var arrivalWaiters: [(targetCount: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(clock: ManualPlaybackClock = ManualPlaybackClock(nowNanoseconds: 1_000)) {
        self.clock = clock
    }

    func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        let id: UInt64 = lock.withLock {
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let (immediateCancel, immediateFire, arrivals) = lock.withLock {
                    () -> (Bool, Bool, [CheckedContinuation<Void, Never>]) in
                    recordedDurations.append(nanoseconds)
                    let count = recordedDurations.count
                    var ready: [CheckedContinuation<Void, Never>] = []
                    arrivalWaiters.removeAll { waiter in
                        if count >= waiter.targetCount {
                            ready.append(waiter.continuation)
                            return true
                        }
                        return false
                    }
                    if Task.isCancelled {
                        cancelledCountStorage += 1
                        return (true, false, ready)
                    }
                    if nanoseconds == 0 {
                        return (false, true, ready)
                    }
                    let deadline = clock.nowNanoseconds &+ nanoseconds
                    pending.append(PendingWait(id: id, deadline: deadline, continuation: continuation))
                    return (false, false, ready)
                }
                for arrival in arrivals { arrival.resume() }
                if immediateCancel {
                    continuation.resume(throwing: CancellationError())
                } else if immediateFire {
                    continuation.resume()
                }
            }
        } onCancel: {
            let canceled = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
                cancelledCountStorage += 1
                return pending.remove(at: index).continuation
            }
            canceled?.resume(throwing: CancellationError())
        }
    }

    func waitForWaiterCount(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if recordedDurations.count >= count { return true }
                arrivalWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func advance(nanoseconds: UInt64) {
        clock.advance(nanoseconds: nanoseconds)
        let now = clock.nowNanoseconds
        let fired = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            var due: [CheckedContinuation<Void, any Error>] = []
            pending.removeAll { item in
                if item.deadline <= now {
                    due.append(item.continuation)
                    return true
                }
                return false
            }
            return due
        }
        for continuation in fired { continuation.resume() }
    }

    var durations: [UInt64] { lock.withLock { recordedDurations } }
    var pendingCount: Int { lock.withLock { pending.count } }
    var cancelledCount: Int { lock.withLock { cancelledCountStorage } }
}

/// Shared controller fixture used by playback control and full-screen view-model tests.
final class PlaybackControllerTestFixture: @unchecked Sendable {
    let registry: ControlTaskRegistry
    let sdk: FakeAudioSessionSDK
    let owner: PlaybackAudioSessionOwner
    let factory: HarnessBackendFactory
    let controller: PlaybackController
    let request: PlaybackRequest

    init(allocator: PlaybackIdentityAllocator = PlaybackIdentityAllocator()) throws {
        registry = ControlTaskRegistry(allocator: allocator)
        sdk = FakeAudioSessionSDK(initialPorts: [.hdmi])
        owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        factory = HarnessBackendFactory()
        let routeService = PlaybackAudioRouteService(registry: registry, owner: owner)
        controller = PlaybackController(
            registry: registry,
            audioSessionOwner: owner,
            routeService: routeService,
            backendFactory: factory
        )
        request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "controller-review",
            streamURL: URL(string: "http://localhost/controller-review.ts")!,
            title: "Controller Review"
        )
    }

    func start() async {
        await controller.play(request)
    }

    func presentationProbe() async throws -> PresentationStreamProbe {
        let stream = try await controller.presentations()
        return PresentationStreamProbe(stream: stream)
    }
}

final class PresentationStreamProbe: @unchecked Sendable {
    struct Snapshot {
        let replacements: [PlaybackPresentationReplacement]
        let reachedEOF: Bool
    }

    private let lock = NSLock()
    private var replacements: [PlaybackPresentationReplacement] = []
    private var reachedEOF = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var task: Task<Void, Never>?

    init(stream: AsyncStream<PlaybackPresentationReplacement>) {
        task = Task { [weak self] in
            for await replacement in stream {
                guard let self else { break }
                let toResume = self.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    self.replacements.append(replacement)
                    defer { self.waiters.removeAll(keepingCapacity: true) }
                    return self.waiters
                }
                for waiter in toResume { waiter.resume() }
            }
            guard let self else { return }
            let toResume = self.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                self.reachedEOF = true
                defer { self.waiters.removeAll(keepingCapacity: false) }
                return self.waiters
            }
            for waiter in toResume { waiter.resume() }
        }
    }

    var snapshot: Snapshot {
        lock.withLock { Snapshot(replacements: replacements, reachedEOF: reachedEOF) }
    }

    func waitUntil(
        timeout: Duration = .seconds(3),
        _ predicate: @escaping @Sendable (Snapshot) -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate(snapshot) { return true }
            let remaining = deadline - ContinuousClock.now
            if remaining <= .zero { break }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadySatisfied = lock.withLock { () -> Bool in
                    let current = Snapshot(replacements: replacements, reachedEOF: reachedEOF)
                    if predicate(current) { return true }
                    waiters.append(continuation)
                    return false
                }
                if alreadySatisfied { continuation.resume() }
            }
        }
        return predicate(snapshot)
    }

    func cancel() {
        task?.cancel()
        task = nil
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiters.removeAll(keepingCapacity: false) }
            return waiters
        }
        for waiter in toResume { waiter.resume() }
    }
}

final class ControllerRecoveryFixture: @unchecked Sendable {
    let owner: RecordingPlaybackAudioSessionOwner
    let outputConcurrency = PipelineOutputConcurrency()
    let first: FakeControllerPipeline
    let successor: FakeControllerPipeline
    let factory: FakeControllerPipelineFactory
    let controller: PlaybackController
    let request: PlaybackRequest

    init(channelID: String, owner: RecordingPlaybackAudioSessionOwner) {
        self.owner = owner
        first = FakeControllerPipeline(outputConcurrency: outputConcurrency)
        successor = FakeControllerPipeline(outputConcurrency: outputConcurrency)
        factory = FakeControllerPipelineFactory([first, successor])
        controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: channelID,
            streamURL: URL(string: "https://example.invalid/stream")!,
            title: channelID
        )
    }
}

final class RecordingPlaybackAudioSessionOwner: PlaybackAudioSessionOwner, @unchecked Sendable {
    enum Event: Equatable {
        case acquire(PlaybackAudioSessionLease)
        case requestResume(PlaybackAudioSessionLease)
    }

    private let lock = NSLock()
    private var _events: [Event] = []
    private var _acquiredLeases: [PlaybackAudioSessionLease] = []
    private var _acquisitions: [ControlTaskTicket] = []
    private var _predecessorRegistrationReleasedAtAcquisition: [Bool] = []
    let sdk: FakeAudioSessionSDK
    private let explicitResumeFails: Bool
    private let deferFirstExplicitResume: Bool
    private let failAdditionalExplicitResume: Bool
    private let resumeGate = DispatchSemaphore(value: 0)
    private var resumeRequests = 0

    var events: [Event] { lock.withLock { _events } }
    var acquiredLeases: [PlaybackAudioSessionLease] { lock.withLock { _acquiredLeases } }
    var acquisitions: [ControlTaskTicket] { lock.withLock { _acquisitions } }
    var predecessorRegistrationReleasedAtAcquisition: [Bool] {
        lock.withLock { _predecessorRegistrationReleasedAtAcquisition }
    }

    init(
        interruptedAtAcquisition: Bool = false,
        explicitResumeFails: Bool = false,
        deferFirstExplicitResume: Bool = false,
        failAdditionalExplicitResume: Bool = false
    ) {
        self.explicitResumeFails = explicitResumeFails
        self.deferFirstExplicitResume = deferFirstExplicitResume
        self.failAdditionalExplicitResume = failAdditionalExplicitResume
        let reg = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        sdk = FakeAudioSessionSDK(initialPorts: [.hdmi])
        try! super.init(registry: reg, sdk: sdk, monitor: nil)
        if interruptedAtAcquisition { monitor.emit(.interruptionBegan) }
    }

    override func startAcquisition(
        _ ticket: ControlTaskTicket,
        receiver: any PlaybackAudioSessionCompletionReceiving
    ) throws -> Bool {
        let previous = lock.withLock { _acquisitions.last }
        let previousReleased = previous.map { registration(for: $0) == nil } ?? true
        let started = try super.startAcquisition(ticket, receiver: receiver)
        if let registration = registration(for: ticket) {
            let id = registration.identity.leaseID
            let lease = PlaybackAudioSessionLease(
                id: id,
                generation: id,
                isInterruptedAtAcquisition: registry.executor.safetyIngress.snapshot.interruptionState == .began
            )
            lock.withLock {
                _acquiredLeases.append(lease)
                _acquisitions.append(ticket)
                _predecessorRegistrationReleasedAtAcquisition.append(previousReleased)
                _events.append(.acquire(lease))
            }
        }
        return started
    }

    @discardableResult
    override func requestResume(
        for lease: PlaybackAudioSessionLease,
        expectedEpoch: AudioSessionLifecycleEpoch? = nil
    ) -> Bool {
        let count = lock.withLock { () -> Int in
            resumeRequests += 1
            _events.append(.requestResume(lease))
            return resumeRequests
        }
        let gate = resumeGate
        sdk.lock.withLock {
            sdk.shouldFailActivate = explicitResumeFails || (failAdditionalExplicitResume && count > 1)
            if deferFirstExplicitResume && count == 1 { sdk.onActivate = { gate.wait() } }
            else { sdk.onActivate = nil }
        }
        return super.requestResume(for: lease, expectedEpoch: expectedEpoch)
    }

    func completeDeferredExplicitResume() { resumeGate.signal() }

    func emitEvenIfReleased(_ event: PlaybackAudioSessionEvent, for lease: PlaybackAudioSessionLease) {
        guard acquiredLeases.last == lease else { return }
        monitor.emit(event)
    }
}

actor PlaybackRunEventRecorder {
    private var currentIdentity: PlaybackRunIdentity
    private let gate: ManualControllerAsyncGate?
    private(set) var events: [PlaybackPipelineEvent] = []
    private(set) var completedReceiveCount = 0

    init(
        currentIdentity: PlaybackRunIdentity,
        gate: ManualControllerAsyncGate? = nil
    ) {
        self.currentIdentity = currentIdentity
        self.gate = gate
    }

    func setCurrentIdentity(_ identity: PlaybackRunIdentity) {
        currentIdentity = identity
    }

    func receive(identity: PlaybackRunIdentity, event: PlaybackPipelineEvent) async {
        await gate?.wait()
        if currentIdentity == identity { events.append(event) }
        completedReceiveCount += 1
    }
}

actor AudioSessionRelayStateRecorder {
    private let gate: ManualControllerAsyncGate
    private(set) var events: [PlaybackAudioSessionEvent] = []
    private(set) var receiveCount = 0
    private(set) var isSystemPaused = true

    init(gate: ManualControllerAsyncGate) {
        self.gate = gate
    }

    var snapshot: (
        events: [PlaybackAudioSessionEvent],
        receiveCount: Int,
        isSystemPaused: Bool
    ) {
        (events, receiveCount, isSystemPaused)
    }

    func receive(
        identity _: PlaybackRunIdentity,
        lease _: PlaybackAudioSessionLease,
        event: PlaybackAudioSessionEvent
    ) async {
        receiveCount += 1
        if receiveCount == 1 { await gate.wait() }
        events.append(event)
        switch event {
        case .interruptionBegan:
            isSystemPaused = true
        case .interruptionEnded(shouldResume: true):
            isSystemPaused = false
        case .interruptionEnded(shouldResume: false),
             .mediaServicesWereReset,
             .recoveryFailed:
            break
        case .explicitResumeSucceeded, .resetConfigurationSucceeded:
            isSystemPaused = false
        }
    }
}

final class ManualControllerAsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    var waiterCount: Int { lock.withLock { continuations.count } }

    func wait() async {
        let shouldWait = lock.withLock { !isOpen }
        guard shouldWait else { return }
        await withCheckedContinuation { continuation in
            let shouldResume = lock.withLock { () -> Bool in
                guard !isOpen else { return true }
                continuations.append(continuation)
                return false
            }
            if shouldResume { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { continuations.removeAll(keepingCapacity: false) }
            return continuations
        }
        for continuation in pending { continuation.resume() }
    }
}

final class RecoveryTrackingPlaybackBackend: PlaybackBackend, SampleBufferQuiescenceIssuerInstalling, @unchecked Sendable {
    let identity: PlaybackBackendIdentity
    let kind: PlaybackBackendKind
    weak var harness: PlaybackRecoveryTestHarness?

    private let lock = NSLock()
    private var isAudible = false
    private var isSuspended = false
    private var isRetired = false
    private var quiescenceIssuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer?
    private(set) var prepareCalls = 0
    private(set) var reprepareCalls = 0
    private(set) var activationCalls = 0
    private(set) var suspendCalls = 0
    private(set) var retireCalls = 0

    var isSuspendedSnapshot: Bool { lock.withLock { isSuspended } }
    var isRetiredSnapshot: Bool { lock.withLock { isRetired } }
    var suspendCallCount: Int { lock.withLock { suspendCalls } }
    var activationCallCount: Int { lock.withLock { activationCalls } }
    var prepareCallCount: Int { lock.withLock { prepareCalls } }
    var reprepareCallCount: Int { lock.withLock { reprepareCalls } }

    var presentation: PlaybackPresentation? {
        switch kind {
        case .sampleBuffer:
            return .sampleBuffer(PlaybackPresentationContext())
        case .hlsAVPlayer:
            return .avPlayer(AVPlayerPresentationContext(player: AVPlayer()))
        }
    }

    init(
        identity: PlaybackBackendIdentity,
        kind: PlaybackBackendKind,
        harness: PlaybackRecoveryTestHarness?
    ) {
        self.identity = identity
        self.kind = kind
        self.harness = harness
    }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        _ = invocation.ticket
        lock.withLock { prepareCalls += 1 }
    }

    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        _ = invocation.ticket
        lock.withLock { reprepareCalls += 1 }
    }

    private func markAudible() -> Bool {
        lock.withLock {
            guard !isAudible else { return false }
            isAudible = true
            return true
        }
    }

    private func markInaudible() -> Bool {
        lock.withLock {
            guard isAudible else { return false }
            isAudible = false
            return true
        }
    }

    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        lock.withLock { activationCalls += 1; isSuspended = false }
        _ = invocation.performPositiveRateSideEffect {
            if markAudible() {
                harness?.incrementAudibleCount()
            }
        }
    }

    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async -> BackendSuspendResult {
        lock.withLock { suspendCalls += 1; isSuspended = true }
        if markInaudible() {
            harness?.decrementAudibleCount()
        }
        guard let proof = lock.withLock({
            quiescenceIssuer?.issue(
                backendIdentity: identity,
                invocation: invocation,
                observedRate: isAudible ? 1 : 0,
                preparedPreserved: true
            )
        }) else {
            return .requiresRetirement
        }
        return .quiescent(proof)
    }

    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        lock.withLock { retireCalls += 1; isRetired = true; isSuspended = false }
        if markInaudible() {
            harness?.decrementAudibleCount()
        }
        return .confirmedLocalOutputStopped
    }

    func installSampleBufferQuiescenceIssuer(
        _ issuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer
    ) {
        lock.withLock { quiescenceIssuer = issuer }
    }
}

final class RecoveryTrackingBackendFactory: PlaybackBackendFactory, @unchecked Sendable {
    weak var harness: PlaybackRecoveryTestHarness?
    private let lock = NSLock()
    private var _createdBackends: [RecoveryTrackingPlaybackBackend] = []

    init(harness: PlaybackRecoveryTestHarness? = nil) {
        self.harness = harness
    }

    var createdBackends: [RecoveryTrackingPlaybackBackend] {
        lock.withLock { _createdBackends }
    }

    func makeBackend(
        kind: PlaybackBackendKind,
        identity: PlaybackBackendIdentity,
        tuning: PlaybackTuning,
        channelID: String,
        url: URL,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void
    ) async throws -> any PlaybackBackend {
        let backend = RecoveryTrackingPlaybackBackend(identity: identity, kind: kind, harness: harness)
        lock.withLock { _createdBackends.append(backend) }
        harness?.recordBackendCreation(kind: kind, backend: backend)
        return backend
    }
}

/// Deterministic recovery & route-handoff harness driven by `ManualPlaybackClock` and
/// `ManualClockTimeoutDriver` with zero `Task.sleep`.
final class PlaybackRecoveryTestHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var _backendHistory: [PlaybackBackendKind] = []
    private var _currentAudibleOutputs: Int = 0
    private var _maximumPotentiallyAudibleOutputs: Int = 0
    private var _backends: [RecoveryTrackingPlaybackBackend] = []

    let allocator: PlaybackIdentityAllocator
    let clock: ManualPlaybackClock
    let timeoutDriver: ManualClockTimeoutDriver
    let registry: ControlTaskRegistry
    let sdk: FakeAudioSessionSDK
    let owner: PlaybackAudioSessionOwner
    let routeService: PlaybackAudioRouteService
    let factory: RecoveryTrackingBackendFactory
    let controller: PlaybackController

    init(actualPolicy: AudioSessionActualPolicy = .longFormAudio) {
        let allocator = PlaybackIdentityAllocator()
        let clock = ManualPlaybackClock(100)
        let timeoutDriver = ManualClockTimeoutDriver(clock: clock)
        let registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        let sdk = FakeAudioSessionSDK(initialPorts: .hdmi)
        if actualPolicy == .default {
            sdk.failLongFormCategory = true
        }
        let owner = try! PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let routeService = PlaybackAudioRouteService(registry: registry, owner: owner)
        let factory = RecoveryTrackingBackendFactory()
        let controller = PlaybackController(
            registry: registry,
            audioSessionOwner: owner,
            routeService: routeService,
            backendFactory: factory,
            allocator: allocator
        )

        self.allocator = allocator
        self.clock = clock
        self.timeoutDriver = timeoutDriver
        self.registry = registry
        self.sdk = sdk
        self.owner = owner
        self.routeService = routeService
        self.factory = factory
        self.controller = controller
        factory.harness = self
    }

    var backendHistory: [PlaybackBackendKind] { lock.withLock { _backendHistory } }
    var createdBackends: [RecoveryTrackingPlaybackBackend] { factory.createdBackends }
    var currentState: PlaybackState { registry.playbackStateSnapshot() }
    private(set) var currentRequest: PlaybackRequest?
    var maximumPotentiallyAudibleOutputs: Int { lock.withLock { _maximumPotentiallyAudibleOutputs } }
    var categoryCallCount: Int { sdk.lock.withLock { sdk.categoryCallCount } }
    var routeOnlyDeactivateCount: Int { sdk.lock.withLock { sdk.deactivateCallCount } }

    fileprivate func recordBackendCreation(kind: PlaybackBackendKind, backend: RecoveryTrackingPlaybackBackend) {
        lock.withLock {
            _backendHistory.append(kind)
            _backends.append(backend)
        }
    }

    fileprivate func incrementAudibleCount() {
        lock.withLock {
            _currentAudibleOutputs += 1
            if _currentAudibleOutputs > _maximumPotentiallyAudibleOutputs {
                _maximumPotentiallyAudibleOutputs = _currentAudibleOutputs
            }
        }
    }

    fileprivate func decrementAudibleCount() {
        lock.withLock {
            _currentAudibleOutputs = max(0, _currentAudibleOutputs - 1)
        }
    }

    func playThroughHDMI(url: URL = URL(string: "http://localhost/hdmi-stream.m3u8")!) async {
        let recoveryCoordinator = await controller.recoveryCoordinator
        recoveryCoordinator.setDebugRouteUnavailableWaiter { [timeoutDriver] nanoseconds in
            try await timeoutDriver.sleep(nanoseconds: nanoseconds)
        }
        sdk.lock.withLock { sdk.initialPorts = .hdmi }
        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "hdmi-channel",
            streamURL: url,
            title: "HDMI Test Stream"
        )
        self.currentRequest = request
        let playFinished = PlaybackStreamRecorder<Bool>()
        let playTask = Task {
            await controller.play(request)
            playFinished.append(true)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while playFinished.snapshot.isEmpty, ContinuousClock.now < deadline {
            await owner.debugBlockingCallLane.debugDrainSyncQueue()
            await controlExecutorFence(registry)
            if registry.debugHasArmedRouteStabilityCandidate {
                clock.advance(nanoseconds: 125_000_000)
                await controlExecutorFence(registry)
            } else {
                await Task.yield()
            }
        }
        await playTask.value
        await drainExecutor()
    }

    func switchToAirPlay() async {
        await switchRoute(to: .airPlay)
    }

    func switchToHDMI() async {
        await switchRoute(to: .hdmi)
    }

    func switchToBluetooth() async {
        await switchRoute(to: .bluetooth)
    }

    func switchToEmptyRoute() async {
        let recoveryCoordinator = await controller.recoveryCoordinator
        let beforeRouteCalls = sdk.lock.withLock { sdk.routeCallCount }
        let beforeWaiters = timeoutDriver.durations.count
        sdk.lock.withLock { sdk.initialPorts = [] }
        routeService.resample(reason: .routeConfigurationChange)
        _ = await waitForControlCondition(registry: registry, owner: owner) { [sdk, registry, recoveryCoordinator, timeoutDriver] in
            let sampled = sdk.lock.withLock { sdk.routeCallCount } > beforeRouteCalls
            guard sampled else { return false }
            let isPaused = registry.executor.safetyIngress.snapshot.userPaused
            if isPaused {
                let active = recoveryCoordinator.debugHasActiveRecoveryTask
                return !active && registry.stableRouteCommitSnapshot() == nil
            }
            return timeoutDriver.durations.count > beforeWaiters
        }
        await drainExecutor()
    }

    private func switchRoute(to ports: PlaybackRoutePorts) async {
        let beforeRouteCalls = sdk.lock.withLock { sdk.routeCallCount }
        sdk.lock.withLock { sdk.initialPorts = ports }
        routeService.resample(reason: .routeConfigurationChange)
        _ = await waitForControlCondition(registry: registry, owner: owner) { [sdk, registry] in
            sdk.lock.withLock { sdk.routeCallCount } > beforeRouteCalls
                && (registry.debugHasArmedRouteStabilityCandidate || registry.playbackStateSnapshot().isFailedState)
        }
        await drainExecutor()
    }

    func drainExecutor() async {
        let recoveryCoordinator = await controller.recoveryCoordinator
        let deadline = ContinuousClock.now + .seconds(5)
        var quiescentPasses = 0
        while ContinuousClock.now < deadline {
            await owner.debugBlockingCallLane.debugDrainSyncQueue()
            await controlExecutorFence(registry)
            if registry.debugHasArmedRouteStabilityCandidate {
                quiescentPasses = 0
                clock.advance(nanoseconds: 125_000_000)
                await controlExecutorFence(registry)
                continue
            }
            if recoveryCoordinator.debugHasActiveRecoveryTask {
                quiescentPasses = 0
                await Task.yield()
                continue
            }
            quiescentPasses += 1
            if quiescentPasses >= 2 { break }
            await Task.yield()
        }
        await recoveryCoordinator.waitForCurrentRecovery()
        await owner.debugBlockingCallLane.debugDrainSyncQueue()
        await controlExecutorFence(registry)
    }

    func stop() async {
        await controller.stop()
        await drainExecutor()
    }
}

private extension PlaybackState {
    var isFailedState: Bool {
        if case .failed = self { return true }
        return false
    }
}
