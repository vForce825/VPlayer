// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Dispatch
import Foundation
import Security
import XCTest
@testable import VPlayerPlayback

final class AudioSessionCompletionObservation: PlaybackAudioSessionCompletionReceiving, @unchecked Sendable {
    private let lock = NSLock()
    private weak var registry: ControlTaskRegistry?
    private var value: (AudioSessionBlockingCallPermit, AudioSessionBlockingCallCompletion)?
    private var observations: [(AudioSessionBlockingCallPermit, AudioSessionBlockingCallCompletion)] = []
    private var onExecutor = false
    private var cellReadable = false
    private weak var reenterOwner: PlaybackAudioSessionOwner?
    private var shouldReenter: Bool
    private var closed = false
    private var deliveries = 0
    private var reentry: AudioSessionCallStart?
    private var nextTicket: ControlTaskTicket?

    init(registry: ControlTaskRegistry, reenterOwner: PlaybackAudioSessionOwner? = nil) {
        self.registry = registry
        self.reenterOwner = reenterOwner
        shouldReenter = reenterOwner != nil
    }

    var last: (AudioSessionBlockingCallPermit, AudioSessionBlockingCallCompletion)? { lock.withLock { value } }
    var history: [(AudioSessionBlockingCallPermit, AudioSessionBlockingCallCompletion)] { lock.withLock { observations } }
    var deliveredOnExecutor: Bool { lock.withLock { onExecutor } }
    var cellWasReadable: Bool { lock.withLock { cellReadable } }
    var deliveryCount: Int { lock.withLock { deliveries } }
    var reentryResult: AudioSessionCallStart? { lock.withLock { reentry } }
    var reentryTicket: ControlTaskTicket? { lock.withLock { nextTicket } }
    func close() { lock.withLock { closed = true } }

    func receiveAudioSessionCompletion(
        permit: AudioSessionBlockingCallPermit,
        completion: AudioSessionBlockingCallCompletion
    ) {
        let isolated = registry?.executor.isIsolated == true
        let read = registry?.executor.safetyIngress.snapshot != nil
        let next: ControlTaskTicket? = lock.withLock {
            deliveries += 1
            guard !closed else { return nil }
            value = (permit, completion)
            onExecutor = isolated
            cellReadable = read
            observations.append((permit, completion))
            guard shouldReenter, permit.operation == .currentRoute else { return nil }
            shouldReenter = false
            nextTicket = completion.followUp
            return completion.followUp
        }
        if let next, let reenterOwner {
            let result = reenterOwner.sample(next, receiver: self)
            lock.withLock { reentry = result }
        }
    }
}

@MainActor
final class AudioSessionLifecycleTestHarness {
    let allocator: PlaybackIdentityAllocator
    let clock = ManualPlaybackClock(100)
    let registry: ControlTaskRegistry
    let sdk: AudioSessionSDKSpy
    let owner: PlaybackAudioSessionOwner
    let receiver: AudioSessionCompletionObservation

    init(
        categoryResults: [AudioSessionSDKSpy.Result],
        multichannelFails: Bool = false,
        randomFails: Bool = false,
        activationFailures: Int = 0,
        blockedEvent: AudioSessionSDKSpy.Event? = nil,
        route: any AudioSessionRouteSnapshot = EmptySDKRouteSnapshot(),
        allocator: PlaybackIdentityAllocator = .init(),
        categoryFailure: NSError? = nil
    ) throws {
        self.allocator = allocator
        registry = ControlTaskRegistry(allocator: allocator, clock: clock)
        sdk = AudioSessionSDKSpy(
            categoryResults: categoryResults,
            multichannelFails: multichannelFails,
            executor: registry.executor,
            randomFails: randomFails,
            activationFailures: activationFailures,
            blockedEvent: blockedEvent,
            route: route,
            categoryFailure: categoryFailure
        )
        receiver = AudioSessionCompletionObservation(registry: registry)
        owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
    }

    func prepareAcquisition(
        reset: Bool = false,
        parentCap: UInt64 = 40_000_000_000,
        mandatorySuffix: UInt64 = 3_000_000_000
    ) throws -> ControlTaskTicket {
        let session = PlaybackSessionIdentity(sessionID: try allocator.next(in: .session), requestID: UUID())
        let parent = CurrentPlaybackOperationDeadlineTicket.coldStart(.init(
            identity: .init(sessionIdentity: session, nonce: try allocator.next(in: .deadline)),
            kind: .coldStart,
            originInstant: clock.nowNanoseconds,
            cap: parentCap,
            accumulatedEffectiveTime: 0,
            runningSince: nil,
            freezeGeneration: 0
        ))
        if reset {
            let root = try capturedResetRoot(registry)
            let proof = try XCTUnwrap(registry.issueEmptyOutputResetDrainProof(root: root))
            return try XCTUnwrap(registry.beginResetOutputAcquisition(
                session: session,
                parent: parent,
                admission: .init(proof: proof, mandatorySuffix: mandatorySuffix, inheritedRouteAvailabilityConstraint: nil)
            ))
        }
        return try XCTUnwrap(registry.beginOutputAcquisition(
            session: session,
            parent: parent,
            resetRecoveryMandatorySuffix: mandatorySuffix
        ))
    }

    @discardableResult
    func acquire(
        reset: Bool = false,
        parentCap: UInt64 = 40_000_000_000,
        mandatorySuffix: UInt64 = 3_000_000_000
    ) async throws -> OutputAcquisitionHandoff {
        let acquisition = try prepareAcquisition(reset: reset, parentCap: parentCap, mandatorySuffix: mandatorySuffix)
        XCTAssertTrue(try owner.startAcquisition(acquisition, receiver: receiver))
        // 只观察真实ready-to-commit结果，不制造配置phase、receipt或reservation proof。
        let ready = await waitForControlCondition(registry: registry) { [registry] in
            registry.outputAcquisitionCommitSnapshot() != nil
        }
        guard ready, let token = registry.outputAcquisitionCommitSnapshot() else {
            throw HarnessFailure.didNotBecomeReady
        }
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(token) else {
            throw HarnessFailure.handoff
        }
        return handoff
    }

    func release(_ handoff: OutputAcquisitionHandoff) async throws {
        let handle = try XCTUnwrap(owner.registration(for: handoff.committed.relayIdentity.acquisitionTicket))
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let cleanup = try XCTUnwrap(coordinator.begin(
            contextNonce: context.contextNonce,
            reason: .stop,
            at: clock.nowNanoseconds
        ))
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let monitor = try XCTUnwrap(coordinator.advance(owner: cleanup))
        XCTAssertTrue(registry.claimStart(monitor))
        XCTAssertTrue(handle.stop(monitor))
        if case .requiresDeactivate = graphOwnedDeactivation(registry) {
            let deactivate = try XCTUnwrap(coordinator.advance(owner: cleanup))
            XCTAssertEqual(owner.invoke(deactivate, receiver: receiver), .started)
            let settled = await waitForControlCondition(registry: registry) { [registry] in
                if case .deactivationSettled = graphOwnedDeactivation(registry) { return true }
                return false
            }
            guard settled, case .deactivationSettled = graphOwnedDeactivation(registry) else {
                throw HarnessFailure.didNotBecomeReady
            }
        }
        let release = try XCTUnwrap(coordinator.advance(owner: cleanup))
        var runner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(runner)
        XCTAssertTrue(registry.complete(release))
        runner = nil
        XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
        XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.outputRouteObservationSnapshot())
    }

    enum HarnessFailure: Error { case handoff, didNotBecomeReady }
}

final class AudioSessionSDKSpy: PlaybackAudioSessionSDK, @unchecked Sendable {
    enum Result { case success, failure }
    enum Event: Equatable {
        case category(AudioSessionActualPolicy), multichannel, activate, deactivate, route
    }
    enum Failure: Error { case sdk }
    enum ReentrantAction: CaseIterable { case began, reset, stop }

    private let lock = NSLock()
    private weak var executor: PlaybackControlExecutor?
    private var categoryResults: [Result]
    private let categoryFailure: NSError?
    private let multichannelFails: Bool
    private let randomFails: Bool
    private var activationFailures: Int
    private var activationResult = true
    private var deactivationResult = true
    private var blockedEvent: Event?
    private let route: any AudioSessionRouteSnapshot
    private let enteredBlocked = DispatchSemaphore(value: 0)
    private let unblock = DispatchSemaphore(value: 0)
    private var asyncBlockedCall: CheckedContinuation<Void, Never>?
    private var recorded: [Event] = []
    private var mainThread = false
    private var controlExecutor = false
    private var concurrent = 0
    private var maximum = 0
    private var randomInvocations = 0
    private weak var reentrantRegistry: ControlTaskRegistry?
    private var reentrantStage: Event?
    private var reentrantAction: ReentrantAction?
    private var reentrantContextNonce: UInt64 = 0
    private var reentrantInstant: UInt64 = 0
    private var reentrantCompleted = false

    init(
        categoryResults: [Result],
        multichannelFails: Bool,
        executor: PlaybackControlExecutor,
        randomFails: Bool = false,
        activationFailures: Int = 0,
        blockedEvent: Event? = nil,
        route: any AudioSessionRouteSnapshot = EmptySDKRouteSnapshot(),
        categoryFailure: NSError? = nil
    ) {
        self.categoryResults = categoryResults
        self.categoryFailure = categoryFailure
        self.multichannelFails = multichannelFails
        self.executor = executor
        self.randomFails = randomFails
        self.activationFailures = activationFailures
        self.blockedEvent = blockedEvent
        self.route = route
    }

    var nativeActivationResult: Bool {
        get { lock.withLock { activationResult } }
        set { lock.withLock { activationResult = newValue } }
    }
    var nativeDeactivationResult: Bool {
        get { lock.withLock { deactivationResult } }
        set { lock.withLock { deactivationResult = newValue } }
    }
    var events: [Event] { lock.withLock { recorded } }
    var usedMainThread: Bool { lock.withLock { mainThread } }
    var usedControlExecutor: Bool { lock.withLock { controlExecutor } }
    var maximumConcurrentCalls: Int { lock.withLock { maximum } }
    var randomInvocationCount: Int { lock.withLock { randomInvocations } }
    var reentrantCallCompleted: Bool { lock.withLock { reentrantCompleted } }

    func armReentrancy(
        stage: Event,
        action: ReentrantAction,
        registry: ControlTaskRegistry,
        contextNonce: UInt64,
        instant: UInt64
    ) {
        lock.withLock {
            reentrantStage = stage
            reentrantAction = action
            reentrantRegistry = registry
            reentrantContextNonce = contextNonce
            reentrantInstant = instant
        }
    }

    func waitForBlockedCall() -> Bool { enteredBlocked.wait(timeout: .now() + 2) == .success }

    func releaseBlockedCall() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if let continuation = asyncBlockedCall {
                asyncBlockedCall = nil
                return continuation
            }
            return nil
        }
        continuation?.resume()
        unblock.signal()
    }

    func armBlocking(_ event: Event) { lock.withLock { blockedEvent = event } }

    func setPlaybackCategory(policy: AudioSessionActualPolicy) throws {
        enter(.category(policy))
        defer { leave() }
        let result = lock.withLock { categoryResults.isEmpty ? .success : categoryResults.removeFirst() }
        if result == .failure {
            if let categoryFailure { throw categoryFailure }
            throw Failure.sdk
        }
    }

    func setSupportsMultichannelContent() throws {
        enter(.multichannel)
        defer { leave() }
        if multichannelFails { throw Failure.sdk }
    }

    func activate() async throws -> Bool {
        await enterAsync(.activate)
        defer { leave() }
        let failed = lock.withLock {
            guard activationFailures > 0 else { return false }
            activationFailures -= 1
            return true
        }
        if failed { throw Failure.sdk }
        return nativeActivationResult
    }

    func deactivate() async throws -> Bool {
        await enterAsync(.deactivate)
        defer { leave() }
        return nativeDeactivationResult
    }

    func currentRoute() -> any AudioSessionRouteSnapshot {
        enter(.route)
        defer { leave() }
        return route
    }

    func fillRandomBytes(_ bytes: UnsafeMutableRawBufferPointer) -> Bool {
        lock.withLock { randomInvocations += 1 }
        guard !randomFails else { return false }
        guard let base = bytes.baseAddress else { return false }
        return SecRandomCopyBytes(kSecRandomDefault, bytes.count, base) == errSecSuccess
    }

    private func enter(_ event: Event) {
        if recordEntry(event) {
            enteredBlocked.signal()
            unblock.wait()
        }
    }

    private func enterAsync(_ event: Event) async {
        guard recordEntry(event) else { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                precondition(asyncBlockedCall == nil, "Only one physical SDK call may be suspended")
                asyncBlockedCall = continuation
            }
            enteredBlocked.signal()
        }
    }

    private func recordEntry(_ event: Event) -> Bool {
        lock.withLock {
            recorded.append(event)
            mainThread = mainThread || Thread.isMainThread
            controlExecutor = controlExecutor || executor?.isIsolated == true
            concurrent += 1
            maximum = max(maximum, concurrent)
        }
        let reentry = lock.withLock { () -> (ReentrantAction, ControlTaskRegistry, UInt64, UInt64)? in
            guard event == reentrantStage, let action = reentrantAction, let registry = reentrantRegistry else { return nil }
            reentrantAction = nil
            return (action, registry, reentrantContextNonce, reentrantInstant)
        }
        if let (action, registry, contextNonce, instant) = reentry {
            let completed: Bool
            switch action {
            case .began:
                registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
                completed = true
            case .reset:
                registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
                completed = true
            case .stop:
                completed = (try? registry.beginOutputTransition(
                    contextNonce: contextNonce,
                    reason: .stop,
                    anchorInstant: instant,
                    teardown: true
                )) != nil
            }
            lock.withLock { reentrantCompleted = completed }
        }
        return lock.withLock { event == blockedEvent }
    }

    private func leave() { lock.withLock { concurrent -= 1 } }
}

final class EmptySDKRouteSnapshot: AudioSessionRouteSnapshot, Sendable {
    var endpointCount: Int { 0 }
    func endpoint(at index: Int) -> AudioSessionRouteEndpoint { preconditionFailure("空SDK路由没有端点") }
}

final class BuiltInSDKRouteSnapshot: AudioSessionRouteSnapshot, Sendable {
    var endpointCount: Int { 1 }
    func endpoint(at index: Int) -> AudioSessionRouteEndpoint {
        .init(uid: "sdk-speaker", portType: AVAudioSession.Port.builtInSpeaker.rawValue as NSString, dataSource: .missing)
    }
}

/// Checks whether the registry's progress signal is currently parked for the active cleanup owner.
func audioSessionCleanupWaitIsParked(_ registry: ControlTaskRegistry) -> Bool {
    guard let owner = registry.outputResourceContextSnapshot()?.owner,
          let key = registry.progressSignal.debugWaiterKey else {
        return false
    }
    return key.phase == 2 && key.nonce == owner.identity.nonce
}
