// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreVideo
import Darwin
import VideoToolbox
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

func coordinatorAwaitCondition(
    isolation: isolated (any Actor)? = #isolation,
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(5),
    _ condition: () -> Bool
) async throws -> Bool {
    if condition() { return true }
    let deadline = ContinuousClock.now + timeout
    for _ in 0..<8 {
        await Task.yield()
        if condition() { return true }
    }
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: pollInterval)
    }
    return condition()
}

@MainActor
final class WeakSystemAVPlayerDriverProbe {
    weak var value: SystemAVPlayerDriver?

    init(_ value: SystemAVPlayerDriver?) {
        self.value = value
    }
}

@MainActor
final class Task21NativeResumeObservationState {
    var finished = false
    var poolIdentity: ObjectIdentifier?
    weak var pool: AVPlayerSDKCallbackCreditPool?
}

@MainActor
final class WeakPreparedTimelineProbe {
    weak var value: PlayerItemTimelineMappingAuthority?
    let identity: ObjectIdentifier

    init(_ value: PlayerItemTimelineMappingAuthority) {
        self.value = value
        identity = ObjectIdentifier(value)
    }
}

@MainActor
final class NativeAudibleSelectionProgressProbe {
    weak var driver: SystemAVPlayerDriver?
    private var phase = "fixture"
    private var task: Task<Void, Never>?

    init() {
        mark("fixture")
        task = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            // Keep only a weak driver across the sleep. This single read cannot
            // extend the physical item or any SDK callback's lifetime.
            let item = driver?.player.currentItem
            let error = item?.error as NSError?
            print("NATIVE_AUDIBLE_WAIT phase=\(phase) "
                + "waitPhase=\(driver?.prepareWait.activePhase.map { String(describing: $0) } ?? "none") "
                + "itemStatus=\(item?.status.rawValue ?? -1) "
                + "errorDomain=\(error?.domain ?? "none") errorCode=\(error?.code ?? 0) "
                + "disconnected=\(driver?.disconnectedFromSystemAudio ?? false) "
                + "waiterCount=\(driver?.activeWaiterCount ?? 0) "
                + "callbackCount=\(AVPlayerSDKCallbackLease.occupiedCount)")
        }
    }

    func mark(_ phase: String) {
        self.phase = phase
        print("NATIVE_AUDIBLE_PHASE phase=\(phase)")
    }

    func stop() { task?.cancel(); task = nil }
}

/// AVPlayer.currentTime is nonisolated even though AVPlayer is MainActor-bound.
/// This test state therefore owns synchronization across both entry points.
final class Task21PausedTimeState: @unchecked Sendable {
    private let lock = NSLock()
    private var time = CMTime.zero
    private var readCount = 0

    var observedTime: CMTime {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }
    var currentReadCount: Int { lock.withLock { readCount } }
    func read() -> CMTime {
        lock.withLock {
            readCount += 1
            return time
        }
    }
}

/// Only this test player substitutes raw SDK time; production has no cursor injection.
final class Task21PausedTimePlayer: AVPlayer, @unchecked Sendable {
    nonisolated private let pausedTimeState = Task21PausedTimeState()
    var observedPausedTime: CMTime {
        get { pausedTimeState.observedTime }
        set { pausedTimeState.observedTime = newValue }
    }
    var pausedTimeReadCount: Int { pausedTimeState.currentReadCount }

    nonisolated override func currentTime() -> CMTime {
        pausedTimeState.read()
    }
}

@MainActor

class AVPlayerItemCoordinatorTestCase: XCTestCase {
    final func XCTAssertThrowsErrorAsync<T>(
        _ expression: @autoclosure () async throws -> T,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line,
        _ errorHandler: (any Error) -> Void = { _ in }
    ) async {
        do {
            _ = try await expression()
            XCTFail(message(), file: file, line: line)
        } catch {
            errorHandler(error)
        }
    }

    final func withWatchdogController(factory: WatchdogPlaybackFactory = WatchdogPlaybackFactory(), _ body: @MainActor (
        PlaybackController, ControlTaskRegistry, ManualPlaybackClock, WatchdogPlaybackFactory,
        FakeAudioSessionSDK
    ) async throws -> Void) async throws {
        let clock = ManualPlaybackClock(100)
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator(), clock: clock)
        let sdk = FakeAudioSessionSDK(initialPorts: .airPlay)
        let audio = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        let controller = makeRoutedPlaybackController(backendFactory: factory, audioSessionOwner: audio)
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "watchdog-e2e",
            streamURL: URL(string: "http://localhost/watchdog-fixture")!, title: "Watchdog fixture")
        let play = Task { await controller.play(request) }
        do {
            try await waitForWatchdogCondition(registry: registry, clock: clock) {
                await controller.currentStateForTesting == .playing(request)
            }
            await play.value
            try await body(controller, registry, clock, factory, sdk)
        } catch {
            factory.sourceAACDiagnostics?.record("watchdog-error-before-cleanup", error: error)
            print("WATCHDOG_E2E_FAILURE state=\(await controller.currentStateForTesting) "
                + "context=\(String(describing: registry.outputResourceContextSnapshot())) "
                + "builds=\(factory.builder?.buildCount ?? 0) "
                + "history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
            play.cancel()
            await controller.stop()
            await play.value
            await registry.joinOwnedTerminalCleanup()
            factory.releaseObservations()
            throw error
        }
        await controller.stop()
        await registry.joinOwnedTerminalCleanup()
        factory.releaseObservations()
    }

    final func waitForWatchdogCondition(registry: ControlTaskRegistry? = nil,
        clock: ManualPlaybackClock? = nil, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "HLS.WatchdogEndToEndTimeout", code: 1)
            }
            if let registry, let clock,
               case .pending(let pending) = registry.outputRouteObservationSnapshot(),
               let observation = pending.ticket,
               let stability = try registry.armOutputRouteStability(observation: observation) {
                clock.set(max(clock.nowNanoseconds, stability.deadlineInstant))
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    final func awaitWatchdogSample(_ live: Task21Harness, after reads: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while live.driver.playbackTimeReadCount <= reads, ContinuousClock.now < deadline {
            await Task.yield()
        }
        guard live.driver.playbackTimeReadCount > reads else {
            XCTFail("The real Registry-owned deadline must read the driver's current media time")
            throw NSError(domain: "HLS.WatchdogSampleTimeout", code: 1)
        }
    }

    final func withConnectedPlayerLifecycleHarness(
        prepareMutation: Task21PrepareMutation = .none,
        _ body: @MainActor (Task21Harness) async throws -> Void
    ) async throws {
        let harness = try await Task21Harness(prepareMutation: prepareMutation)
        var operationError: (any Error)?
        do { try await body(harness) }
        catch { operationError = error }
        harness.driver.holdAudioConnectionCompletion = false
        harness.driver.releaseAudioConnection()
        do { try await harness.shutdownAndRetireTransport() }
        catch {
            if let operationError {
                XCTFail("Lifecycle cleanup also failed after the primary failure: \(error)")
                throw operationError
            }
            throw error
        }
        if let operationError { throw operationError }
    }

    /// Keep the original failed stop and its honest unconfirmed retirement
    /// through cleanup, then release this fixture before another subcase starts.
    final func withOwnedStopFailureHarness(
        _ body: @MainActor (Task21Harness) async throws -> Void
    ) async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let owner: Task21OwnedTestHarness
        var operationError: (any Error)?
        do {
            let harness = try await Task21Harness()
            owner = Task21OwnedTestHarness(harness, resourceBaseline: baseline)
            do { try await body(harness) }
            catch { operationError = error }
            do {
                if harness.backend.lastSuspendInvocation != nil,
                   harness.backend.lastError != nil,
                   harness.backend.quiescenceReceipt == nil {
                    try await owner.tearDownFailedTransport()
                }
            } catch {
                if let operationError {
                    XCTFail("Failed-stop transport cleanup also failed: \(error)")
                    throw operationError
                }
                throw error
            }
        }
        do { try await owner.tearDown() }
        catch {
            if let operationError {
                XCTFail("Failed-stop owner cleanup also failed: \(error)")
                throw operationError
            }
            throw error
        }
        if let operationError { throw operationError }
    }

    final func withOwnedSelectionHarness(
        _ make: @MainActor () async throws -> Task21Harness,
        body: @MainActor (Task21Harness) async throws -> Void
    ) async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let owner: Task21OwnedTestHarness
        do {
            let harness = try await make()
            owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await owner.tearDown() }
            try await body(harness)
        }
        try await owner.tearDown()
    }

    final func prepareWithoutRetainingTimelineObservations(_ harness: Task21Harness)
        async throws -> WeakPreparedTimelineProbe {
        _ = try await harness.prepare()
        return try releaseObservedTimeline(harness)
    }

    final func releaseObservedTimeline(_ harness: Task21Harness) throws -> WeakPreparedTimelineProbe {
        let probe = WeakPreparedTimelineProbe(try XCTUnwrap(
            harness.driver.observedPlayheads.last?.timelineMappingAuthority))
        harness.driver.observedPlayheads.removeAll()
        harness.evidence.discardObservedPlayheads()
        harness.backend.discardPreparedObservation()
        return probe
    }

    final func verifyNativeLoadedRangeReplacementCancellation() async throws {
        let player = AVPlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        print("LOADED_REPLACEMENT_PHASE native-authority-begin")
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_002),
            audioOnly: false)
        print("LOADED_REPLACEMENT_PHASE native-authority-return")
        let item = fixture.request.item
        var operationError: (any Error)?
        do {
            // Complete the original timeline admission before native requests.
            print("LOADED_REPLACEMENT_PHASE native-playhead-begin")
            let playhead = try await fixture.makePreparedPlayhead()
            print("LOADED_REPLACEMENT_PHASE native-playhead-return")
            try driver.install(url: fixture.request.itemURL, identity: item)
            let requested = try FMP4PresentationRange(start: playhead.playerItemTime,
                                                       duration: Task21Fixtures.time(3))
            let finished = FinalLockedFlag()
            let waiter = Task {
                defer { finished.set() }
                return try await driver.waitForLoadedTimeRanges(item: item, playhead: playhead,
                                                                 covering: ExactMediaInterval(requested))
            }
            defer { waiter.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while driver.activeWaiterCount == 0, !finished.value, ContinuousClock.now < deadline {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            print("LOADED_REPLACEMENT_PHASE native-waiter-installed "
                + "active=\(driver.activeWaiterCount) finished=\(finished.value) "
                + "phase=\(String(describing: driver.prepareWait.activePhase))")
            XCTAssertEqual(driver.prepareWait.activePhase, .loaded,
                           "Replacement must race the actual installed loaded-range waiter")
            driver.replaceCurrentItemWithNil(item: item)
            driver.replaceCurrentItemWithNil(item: item)
            await XCTAssertThrowsErrorAsync(try await waiter.value)
            XCTAssertEqual(driver.activeWaiterCount, 0,
                           "取消、replace 与 entstehen timeout 竞争只能恢复一次")
            print("LOADED_REPLACEMENT_PHASE native-waiter-joined")
        } catch {
            operationError = error
            print("LOADED_REPLACEMENT_PHASE native-body-failure error=\(error)")
        }
        // This phase owns no Registry output; retire its original native item,
        // source and real transport before the separate merging fixture exists.
        driver.replaceCurrentItemWithNil(item: item)
        driver.removeObservers(item: item)
        XCTAssertEqual(driver.activeWaiterCount, 0,
                       "The original waiter must finish before authority retirement")
        do {
            // Join the same transport even if the test task was cancelled; its
            // physical drain uses a throwing sleep while waiting for callbacks.
            let cleanup = Task { try await fixture.retireTransportAwaitingCompletion() }
            try await cleanup.value
            print("LOADED_REPLACEMENT_PHASE native-transport-retired")
        } catch {
            XCTFail("Native loaded-range transport cleanup failed: \(error)")
            throw operationError ?? error
        }
        if let operationError { throw operationError }
    }

    final func checkReprepareFirstCause(recordEarlierProducerFailure: Bool) async throws {
        let forwarding = Task27HLSBackendForwarder()
        let graph = try OutputGraphFixture(backendObject: forwarding)
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: graph.lifecycle, audioOnly: true)
        let transport = Task21LogTransportOwner(fixture: fixture)
        addTeardownBlock { try await transport.retire() }
        let driver = Task21FakeDriver()
        let coordinator = try AVPlayerItemCoordinator(driver: driver,
            evidenceSource: fixture.source,
            backendPublicationReplacementAuthoritySlot:
                forwarding.backendPublicationReplacementAuthoritySlot)
        let first = ErrorDiagnosticSnapshot(typeName: "fixture.reprepare.producer",
            code: "first-cause", message: "Original failure from the replacement producer")
        let thrown = ErrorDiagnosticSnapshot(typeName: "fixture.reprepare.unwind",
            code: "second-cause", message: "Replacement producer unwinding error")
        let builder = Task21LogFailureBundleBuilder(replacement: .init(
            request: fixture.request, evidenceSource: fixture.source),
            replacementFailure: (recordEarlierProducerFailure ? first : nil, thrown),
            retireProducer: {
                do { try await transport.retire(); return true }
                catch { XCTFail("Reprepare fixture transport did not retire: \(error)"); return false }
            })
        let backend = HLSAVPlayerPlaybackBackend(identity: graph.lifecycle.backendIdentity,
            coordinator: coordinator, bundleBuilder: builder,
            replacementSlot: forwarding.backendPublicationReplacementAuthoritySlot)
        forwarding.attach(backend)
        var operationError: (any Error)?
        do {
            let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
            XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
            guard case .succeeded = await graph.registry.joinOutputBackendOperation(source) else {
                throw AVPlayerItemCoordinatorFailure.itemFailed
            }
            let original = try XCTUnwrap(builder.prepareTicket)
            XCTAssertEqual(coordinator.phase, .prepared)
            let originalTimeline = WeakPreparedTimelineProbe(try XCTUnwrap(
                driver.observedPlayheads.last?.timelineMappingAuthority))
            driver.observedPlayheads.removeAll()
            XCTAssertNotNil(originalTimeline.value,
                "The actual HLS backend has already discarded its prepared return value")
            // Only the SDK classification input is mocked here. The original
            // installed handler must claim real Registry replacement authority,
            // stop/retire the old physical item, and receive a new signed invocation.
            // Genuine advertised-rendition ingress is covered by the URI fixture.
            XCTAssertTrue(driver.emitClassifiedAccessLogForTesting(.conflicting))
            let stop = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.suspend)
            _ = await graph.registry.joinOutputBackendOperation(stop.task)
            let current = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
            let replacement = try XCTUnwrap(current.prepareTicket)
            XCTAssertEqual(replacement.backendIdentity, original.backendIdentity)
            XCTAssertNotEqual(replacement.prepareNonce, original.prepareNonce)
            XCTAssertFalse(PlaybackBackendPrepareFailureScope(ticket: original).matches(replacement))
            XCTAssertEqual(builder.prepareTicket, replacement)
            let prepare = try XCTUnwrap(current.sourceTask)
            guard case .failed(let failure) = await graph.registry.joinOutputBackendOperation(prepare) else {
                XCTFail("The real Registry reprepare runner must fail with its original fixed diagnostic")
                throw AVPlayerItemCoordinatorFailure.itemFailed
            }
            XCTAssertEqual(PlaybackErrorDiagnostics.snapshot(failure),
                           recordEarlierProducerFailure ? first : thrown)
            XCTAssertEqual(builder.buildCount, 2)
            XCTAssertEqual(builder.retireCount, 2)
            XCTAssertEqual(builder.eventCount, 0,
                           "The replacement failed before installation; its runtime relay must stay dormant")
            XCTAssertNil(builder.event)
            XCTAssertNil(driver.currentItemIdentity)
            XCTAssertTrue(driver.disconnectedFromSystemAudio)
            XCTAssertEqual(driver.playCallCount, 0)
            XCTAssertEqual(coordinator.state.stopCount, 1,
                           "Only the genuine old item needed physical stop")
            XCTAssertNil(originalTimeline.value,
                         "Owned replacement retirement must not retain the old mapping")
        } catch { operationError = error }

        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
            reason: .terminal, at: graph.registry.clock.nowNanoseconds, teardown: true))
        let receiver = Task21FinalEOSCleanupReceiver(registry: graph.registry, audioLane: graph.lane)
        XCTAssertTrue(graph.registry.startOwnedTerminalCleanup(owner: owner, receiver: receiver,
            terminalState: .failed(.init(code: "test.reprepare-first-cause", userMessage: "fixture"))))
        await graph.registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
        try receiver.result()
        XCTAssertNil(graph.registry.ownedResourceSnapshot())
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        XCTAssertEqual(builder.buildCount, 2)
        XCTAssertEqual(builder.retireCount, 2)
        builder.relay?.record(first)
        XCTAssertEqual(builder.eventCount, 0)
        XCTAssertEqual(builder.metadataChargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
        builder.releaseObservedFailure()
        XCTAssertEqual(builder.metadataChargedBytes, 0)
        try await transport.retire()
        if let operationError { throw operationError }
    }

    final func checkPreparingLogFirstCause(producerFailureFirst: Bool,
        prior: Task21RetiredPreparationLogAttempt? = nil) async throws -> Task21RetiredPreparationLogAttempt {
        let forwarding = Task27HLSBackendForwarder()
        let graph = try OutputGraphFixture(backendObject: forwarding)
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: graph.lifecycle, audioOnly: true)
        let transport = Task21LogTransportOwner(fixture: fixture)
        addTeardownBlock { try await transport.retire() }
        let driver = Task21FakeDriver()
        let coordinator = try AVPlayerItemCoordinator(driver: driver,
            evidenceSource: fixture.source,
            backendPublicationReplacementAuthoritySlot:
                forwarding.backendPublicationReplacementAuthoritySlot)
        let builder = Task21LogFailureBundleBuilder(replacement: .init(
            request: fixture.request, evidenceSource: fixture.source), retireProducer: {
                do { try await transport.retire(); return true }
                catch { XCTFail("Failed-prepare fixture transport did not retire: \(error)"); return false }
            })
        let backend = HLSAVPlayerPlaybackBackend(identity: graph.lifecycle.backendIdentity,
            coordinator: coordinator, bundleBuilder: builder,
            replacementSlot: forwarding.backendPublicationReplacementAuthoritySlot)
        forwarding.attach(backend)
        var malformed = try XCTUnwrap(URLComponents(url: fixture.request.itemURL,
                                                    resolvingAgainstBaseURL: false))
        malformed.percentEncodedPath += "/%2e%2e/media.m4s"
        let uri = try XCTUnwrap(malformed.url)
        let producerDiagnostic = ErrorDiagnosticSnapshot(typeName: "fixture.producer",
            code: "first-cause", message: "Producer stopped after returning its playable prefix")
        let uriDiagnostic = PlaybackErrorDiagnostics.snapshot(AVPlayerItemCoordinatorFailure.itemFailed)
        var reachedFenceCount = 0
        driver.onPreparationFence = { fence, item in
            guard fence == .seek else { return }
            driver.onPreparationFence = nil
            reachedFenceCount += 1
            XCTAssertEqual(item, fixture.request.item)
            XCTAssertEqual(coordinator.phase, .preparing)
            XCTAssertEqual(builder.buildCount, 1)
            XCTAssertNotNil(builder.relay)
            XCTAssertEqual(builder.metadataChargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
            if let prior {
                XCTAssertNotEqual(prior.item, item)
                XCTAssertNotEqual(prior.ticket, builder.prepareTicket)
                prior.builder.relay?.record(producerDiagnostic)
                coordinator.observeAccessLogURI(uri, item: prior.item)
                XCTAssertEqual(prior.builder.eventCount, 0,
                               "The genuinely retired attempt must stay closed to late producer delivery")
                XCTAssertEqual(coordinator.phase, .preparing,
                               "The old item cannot invalidate the current preparation")
            }
            if producerFailureFirst { builder.relay?.record(producerDiagnostic) }
            XCTAssertEqual(driver.emitAccessLogURI(uri), .invalidLocalResource)
            if !producerFailureFirst { builder.relay?.record(producerDiagnostic) }
            XCTAssertEqual(builder.eventCount, 0,
                           "A failed preparation must not arm or publish its runtime relay")
            XCTAssertEqual(coordinator.phase, .stopping)
        }
        defer { driver.onPreparationFence = nil }
        var operationError: (any Error)?
        do {
            let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
            XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
            let result = await graph.registry.joinOutputBackendOperation(source)
            guard case .failed(let failure) = result else {
                XCTFail("The genuine prepare runner must retain the first failure, not succeed or cancel")
                throw AVPlayerItemCoordinatorFailure.itemFailed
            }
            XCTAssertEqual(PlaybackErrorDiagnostics.snapshot(failure),
                           producerFailureFirst ? producerDiagnostic : uriDiagnostic,
                           "Failed-prepare unwinding must preserve the original fixed first diagnostic")
            XCTAssertEqual(reachedFenceCount, 1)
            XCTAssertEqual(driver.prerollCallCount, 0)
            XCTAssertEqual(driver.playCallCount, 0)
            XCTAssertEqual(builder.buildCount, 1, "An installed failed attempt cannot silently retry")
            XCTAssertEqual(builder.retireCount, 1)
            XCTAssertEqual(builder.eventCount, 0)
            XCTAssertNil(builder.event)
            XCTAssertFalse(coordinator.requiresReplacementRetirement(graph.lifecycle))
            XCTAssertNil(graph.registry.outputResourceContextSnapshot()?.owner)
        } catch { operationError = error }

        let ticket = try XCTUnwrap(builder.prepareTicket)
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
            reason: .terminal, at: graph.registry.clock.nowNanoseconds, teardown: true))
        let receiver = Task21FinalEOSCleanupReceiver(registry: graph.registry, audioLane: graph.lane)
        XCTAssertTrue(graph.registry.startOwnedTerminalCleanup(owner: owner, receiver: receiver,
            terminalState: .failed(.init(code: "test.prepare-first-cause", userMessage: "fixture"))))
        await graph.registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
        try receiver.result()
        XCTAssertNil(graph.registry.ownedResourceSnapshot())
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        XCTAssertEqual(coordinator.state.stopCount, 1)
        XCTAssertEqual(builder.retireCount, 1, "Failed-prepare and terminal cleanup join the same retirement")
        XCTAssertEqual(builder.buildCount, 1)
        builder.relay?.record(producerDiagnostic)
        XCTAssertEqual(builder.eventCount, 0, "A closed failed-attempt relay cannot emit after cleanup")
        XCTAssertEqual(builder.metadataChargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
        try await transport.retire()
        if let operationError { throw operationError }
        return .init(builder: builder, item: fixture.request.item, ticket: ticket)
    }

    final func checkRuntimeLogTerminal(producerFailureFirst: Bool) async throws {
        let forwarding = Task27HLSBackendForwarder()
        let graph = try OutputGraphFixture(backendObject: forwarding)
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: graph.lifecycle, audioOnly: true)
        let transport = Task21LogTransportOwner(fixture: fixture)
        addTeardownBlock { try await transport.retire() }
        let driver = Task21FakeDriver()
        let coordinator = try AVPlayerItemCoordinator(driver: driver,
            evidenceSource: fixture.source,
            backendPublicationReplacementAuthoritySlot:
                forwarding.backendPublicationReplacementAuthoritySlot)
        let builder = Task21LogFailureBundleBuilder(replacement: .init(
            request: fixture.request, evidenceSource: fixture.source), retireProducer: {
                do { try await transport.retire(); return true }
                catch { XCTFail("Original URI fixture transport did not retire: \(error)"); return false }
            })
        let backend = HLSAVPlayerPlaybackBackend(identity: graph.lifecycle.backendIdentity,
            coordinator: coordinator, bundleBuilder: builder,
            replacementSlot: forwarding.backendPublicationReplacementAuthoritySlot)
        forwarding.attach(backend)
        var operationError: (any Error)?
        do {
            let prepare = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
            XCTAssertTrue(graph.registry.startOutputPrepareOperation(prepare))
            guard case .succeeded = await graph.registry.joinOutputBackendOperation(prepare) else {
                throw AVPlayerItemCoordinatorFailure.itemFailed
            }
            let ticket = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.prepareTicket)
            XCTAssertEqual(coordinator.phase, .prepared)
            XCTAssertEqual(builder.buildCount, 1)
            let coordinatorPointer = UnsafeRawPointer(Unmanaged.passUnretained(coordinator).toOpaque())
            let actualCoordinatorBytes = malloc_size(coordinatorPointer)
            var measuredCoordinatorBytes: Int?
            coordinator.inspectRetainedPreparationRoots { _, pointer, bytes in
                if pointer == coordinatorPointer {
                    XCTAssertNil(measuredCoordinatorBytes)
                    measuredCoordinatorBytes = bytes
                }
            }
            XCTAssertGreaterThan(actualCoordinatorBytes, 0)
            XCTAssertEqual(measuredCoordinatorBytes, actualCoordinatorBytes,
                           "Measure the original coordinator with its real attempt relay alias attached")
            XCTAssertEqual(AVPlayerItemCoordinator.resourceContextReservationBytes, 12 * 1_024)
            XCTAssertLessThanOrEqual(actualCoordinatorBytes,
                                     AVPlayerItemCoordinator.resourceContextReservationBytes)
            print("URI_COORDINATOR_ROOT actual=\(actualCoordinatorBytes) "
                + "reservation=\(AVPlayerItemCoordinator.resourceContextReservationBytes); "
                + "root-only measurement, aggregate preparation remains separately gated")
            XCTAssertEqual(builder.metadataChargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
            XCTAssertLessThanOrEqual(try XCTUnwrap(builder.relay).knownAllocationUpperBoundBytes,
                                     HLSRuntimeFailureMetadataOwner.reservationBytes)
            let first = PlaybackErrorDiagnostics.snapshot(AVPlayerItemCoordinatorFailure.invalidTimeline)
            if producerFailureFirst { builder.relay?.record(first) }
            var malformed = try XCTUnwrap(URLComponents(url: fixture.request.itemURL,
                                                        resolvingAgainstBaseURL: false))
            malformed.percentEncodedPath += "/%2e%2e/media.m4s"
            let uri = try XCTUnwrap(malformed.url)
            XCTAssertEqual(driver.emitAccessLogURI(uri), .invalidLocalResource)
            XCTAssertEqual(coordinator.phase, .stopping)
            XCTAssertEqual(driver.rate, 0)
            XCTAssertEqual(driver.playCallCount, 0)
            XCTAssertFalse(coordinator.requiresReplacementRetirement(graph.lifecycle))
            XCTAssertNil(graph.registry.outputResourceContextSnapshot()?.owner,
                         "A transport fault must not launch a rendition replacement owner")
            guard case let .backendFailed(diagnostic, scope, _)? = builder.event else {
                throw AVPlayerItemCoordinatorFailure.noCurrentItem
            }
            XCTAssertTrue(scope.matches(ticket), "The event must retain the original prepare scope")
            XCTAssertEqual(diagnostic, producerFailureFirst ? first
                : PlaybackErrorDiagnostics.snapshot(AVPlayerItemCoordinatorFailure.itemFailed))
            XCTAssertEqual(builder.eventCount, 1)
            _ = driver.emitAccessLogURI(uri)
            builder.relay?.record(first)
            XCTAssertEqual(builder.eventCount, 1, "Both producers share the same immutable first-error slot")
        } catch { operationError = error }

        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
            reason: .terminal, at: graph.registry.clock.nowNanoseconds, teardown: true))
        let receiver = Task21FinalEOSCleanupReceiver(registry: graph.registry, audioLane: graph.lane)
        XCTAssertTrue(graph.registry.startOwnedTerminalCleanup(owner: owner, receiver: receiver,
            terminalState: .failed(.init(code: "test.uri-resource", userMessage: "fixture"))))
        await graph.registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
        try receiver.result()
        XCTAssertNil(graph.registry.ownedResourceSnapshot())
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        XCTAssertEqual(builder.buildCount, 1, "Terminal cleanup cannot create a replacement bundle")
        XCTAssertEqual(builder.retireCount, 1)
        XCTAssertEqual(coordinator.state.stopCount, 1)
        XCTAssertEqual(builder.metadataChargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes,
                       "The queued event and explicit relay alias retain their original charge")
        builder.releaseObservedFailure()
        XCTAssertEqual(builder.metadataChargedBytes, 0,
                       "Physical retirement must clear the coordinator alias before the last event is released")
        try await transport.retire()
        if let operationError { throw operationError }
    }

    final func checkQueuedNativeLogAdmission(staleFault: Bool) async throws {
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let backend = Task21QueuedLogGateBackend(driver: driver, staleFault: staleFault)
        let graph = try OutputGraphFixture(backendObject: backend)
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: graph.lifecycle, itemGeneration: 1)
        backend.configure(identity: graph.lifecycle.backendIdentity, item: item, registry: graph.registry)
        var operationError: (any Error)?
        do {
            let prepare = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
            XCTAssertTrue(graph.registry.startOutputPrepareOperation(prepare))
            guard case .succeeded = await graph.registry.joinOutputBackendOperation(prepare) else {
                throw AVPlayerItemCoordinatorFailure.itemFailed
            }
            let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
            let activation = try XCTUnwrap(graph.registry.beginOutputActivation(contextNonce: context.contextNonce))
            XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
            _ = await graph.registry.joinOutputBackendOperation(activation)
            XCTAssertTrue(backend.hadCurrentInvocation)
            XCTAssertEqual(backend.deliveriesBeforePlay, 0,
                           "The assertion must exercise a queued, not already delivered, fault")
            XCTAssertEqual(backend.deliveriesAtPlayExit, 0,
                           "The native call must stay in the same actor turn before queued delivery")
            XCTAssertEqual(backend.classifiedFault, staleFault ? nil : .invalidLocalResource)
            if staleFault {
                XCTAssertNil(backend.playFailure)
                XCTAssertTrue(backend.playReturned,
                              "A stale item fault must not blanket-block the current signed activation")
            } else {
                XCTAssertEqual(backend.playFailure, .itemFailed)
                XCTAssertFalse(backend.playReturned,
                               "Native play must reject the known fault before its signed side effect")
                XCTAssertEqual(driver.rate, 0)
            }
        } catch { operationError = error }
        let ownerContext = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: ownerContext.contextNonce,
            reason: .stop, at: graph.registry.clock.nowNanoseconds, teardown: true))
        let receiver = Task21FinalEOSCleanupReceiver(registry: graph.registry, audioLane: graph.lane)
        XCTAssertTrue(graph.registry.startOwnedTerminalCleanup(owner: owner, receiver: receiver,
                                                               terminalState: .stopped))
        await graph.registry.joinOwnedTerminalCleanup(session: ownerContext.sessionIdentity)
        try receiver.result()
        XCTAssertNil(graph.registry.ownedResourceSnapshot())
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        if let operationError { throw operationError }
    }

    final func withInstalledDriver(outputNonce: UInt64,
        _ body: @MainActor (SystemAVPlayerDriver, AVPlayerItemInstanceIdentity) async throws -> Void) async throws {
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: outputNonce),
            itemGeneration: 1)
        var failure: (any Error)?
        do {
            try driver.install(url: URL(string: "http://127.0.0.1:1/driver-capacity.m3u8")!, identity: item)
            try await body(driver, item)
        } catch { failure = error }
        driver.pause(item: item)
        driver.removeObservers(item: item)
        driver.replaceCurrentItemWithNil(item: item)
        await driver.joinNativeCallbackTails()
        XCTAssertNil(driver.currentItemIdentity)
        if let failure { throw failure }
    }

    final func withBlockedNativeTrackWaitDriver(outputNonce: UInt64,
        _ body: @MainActor (SystemAVPlayerDriver, AVPlayerItemInstanceIdentity, NativeHLSHTTPFixture) async throws -> Void
    ) async throws {
        let callbackBaseline = AVPlayerSDKCallbackLease.occupiedCount
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let origin = try NativeHLSHTTPFixture(resources: ["/native-tracks-held.m3u8": .init(
            data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nsegment.ts\n".utf8),
            contentType: "application/vnd.apple.mpegurl", withholdResponse: true)])
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: outputNonce), itemGeneration: 1)
        var driver: SystemAVPlayerDriver?
        var failure: (any Error)?
        do {
            driver = try SystemAVPlayerDriver.make(player: AVPlayer())
            try driver!.install(url: origin.url("native-tracks-held.m3u8"), identity: item)
            try await body(try XCTUnwrap(driver), item, origin)
        } catch { failure = error }
        let released = WeakSystemAVPlayerDriverProbe(driver)
        driver?.pause(item: item)
        driver?.removeObservers(item: item)
        driver?.replaceCurrentItemWithNil(item: item)
        // A broken observer retirement must fail below, not hang this test in
        // the production physical-tail join waiting for the leaked lease.
        if AVPlayerSDKCallbackLease.occupiedCount == callbackBaseline {
            await driver?.joinNativeCallbackTails()
        }
        XCTAssertEqual(driver?.activeWaiterCount, 0)
        driver = nil
        await origin.close()
        let deadline = ContinuousClock.now + .seconds(2)
        while (released.value != nil || AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline
               || PlaybackResourceContextLedger.shared.chargedBytes != resourceBaseline),
              ContinuousClock.now < deadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTAssertNil(released.value)
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline)
        if let failure { throw failure }
        let successor = try SystemAVPlayerDriver.make()
        withExtendedLifetime(successor) {}
    }
}

@MainActor
func verifyFinalSchedulerAndPublicationRunnerCapacity() async throws {
    let slot = AVPlayerPrepareWaitSlot()
    let token = try slot.begin(.ready)
    XCTAssertThrowsError(try slot.begin(.loaded))
    slot.cancelCurrent()
    slot.retire(token)
    XCTAssertFalse(slot.isActive)

    do {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        for ordinal in 0..<256 {
            harness.evidence.completedRenditions = [
                .init(rawValue: UInt64(202 + ordinal % 2))
            ]
        }
        XCTAssertEqual(harness.coordinator.additionalTaskCount, 1,
                       "publication burst 只能由一个预拥有 runner drain")
        try await harness.shutdown()
    } catch {
        XCTFail("publication runner 子场景必须独立于 graph/scheduler：\(error)")
    }
}

@MainActor
func Task21TriggerTimeControlKVO(_ player: AVPlayer, count: Int) {
    for _ in 0..<count {
        player.willChangeValue(forKey: "timeControlStatus")
        player.didChangeValue(forKey: "timeControlStatus")
    }
}

@MainActor
func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: String = "",
    verify: ((Error) -> Void)? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("预期抛出错误。\(message)", file: file, line: line)
    } catch {
        verify?(error)
    }
}

enum Task21PrepareMutation: CaseIterable {
    case none, noCommonBoundary, shortCoverage, missingRendition, headOnly, incompleteBody
    case wrongDigest, wrongLifecycle, wrongItemGeneration, wrongMediaEpoch
    case seekBeforeOneTick, seekAfterOneTick, loadedStartAfterOneTick, loadedEndBeforeOneTick
    case exactBoundaries, stalePreroll, readyTimeout, loadedTimeout, prerollTimeout

}

enum Task21DriverOperation: Equatable {
    case install, seek, preroll, play, cancelPrerolls, pause, readPausedState, replaceNil, removeObservers
}

enum Task21ResumeAwaitFence: CaseIterable, Equatable {
    case reconnect, seek, loaded, preroll, direct
}

@MainActor
final class Task21FakeDriver: AVPlayerDriving {
    var observedPlaybackTime: ExactMediaTime?
    private(set) var playbackTimeReadCount = 0
    var pendingNaturalEndVerification = false
    var foreignPhysicalPlaybackItem = false
    func playbackClockObservation(item: AVPlayerItemInstanceIdentity) -> AVPlayerPlaybackClockObservation {
        guard currentItemIdentity == item, !foreignPhysicalPlaybackItem else { return .staleItem }
        playbackTimeReadCount += 1
        return .currentItem(observedPlaybackTime)
    }
    func hasPendingNaturalEndVerification(item: AVPlayerItemInstanceIdentity,
                                          activation: ActivationEpoch) -> Bool {
        currentItemIdentity == item && timeControlActivation == activation && pendingNaturalEndVerification
    }
    var failAccessLogObservation = false
    var ignoreDisconnectStateChange = false
    var disconnectFailure: AVPlayerItemCoordinatorFailure?
    var systemAudioDisconnected = false
    var disconnectedFromSystemAudio: Bool {
        pendingAudioConnection == nil && systemAudioDisconnected
    }
    var audioConnectionChanges: [Bool] = []
    var readyConnectionStates: [Bool] = []
    var playedWhileDisconnected = false
    var holdAudioConnectionCompletion = false
    var reconnectedPausedTime: CMTime?
    private var pendingAudioConnection: (Bool, CheckedContinuation<Void, Never>)?

    func setDisconnectedFromSystemAudio(_ disconnected: Bool,
        item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) {
        guard currentItemIdentity == item else { throw .staleIdentity }
        guard pendingAudioConnection == nil else { throw .operationInFlight }
        guard systemAudioDisconnected != disconnected else { return }
        audioConnectionChanges.append(disconnected)
        if disconnected, let disconnectFailure { throw disconnectFailure }
        if holdAudioConnectionCompletion {
            await withCheckedContinuation { continuation in
                pendingAudioConnection = (disconnected, continuation)
            }
        }
        guard currentItemIdentity == item else { throw .staleIdentity }
        if !disconnected || !ignoreDisconnectStateChange {
            systemAudioDisconnected = disconnected
        }
        if !disconnected, let reconnectedPausedTime {
            observedPausedTime = reconnectedPausedTime
        }
        if !disconnected { await resumeAwaitCompleted(.reconnect) }
    }

    func waitForHeldAudioConnection() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while pendingAudioConnection == nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        return pendingAudioConnection != nil
    }

    func releaseAudioConnection() {
        let pending = pendingAudioConnection
        pendingAudioConnection = nil
        pending?.1.resume()
    }

    var rate: Float = 0
    var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    var automaticallyWaitsToMinimizeStalling = false
    var preferredForwardBufferDuration: TimeInterval = 0
    var canUseNetworkResourcesForLiveStreamingWhilePaused = false
    var currentItemIdentity: AVPlayerItemInstanceIdentity?
    var loadedRange = try! FMP4PresentationRange(start: Task21Fixtures.time(4),
                                                  duration: Task21Fixtures.time(4))
    var loadedRangesOverride: [FMP4PresentationRange]?
    var returnAdjacentLoadedRangeFragments = false
    var returnGappedLoadedRangeFragments = false
    var stateAfterPreroll: AVPlayerDirectState?
    var prepareMutation: Task21PrepareMutation = .none
    var diagnosticPhases = false
    var conflictingRenditionFence: AVPlayerPreparationFence?
    var accessLogURIAtFence: (AVPlayerPreparationFence, URL)?
    var onPreparationFence: ((AVPlayerPreparationFence, AVPlayerItemInstanceIdentity) -> Void)?
    private var accessLogItem: AVPlayerItemInstanceIdentity?
    private var accessLogClassifier: (@Sendable (URL) -> AccessLogURIClassification)?
    private var accessLogHandler: (@MainActor @Sendable (AccessLogURIClassification, AVPlayerItemInstanceIdentity) -> Void)?
    var conflictHandler: (() -> Void)?
    var operations: [Task21DriverOperation] = []
    var observedPlayheads: [PreparedPlayheadIdentity] = []
    private(set) var installCount = 0
    var playCallCount = 0
    var pauseCallCount = 0
    var prerollCallCount = 0
    var audibleSelectionCallCount = 0
    var audibleSelectionFailure: AVPlayerItemCoordinatorFailure?
    var primeMediaCallCount = 0
    var onPrimeMediaData: (() -> Void)?
    var manualLatencyShiftCallCount = 0
    var requestedSeekTime: ExactMediaTime?
    var applySeekToObservedPausedTime = false
    var onSeekCompletion: (() -> Void)?
    var onPrerollCompletion: (() async throws -> Void)?
    var onResumeAwaitCompletion: ((Task21ResumeAwaitFence) -> Void)?
    var seekCancellationGate: Task21PrepareCancellationGate?
    private(set) var lastPlayedPausedTime: ExactMediaTime?
    private(set) var loadedRangeCallCount = 0
    private(set) var lastRequestedLoadedRange: ExactMediaInterval?
    var constrainedPlaybackEnd: ExactMediaTime?
    var holdPlayCompletion = false
    var holdDirectPausedRead = false
    var beforePositiveRateSideEffect: ((ControlTaskRegistry.BackendPositiveRateInvocation) -> Void)?
    var afterPositiveRateCapabilityConsumeBeforeSideEffect: ((
        ControlTaskRegistry.BackendPositiveRateInvocation
    ) -> Void)?
    private(set) var lastPositiveRateInvocation:
        ControlTaskRegistry.BackendPositiveRateInvocation?
    var observedPausedTime = CMTime(value: 7, timescale: 1)
    var pausedTimeUnavailable = false
    private(set) var pausedTimeReadCount = 0
    var directStateOverride: AVPlayerDirectState?
    var directFailure: AVPlayerItemCoordinatorFailure?
    var loadedReceiptMutation: Int = 0
    var pauseLeavesWaiting = false
    var readyCancellationGate: Task21PrepareCancellationGate?
    private var timeControlHandler: (@MainActor @Sendable (
        AVPlayer.TimeControlStatus, AVPlayerItemInstanceIdentity, ActivationEpoch
    ) -> Void)?
    private var timeControlActivation: ActivationEpoch?
    private var playContinuation: CheckedContinuation<Void, Never>?
    private var pausedReadContinuation: CheckedContinuation<AVPlayerDirectState, Never>?
    private var pausedStatusContinuation: CheckedContinuation<Void, Error>?

    func install(url: URL, identity: AVPlayerItemInstanceIdentity) throws {
        installCount += 1
        currentItemIdentity = identity
        rate = 0
        timeControlStatus = .paused
        automaticallyWaitsToMinimizeStalling = true
        preferredForwardBufferDuration = 3
        canUseNetworkResourcesForLiveStreamingWhilePaused = true
        operations.append(.install)
    }

    func waitUntilReady(item: AVPlayerItemInstanceIdentity) async throws -> AVPlayerItemInstanceIdentity {
        readyConnectionStates.append(systemAudioDisconnected)
        if let readyCancellationGate {
            try await readyCancellationGate.wait()
        }
        if prepareMutation == .readyTimeout {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        return prepareMutation == .wrongLifecycle ? Task21Fixtures.staleLifecycleItem(from: item)
            : prepareMutation == .wrongItemGeneration ? Task21Fixtures.staleGenerationItem(from: item)
            : item
    }

    func selectAudibleMedia(item: AVPlayerItemInstanceIdentity) async throws {
        audibleSelectionCallCount += 1
        if let audibleSelectionFailure { throw audibleSelectionFailure }
    }

    func primeMediaData(item: AVPlayerItemInstanceIdentity) async throws {
        primeMediaCallCount += 1
        if let onPrimeMediaData {
            await Task.yield()
            onPrimeMediaData()
        }
        guard currentItemIdentity == item else { throw AVPlayerItemCoordinatorFailure.staleIdentity }
    }

    func seek(to time: ExactMediaTime, item: AVPlayerItemInstanceIdentity,
              playhead: PreparedPlayheadIdentity) async throws -> AVPlayerSeekReceipt {
        task21FixturePhase("prepare.seek", enabled: diagnosticPhases)
        operations.append(.seek); requestedSeekTime = time; observedPlayheads.append(playhead)
        if let seekCancellationGate { try await seekCancellationGate.wait() }
        let tick = ExactMediaTime(value: 1, timescale: 48_000)
        let actual: ExactMediaTime
        switch prepareMutation {
        case .seekBeforeOneTick: actual = try time.subtracting(tick)
        case .seekAfterOneTick: actual = try time.adding(tick)
        default: actual = time
        }
        if applySeekToObservedPausedTime { observedPausedTime = actual.cmTime }
        if let onSeekCompletion {
            await Task.yield()
            onSeekCompletion()
        }
        await resumeAwaitCompleted(.seek)
        return AVPlayerSeekReceipt(item: item, playhead: playhead, actualTime: actual)
    }

    func waitForLoadedTimeRanges(item: AVPlayerItemInstanceIdentity,
                                 playhead: PreparedPlayheadIdentity,
                                 covering requested: ExactMediaInterval) async throws
        -> AVPlayerLoadedRangeReceipt {
        loadedRangeCallCount += 1
        lastRequestedLoadedRange = requested
        let ranges = try loadedRanges(playhead: playhead, requested: requested).map {
            CMTimeRange(start: $0.start.cmTime, duration: $0.duration.cmTime)
        }
        let result = ranges.withUnsafeBufferPointer {
            VPScanLoadedIntervalBuffer($0.baseAddress, $0.count,
                requested.start.cmTime, requested.end.cmTime)
        }
        guard result.code == 0 else { throw AVPlayerItemCoordinatorFailure.loadedRangeMismatch }
        let modifiedPlayhead = PreparedPlayheadIdentity(
            outputLifecycleEpoch: playhead.outputLifecycleEpoch,
            itemGeneration: playhead.itemGeneration + (loadedReceiptMutation == 3 ? 1 : 0),
            publicationSequence: playhead.publicationSequence + (loadedReceiptMutation == 4 ? 1 : 0),
            mediaTime: loadedReceiptMutation == 5 ? try playhead.mediaTime.adding(Task21Fixtures.time(1)) : playhead.mediaTime,
            playerItemTime: loadedReceiptMutation == 6 ? try playhead.playerItemTime.adding(Task21Fixtures.time(1)) : playhead.playerItemTime,
            seekNonce: playhead.seekNonce + (loadedReceiptMutation == 7 ? 1 : 0),
            renditionSelectionSlotNonce: playhead.renditionSelectionSlotNonce + (loadedReceiptMutation == 8 ? 1 : 0),
            audioSelectionCapability: playhead.audioSelectionCapability,
            timelineMappingAuthority: playhead.timelineMappingAuthority)
        await resumeAwaitCompleted(.loaded)
        return .init(item: loadedReceiptMutation == 1
            ? .init(outputLifecycleEpoch: item.outputLifecycleEpoch, itemGeneration: item.itemGeneration + 1) : item,
            playhead: modifiedPlayhead,
            requested: loadedReceiptMutation == 2
                ? try ExactMediaInterval(start: requested.start,
                    end: requested.start.adding(Task21Fixtures.time(4))) : requested)
    }

    private func loadedRanges(playhead: PreparedPlayheadIdentity,
                              requested: ExactMediaInterval) throws
        -> [FMP4PresentationRange] {
        observedPlayheads.append(playhead)
        if prepareMutation == .loadedTimeout {
            throw AVPlayerItemCoordinatorFailure.loadedRangeMismatch
        }
        if let loadedRangesOverride { return loadedRangesOverride }
        if returnGappedLoadedRangeFragments {
            return [
                try FMP4PresentationRange(start: requested.start, duration: Task21Fixtures.time(1)),
                try FMP4PresentationRange(start: requested.start.adding(Task21Fixtures.time(2)),
                                         duration: Task21Fixtures.time(1)),
            ]
        }
        if returnAdjacentLoadedRangeFragments {
            let half = ExactMediaTime(value: 3, timescale: 2)
            return [
                try FMP4PresentationRange(start: requested.start, duration: half),
                try FMP4PresentationRange(
                    start: requested.start.adding(half), duration: half),
            ]
        }
        let tick = ExactMediaTime(value: 1, timescale: 48_000)
        switch prepareMutation {
        case .loadedStartAfterOneTick:
            return [try FMP4PresentationRange(start: try playhead.playerItemTime.adding(tick),
                                               duration: Task21Fixtures.time(3))]
        case .loadedEndBeforeOneTick:
            return [try FMP4PresentationRange(start: playhead.playerItemTime,
                duration: try Task21Fixtures.time(3).subtracting(tick))]
        default:
            return [try FMP4PresentationRange(start: playhead.playerItemTime,
                                               duration: Task21Fixtures.time(3))]
        }
    }

    func preroll(item: AVPlayerItemInstanceIdentity,
                 playhead: PreparedPlayheadIdentity) async throws -> AVPlayerPrerollReceipt {
        task21FixturePhase("prepare.preroll", enabled: diagnosticPhases)
        operations.append(.preroll); prerollCallCount += 1; observedPlayheads.append(playhead)
        if prepareMutation == .prerollTimeout {
            throw AVPlayerItemCoordinatorFailure.prerollFailed
        }
        if let stateAfterPreroll {
            rate = stateAfterPreroll.rate
            timeControlStatus = stateAfterPreroll.timeControlStatus
            currentItemIdentity = stateAfterPreroll.item
        }
        if let onPrerollCompletion { try await onPrerollCompletion() }
        await resumeAwaitCompleted(.preroll)
        return AVPlayerPrerollReceipt(
            item: prepareMutation == .stalePreroll
                ? Task21Fixtures.staleGenerationItem(from: item) : item,
            playhead: playhead,
            succeeded: true
        )
    }

    func play(invocation: ControlTaskRegistry.BackendPositiveRateInvocation,
              item: AVPlayerItemInstanceIdentity) async throws {
        lastPositiveRateInvocation = invocation
        guard currentItemIdentity == item,
              let snapshot = invocation.currentSnapshot,
              snapshot.interval.outputLifecycle == item.outputLifecycleEpoch,
              snapshot.interval.itemGeneration == item.itemGeneration else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        beforePositiveRateSideEffect?(invocation)
        // Review3 的旧“consume 后插入”钩子现在只能在原子入口之前运行；
        // 一旦进入 Registry safety cell，调用方再无可插入窗口。
        afterPositiveRateCapabilityConsumeBeforeSideEffect?(invocation)
        guard invocation.performPositiveRateSideEffect({
            playedWhileDisconnected = systemAudioDisconnected
            lastPlayedPausedTime = try? ExactMediaTime(observedPausedTime)
            operations.append(.play); playCallCount += 1
            rate = 1; timeControlStatus = .waitingToPlayAtSpecifiedRate
        }) else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        if holdPlayCompletion {
            await withCheckedContinuation { playContinuation = $0 }
        }
    }

    func cancelPendingPrerolls(item: AVPlayerItemInstanceIdentity) {
        operations.append(.cancelPrerolls)
    }

    func pause(item: AVPlayerItemInstanceIdentity) {
        operations.append(.pause); pauseCallCount += 1
        rate = 0
        timeControlStatus = pauseLeavesWaiting ? .waitingToPlayAtSpecifiedRate : .paused
    }

    func pausedTime(item: AVPlayerItemInstanceIdentity) -> ExactMediaTime? {
        pausedTimeReadCount += 1
        guard currentItemIdentity == item, pendingAudioConnection == nil,
              rate == 0, timeControlStatus == .paused, !pausedTimeUnavailable else { return nil }
        return try? ExactMediaTime(observedPausedTime)
    }

    func pausedItemObjectIdentity(item: AVPlayerItemInstanceIdentity) -> ObjectIdentifier? {
        guard currentItemIdentity == item, pendingAudioConnection == nil else { return nil }
        return ObjectIdentifier(self)
    }

    func reservePausedResumeCallbacks(item: AVPlayerItemInstanceIdentity) throws {
        guard currentItemIdentity == item, disconnectedFromSystemAudio,
              rate == 0, timeControlStatus == .paused else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        // This fake has no SDK callbacks. Real coverage/workspace admission
        // still runs against the original server and shared bounded ledger.
    }

    func directState(item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) -> AVPlayerDirectState {
        operations.append(.readPausedState)
        guard pendingAudioConnection == nil else { throw .operationInFlight }
        if let directFailure { throw directFailure }
        if holdDirectPausedRead {
            return await withCheckedContinuation { pausedReadContinuation = $0 }
        }
        if let directStateOverride { return directStateOverride }
        guard let currentItemIdentity else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        await resumeAwaitCompleted(.direct)
        return AVPlayerDirectState(item: currentItemIdentity, rate: rate,
                                   timeControlStatus: timeControlStatus)
    }

    private func resumeAwaitCompleted(_ fence: Task21ResumeAwaitFence) async {
        guard let onResumeAwaitCompletion else { return }
        await Task.yield()
        onResumeAwaitCompletion(fence)
    }

    func waitUntilPaused(item: AVPlayerItemInstanceIdentity) async throws {
        guard currentItemIdentity == item else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        if timeControlStatus == .paused { return }
        try await withCheckedThrowingContinuation { pausedStatusContinuation = $0 }
    }

    func replaceCurrentItemWithNil(item: AVPlayerItemInstanceIdentity) {
        operations.append(.replaceNil)
        if currentItemIdentity == item { currentItemIdentity = nil }
    }

    func removeObservers(item: AVPlayerItemInstanceIdentity) {
        operations.append(.removeObservers)
        accessLogItem = nil
        accessLogClassifier = nil
        accessLogHandler = nil
    }

    func preparationFenceReached(_ fence: AVPlayerPreparationFence,
                                 item: AVPlayerItemInstanceIdentity) {
        onPreparationFence?(fence, item)
        if conflictingRenditionFence == fence { conflictHandler?() }
        if let (expected, uri) = accessLogURIAtFence, expected == fence {
            _ = emitAccessLogURI(uri)
        }
    }

    func installTimeControlStatusRelay(
        item: AVPlayerItemInstanceIdentity,
        activation: ActivationEpoch,
        handler: @escaping @MainActor @Sendable (
            AVPlayer.TimeControlStatus, AVPlayerItemInstanceIdentity, ActivationEpoch
        ) -> Void
    ) throws {
        guard currentItemIdentity == item else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        timeControlActivation = activation
        timeControlHandler = handler
    }

    func installAccessLogURIObservation(
        item: AVPlayerItemInstanceIdentity,
        classify: @escaping @Sendable (URL) -> AccessLogURIClassification,
        handler: @escaping @MainActor @Sendable (AccessLogURIClassification, AVPlayerItemInstanceIdentity) -> Void
    ) throws {
        if failAccessLogObservation { throw AVPlayerItemCoordinatorFailure.capacityExceeded }
        accessLogItem = item
        accessLogClassifier = classify
        accessLogHandler = handler
    }

    @discardableResult
    func emitAccessLogURI(_ uri: URL) -> AccessLogURIClassification? {
        guard let item = accessLogItem, let classify = accessLogClassifier else { return nil }
        let classification = classify(uri)
        accessLogHandler?(classification, item)
        return classification
    }

    func emitClassifiedAccessLogForTesting(_ classification: AccessLogURIClassification) -> Bool {
        guard let item = accessLogItem, let handler = accessLogHandler else { return false }
        handler(classification, item)
        return true
    }

    func constrainPlaybackEnd(to time: ExactMediaTime,
                              item: AVPlayerItemInstanceIdentity) throws {
        guard currentItemIdentity == item else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        constrainedPlaybackEnd = time
    }

    func installNaturalEndTerminalHandler(
        item: AVPlayerItemInstanceIdentity,
        handler: @escaping @MainActor @Sendable (
            AVPlayerNaturalEndTerminalCapability, AVPlayerItemInstanceIdentity
        ) -> Void
    ) throws { _ = handler }

    func consumeNaturalEndTerminal(
        _ capability: AVPlayerNaturalEndTerminalCapability,
        item: AVPlayerItemInstanceIdentity
    ) -> AVPlayerNaturalEndTerminalResult? { nil }

    func emitTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
        timeControlStatus = status
        if status == .paused {
            pausedStatusContinuation?.resume()
            pausedStatusContinuation = nil
        }
        guard let item = currentItemIdentity, let activation = timeControlActivation else { return }
        timeControlHandler?(status, item, activation)
    }

    var directStateCallCount: Int { operations.filter { $0 == .readPausedState }.count }

    func waitForPlayCall() async {
        while playCallCount == 0 { await Task.yield() }
    }

    func waitForPauseCall() async {
        while pauseCallCount == 0 { await Task.yield() }
    }

    func waitForPauseCall(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while pauseCallCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        return pauseCallCount != 0
    }

    func releasePlayCompletion() {
        holdPlayCompletion = false
        playContinuation?.resume(); playContinuation = nil
    }

    func releaseDirectPausedRead(rate: Float, status: AVPlayer.TimeControlStatus) {
        holdDirectPausedRead = false
        let item = currentItemIdentity!
        pausedReadContinuation?.resume(returning: .init(item: item, rate: rate,
                                                        timeControlStatus: status))
        pausedReadContinuation = nil
    }
}

/// Task22 长流在本文件之外复用正式 coordinator；driver 细节仍保持私有，
/// 只返回由同一 prepared timeline 映射出的 N 与实际安装值。
@MainActor
func task22PrepareFinalThroughCoordinator(
    request: AVPlayerItemPreparationRequest,
    evidenceSource: LoopbackAVPlayerPreparationEvidenceSource,
    effectiveEnd: ExactMediaTime
) async throws -> (expected: ExactMediaTime, constrained: ExactMediaTime?) {
    let driver = Task21FakeDriver()
    let coordinator = try AVPlayerItemCoordinator(
        driver: driver, evidenceSource: evidenceSource)
    try coordinator.install(request)
    let prepared = try await coordinator.prepareCurrentItem()
    let expected = try prepared.identity.timelineMappingAuthority
        .playerItemTime(for: effectiveEnd)
    return (expected, driver.constrainedPlaybackEnd)
}

/// Test-only bridge from the real incremental writer fixture into the existing
/// Registry coordinator/driver fixture. All final authority remains server-issued.
@MainActor
struct Task22PausedPrefixResumeFixture {
    let request: AVPlayerItemPreparationRequest
    let source: LoopbackAVPlayerPreparationEvidenceSource
    let prefixHorizon: ExactMediaTime
    let finish: @MainActor (AACPrefixPlaybackMappingReceipt) async throws -> HLSCurrentFinalPublication
    let retire: @MainActor () async throws -> Void
}

@MainActor
func task22VerifyPrefixFinalizesWhilePaused(
    nanosecondCursor: Bool = false,
    make: @MainActor (OutputLifecycleEpoch) async throws -> Task22PausedPrefixResumeFixture
) async throws {
    let driver = Task21FakeDriver()
    let backend = Task21RegistryBackend()
    let graph = try OutputGraphFixture(backendObject: backend)
    backend.configure(identity: graph.lifecycle.backendIdentity, itemGeneration: 19)
    backend.configureNeverInstalledRetirement(driver: driver, lifecycle: graph.lifecycle)
    var reservedFixture: Task22PausedPrefixResumeFixture?
    func activate() async throws -> BackendActivationResult {
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let ticket = try XCTUnwrap(graph.registry.beginOutputActivation(contextNonce: context.contextNonce))
        backend.clearActivationResult()
        guard graph.registry.startOutputActivationOperation(ticket),
              case .succeeded = await graph.registry.joinOutputBackendOperation(ticket) else { return .rejected }
        return try XCTUnwrap(backend.activationResult)
    }
    func run() async throws {
        let fixture = try await make(graph.lifecycle)
        reservedFixture = fixture
        let coordinator = try AVPlayerItemCoordinator(driver: driver, evidenceSource: fixture.source,
            backendPublicationReplacementAuthoritySlot: backend.backendPublicationReplacementAuthoritySlot)
        backend.attach(coordinator, physicalDriver: driver)
        backend.configure(identity: graph.lifecycle.backendIdentity, itemGeneration: fixture.request.item.itemGeneration)
        try coordinator.install(fixture.request)
        let preparation = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(preparation))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(preparation) else {
            throw backend.lastError ?? AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let prepared = try XCTUnwrap(backend.prepared)
        let timeline = prepared.identity.timelineMappingAuthority
        let prefix = try XCTUnwrap(timeline.aacPrefixReceipt)
        XCTAssertNil(timeline.aacEndpointReceipt)
        let target: ExactMediaTime
        if nanosecondCursor {
            let prefixEnd = try timeline.playerItemTime(for: fixture.prefixHorizon)
            let wholeSeconds = prefixEnd.value / Int64(prefixEnd.timescale)
            target = .init(value: wholeSeconds * 1_000_000_000 - 250_000_001,
                           timescale: 1_000_000_000)
        } else {
            target = try timeline.playerItemTime(for: fixture.prefixHorizon.subtracting(
                ExactMediaTime(value: 1, timescale: 4)))
        }
        let targetSource = try timeline.sourceTime(for: target)
        XCTAssertGreaterThanOrEqual(target.value, 0)
        guard case .armed = try await activate() else { throw AVPlayerItemCoordinatorFailure.staleIdentity }
        driver.observedPausedTime = target.cmTime
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
            reason: .pause, at: graph.registry.clock.nowNanoseconds))
        let joined = await graph.registry.joinOutputBackendOperations(owner: owner)
        XCTAssertTrue(joined)
        let stop = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertTrue(graph.registry.startOutputSuspendOperation(stop.task, owner: owner))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(stop.task) else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        let receipt = try XCTUnwrap(backend.quiescenceReceipt)
        XCTAssertEqual(coordinator.capturedPausedCursor(for: receipt)?.time, target)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        let final = try await fixture.finish(prefix)
        XCTAssertGreaterThan(final.publicationSequence, prepared.identity.publicationSequence)
        let itemEnd = try timeline.playerItemTime(for: final.effectivePlaybackHorizon)
        guard try HLSChecked.compare(targetSource, final.effectivePlaybackHorizon) < 0,
              try HLSChecked.compare(final.effectivePlaybackHorizon,
                targetSource.adding(ExactMediaTime(value: 3, timescale: 1))) < 0 else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        if nanosecondCursor {
            XCTAssertEqual(target.timescale, 1_000_000_000)
            XCTAssertThrowsError(try itemEnd.subtracting(target)) {
                XCTAssertEqual($0 as? HLSTimelineError, .arithmeticOverflow)
            }
        }
        let expected = try ExactMediaInterval(start: target, end: itemEnd)
        // Actual SDK ranges can start earlier; their exact final end is the oracle.
        driver.loadedRangesOverride = [try .init(start: ExactMediaTime(value: 0, timescale: 1),
                                                 duration: itemEnd)]
        driver.applySeekToObservedPausedTime = true
        driver.reconnectedPausedTime = try target.adding(ExactMediaTime(value: 1, timescale: 1_000_000)).cmTime
        XCTAssertTrue(graph.registry.finishOutputPause(owner: owner))
        let result = try await activate()
        guard case .armed = result else {
            XCTFail("Authenticated same-rendition finalization while paused must resume the original cursor")
            return
        }
        XCTAssertEqual(driver.requestedSeekTime, target)
        XCTAssertEqual(driver.lastPlayedPausedTime, target)
        XCTAssertEqual(driver.lastRequestedLoadedRange, expected)
        XCTAssertEqual(driver.lastRequestedLoadedRange?.end,
            try timeline.playerItemTime(for: final.effectivePlaybackHorizon))
        XCTAssertEqual(driver.playCallCount, 2)
        XCTAssertEqual(driver.prerollCallCount, 2)
        XCTAssertEqual(driver.operations.filter { $0 == .install }.count, 1)
        XCTAssertTrue(driver.observedPlayheads.allSatisfy { $0.timelineMappingAuthority === timeline })
        XCTAssertNil(timeline.aacEndpointReceipt, "The original prefix mapping must remain unchanged")
    }
    var firstFailure: (any Error)?
    do { try await run() } catch { firstFailure = error }
    driver.observedPlayheads.removeAll()
    backend.discardPreparedObservation()
    do { try await stopAndRetireTask21RegistryOutput(graph: graph, backend: backend) }
    catch { if firstFailure == nil { firstFailure = error } else { XCTFail("Owned cleanup failed: \(error)") } }
    do { try await reservedFixture?.retire() }
    catch { if firstFailure == nil { firstFailure = error } else { XCTFail("Transport retirement failed: \(error)") } }
    if let firstFailure { throw firstFailure }
}

final class Task21PrepareCancellationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancellationPending = false
    private var startedValue = false
    private var cancellationObservedValue = false

    var started: Bool { lock.withLock { startedValue } }
    var cancellationObserved: Bool { lock.withLock { cancellationObservedValue } }
    var hasWaiter: Bool { lock.withLock { continuation != nil } }

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelImmediately = lock.withLock {
                    startedValue = true
                    guard !cancellationPending else { return true }
                    self.continuation = continuation
                    return false
                }
                if cancelImmediately { continuation.resume(throwing: CancellationError()) }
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
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(throwing: AVPlayerItemCoordinatorFailure.staleIdentity)
    }
}

/// 故意只实现协议当前强制的方法，用行为测试证明安全关键方法不得由默认空实现代替。
@MainActor
final class Task21UnsafeDefaultDriver: AVPlayerDriving {
    var disconnectedFromSystemAudio = false
    func setDisconnectedFromSystemAudio(_ disconnected: Bool,
        item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) {
        guard currentItemIdentity == item else { throw .staleIdentity }
        disconnectedFromSystemAudio = disconnected
    }
    var rate: Float = 0
    var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    var currentItemIdentity: AVPlayerItemInstanceIdentity?
    private(set) var playCallCount = 0

    func install(url: URL, identity: AVPlayerItemInstanceIdentity) throws {
        currentItemIdentity = identity
    }

    func waitUntilReady(item: AVPlayerItemInstanceIdentity) async throws
        -> AVPlayerItemInstanceIdentity { item }

    func seek(to time: ExactMediaTime, item: AVPlayerItemInstanceIdentity,
              playhead: PreparedPlayheadIdentity) async throws -> AVPlayerSeekReceipt {
        .init(item: item, playhead: playhead, actualTime: time)
    }

    func waitForLoadedTimeRanges(item: AVPlayerItemInstanceIdentity,
                                 playhead: PreparedPlayheadIdentity,
                                 covering requested: ExactMediaInterval) async throws
        -> AVPlayerLoadedRangeReceipt { .init(item: item, playhead: playhead, requested: requested) }

    func preroll(item: AVPlayerItemInstanceIdentity,
                 playhead: PreparedPlayheadIdentity) async throws -> AVPlayerPrerollReceipt {
        .init(item: item, playhead: playhead, succeeded: true)
    }

    func play(invocation: ControlTaskRegistry.BackendPositiveRateInvocation,
              item: AVPlayerItemInstanceIdentity) async throws {
        guard invocation.performPositiveRateSideEffect({
            playCallCount += 1
            rate = 1
            timeControlStatus = .waitingToPlayAtSpecifiedRate
        }) else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
    }

    func installTimeControlStatusRelay(
        item: AVPlayerItemInstanceIdentity,
        activation: ActivationEpoch,
        handler: @escaping @MainActor @Sendable (
            AVPlayer.TimeControlStatus, AVPlayerItemInstanceIdentity, ActivationEpoch
        ) -> Void
    ) throws { throw AVPlayerItemCoordinatorFailure.staleIdentity }
    func installAccessLogURIObservation(
        item: AVPlayerItemInstanceIdentity,
        classify: @escaping @Sendable (URL) -> AccessLogURIClassification,
        handler: @escaping @MainActor @Sendable (AccessLogURIClassification, AVPlayerItemInstanceIdentity) -> Void
    ) throws {}

    func cancelPendingPrerolls(item: AVPlayerItemInstanceIdentity) {}
    func pause(item: AVPlayerItemInstanceIdentity) {
        rate = 0
        timeControlStatus = .paused
    }
    func waitUntilPaused(item: AVPlayerItemInstanceIdentity) async throws {
        guard timeControlStatus == .paused else {
            throw AVPlayerItemCoordinatorFailure.directPauseNotConfirmed
        }
    }
    func directState(item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) -> AVPlayerDirectState {
        .init(item: item, rate: rate, timeControlStatus: timeControlStatus)
    }
    func replaceCurrentItemWithNil(item: AVPlayerItemInstanceIdentity) {
        if currentItemIdentity == item { currentItemIdentity = nil }
    }
    func removeObservers(item: AVPlayerItemInstanceIdentity) {}
    func preparationFenceReached(_ fence: AVPlayerPreparationFence,
                                 item: AVPlayerItemInstanceIdentity) {}
    func constrainPlaybackEnd(to time: ExactMediaTime,
                              item: AVPlayerItemInstanceIdentity) throws {}
    func installNaturalEndTerminalHandler(
        item: AVPlayerItemInstanceIdentity,
        handler: @escaping @MainActor @Sendable (
            AVPlayerNaturalEndTerminalCapability, AVPlayerItemInstanceIdentity
        ) -> Void
    ) throws { _ = handler }
    func consumeNaturalEndTerminal(
        _ capability: AVPlayerNaturalEndTerminalCapability,
        item: AVPlayerItemInstanceIdentity
    ) -> AVPlayerNaturalEndTerminalResult? { nil }
}

final class Task21FakeEvidenceSource: AVPlayerPreparationEvidenceProviding, @unchecked Sendable {
    func reservePausedResumeCoverage(_ scope: AVPlayerPausedResumeScope) throws
        -> LoopbackPausedResumeCoverage {
        try source.reservePausedResumeCoverage(scope)
    }

    func awaitPausedResumeCoverage(_ coverage: LoopbackPausedResumeCoverage) async throws {
        try await source.awaitPausedResumeCoverage(coverage)
    }

    func revalidatePausedResumeCoverage(_ coverage: LoopbackPausedResumeCoverage) throws {
        try source.revalidatePausedResumeCoverage(coverage)
    }

    enum ReadinessIdentityMutation { case none, url, generation, sequence }
    var readinessIdentityMutation: ReadinessIdentityMutation = .none
    private let source: LoopbackAVPlayerPreparationEvidenceSource
    var mutation: Task21PrepareMutation = .none
    var completedRenditions: [AudioRenditionIdentity] = [.init(rawValue: 2)] {
        didSet { publicationEventHandler?(publicationSequence) }
    }
    var masterPlaylistCompleted = true
    var videoParticipantCount = 1
    private(set) var observedPlayheads: [PreparedPlayheadIdentity] = []
    func discardObservedPlayheads() { observedPlayheads.removeAll() }
    var deferCoverageUntilAwaited = false
    private(set) var awaitedCoverageCount = 0
    private var publicationEventHandler: (@Sendable (UInt64) -> Void)?
    private let publicationSequence: UInt64
    private let diagnosticPhases: Bool

    init(source: LoopbackAVPlayerPreparationEvidenceSource,
         publicationSequence: UInt64, diagnosticPhases: Bool = false) {
        self.source = source
        self.publicationSequence = publicationSequence
        self.diagnosticPhases = diagnosticPhases
    }

    func installCompletedPublicationEventHandler(
        _ handler: @escaping @Sendable (UInt64) -> Void
    ) {
        publicationEventHandler = handler
        source.installCompletedPublicationEventHandler(handler)
    }

    func installRenditionSelectionEventHandler(
        _ handler: @escaping @Sendable (LoopbackAudioMediaSelectionCapability) -> Void
    ) { source.installRenditionSelectionEventHandler(handler) }

    func currentAudioSelectionCapability(itemURL: URL,
                                         item: AVPlayerItemInstanceIdentity,
                                         publicationSequence: UInt64)
        -> LoopbackAudioMediaSelectionCapability? {
        source.currentAudioSelectionCapability(
            itemURL: itemURL, item: item,
            publicationSequence: publicationSequence)
    }

    func classifyAccessLogURI(_ uri: URL,
                              itemURL: URL,
                              item: AVPlayerItemInstanceIdentity,
                              publicationSequence: UInt64,
                              selected: AudioRenditionIdentity?)
        -> AccessLogURIClassification {
        source.classifyAccessLogURI(uri, itemURL: itemURL, item: item,
                                    publicationSequence: publicationSequence,
                                    selected: selected)
    }

    func consumeLatestCompletedPublication(itemURL: URL,
                                           item: AVPlayerItemInstanceIdentity)
        -> AVPlayerCompletedPublicationReadiness? {
        // 这个 fake 的 mutation 必须经过与指定 publication 相同的 production
        // capability 消费路径；直接转发 source.latest 会绕过 completedRenditions，
        // 让“play await 期间 publication 改变”的夹具仍返回旧快照。
        consumeCompletedPublication(itemURL: itemURL, item: item,
                                    publicationSequence: publicationSequence)
    }

    func consumeCompletedPublication(itemURL: URL,
                                     item: AVPlayerItemInstanceIdentity,
                                     publicationSequence: UInt64)
        -> AVPlayerCompletedPublicationReadiness? {
        guard mutation != .missingRendition, mutation != .headOnly,
              mutation != .incompleteBody, mutation != .wrongDigest else { return nil }
        guard let base = source.consumeCompletedPublication(
            itemURL: itemURL, item: item,
            publicationSequence: publicationSequence) else { return nil }
        let generation = mutation == .wrongItemGeneration || readinessIdentityMutation == .generation
            ? item.itemGeneration + 1 : item.itemGeneration
        let baseAudio = base.participants.filter { $0.mediaType == .audio }
        var participants = completedRenditions.enumerated().map { index, rendition in
            if let exact = baseAudio.first(where: { $0.renditionIdentity == rendition }) {
                return exact
            }
            return AVPlayerCompletedParticipantReadiness(
                participantID: UInt64(index + 20), renditionIdentity: rendition,
                mediaType: .audio,
                mediaPlaylistSnapshotIdentity: Task21Fixtures.playlistSnapshotIdentity,
                initializationBodyCompleted: true, mediaBodyCompleted: true)
        }
        let baseVideo = base.participants.filter { $0.mediaType == .video }
        for ordinal in 0..<videoParticipantCount {
            if baseVideo.indices.contains(ordinal) {
                participants.insert(baseVideo[ordinal], at: ordinal)
            } else {
                participants.insert(.init(participantID: UInt64(ordinal + 100),
                    renditionIdentity: .init(rawValue: UInt64(101 + ordinal)),
                    mediaType: .video,
                    mediaPlaylistSnapshotIdentity: Task21Fixtures.proofIdentity,
                    initializationBodyCompleted: true, mediaBodyCompleted: true), at: ordinal)
            }
        }
        return .init(itemURL: readinessIdentityMutation == .url ? itemURL.appendingPathComponent("旧身份") : itemURL,
            itemGeneration: generation,
            publicationSequence: readinessIdentityMutation == .sequence ? publicationSequence + 1 : publicationSequence,
            masterPlaylistCompleted: masterPlaylistCompleted,
            participants: participants,
            audioSelectionCapability: base.audioSelectionCapability)
    }

    func verifiedCoverage(
        context: LoopbackCoverageContext,
        requested: FMP4PresentationRange
    ) throws -> AVPlayerVerifiedCoverage? {
        observedPlayheads.append(context.preparedPlayheadIdentity)
        guard !deferCoverageUntilAwaited else { return nil }
        guard mutation != .headOnly, mutation != .incompleteBody,
              mutation != .wrongDigest,
              let base = try source.verifiedCoverage(
                context: context, requested: requested) else { return nil }
        let duration = mutation == .shortCoverage
            ? Task21Fixtures.time(2.999) : base.presentationRange.duration
        let range = try FMP4PresentationRange(
            start: base.presentationRange.start, duration: duration)
        let dependencies = base.dependencies.map {
            AVPlayerCoverageDependencyEvidence(
                mediaEpoch: mutation == .wrongMediaEpoch ? 999 : $0.mediaEpoch,
                epochProofIdentity: $0.epochProofIdentity,
                segmentReceiptIdentity: $0.segmentReceiptIdentity,
                initializationBackingIdentity: $0.initializationBackingIdentity,
                mediaBackingIdentity: $0.mediaBackingIdentity,
                initializationBodyCompleted: $0.initializationBodyCompleted,
                mediaBodyCompleted: $0.mediaBodyCompleted)
        }
        return AVPlayerVerifiedCoverage(
            preparedPlayheadIdentity: base.preparedPlayheadIdentity,
            observedRenditionSetReceiptIdentity:
                base.observedRenditionSetReceiptIdentity,
            renditionIdentity: base.renditionIdentity,
            itemGeneration: base.itemGeneration,
            presentationRange: range,
            dependencies: .init(explicit: dependencies))
    }

    func awaitCoverageReadiness(
        contexts: [LoopbackCoverageContext],
        requested: FMP4PresentationRange
    ) async throws {
        guard deferCoverageUntilAwaited else { return }
        awaitedCoverageCount += contexts.count
        deferCoverageUntilAwaited = false
        await Task.yield()
    }

    func consumePlayerItemTimelineMapping(
        endpointAuthority: AACEffectiveEndpointAuthority?,
        itemURL: URL,
        item: AVPlayerItemInstanceIdentity,
        publicationSequence: UInt64,
        selection: LoopbackAudioMediaSelectionCapability?
    ) async throws -> PlayerItemTimelineMappingAuthority? {
        guard mutation != .noCommonBoundary else { return nil }
        task21FixturePhase("prepare.timeline.begin", enabled: diagnosticPhases)
        if diagnosticPhases {
            traceTimelinePrerequisites(endpointAuthority: endpointAuthority,
                itemURL: itemURL, item: item, publicationSequence: publicationSequence,
                selection: selection)
        }
        let result = try await source.consumePlayerItemTimelineMapping(
            endpointAuthority: endpointAuthority,
            itemURL: itemURL,
            item: item,
            publicationSequence: publicationSequence,
            selection: selection)
        task21FixturePhase("prepare.timeline.returned", enabled: diagnosticPhases)
        return result
    }

    /// Synchronous, read-only views leave no additional authority root across
    /// the mapping await. Do not call consume/freeze or populate a missing cache.
    private func traceTimelinePrerequisites(
        endpointAuthority: AACEffectiveEndpointAuthority?, itemURL: URL,
        item: AVPlayerItemInstanceIdentity, publicationSequence: UInt64,
        selection: LoopbackAudioMediaSelectionCapability?
    ) {
        let current = source.currentAudioSelectionCapability(itemURL: itemURL,
            item: item, publicationSequence: publicationSequence)
        let completed = source.retainedCompletedPublicationEvidence()
        print("TASK21_TIMELINE_FACTS publication=\(publicationSequence) selectionPresent=\(selection != nil) currentSelectionPresent=\(current != nil) sameSelection=\(selection === current) cachedCompleted=\(completed != nil) endpointPresent=\(endpointAuthority != nil)")
        guard let completed, let endpointAuthority else { return }
        let receipt = endpointAuthority.receipt
        let terminal = receipt.terminalMedia
        let participant = completed.participants.first {
            $0.participantID == receipt.binding.publicationParticipantID.rawValue
                && $0.renditionIdentity == receipt.binding.renditionIdentity
                && $0.mediaType == .audio
        }
        let advertised = LoopbackCompletedResourceCollection(owner: completed.preparationOwner,
            participantID: receipt.binding.publicationParticipantID.rawValue, mode: 1)
        let terminalAdvertised = advertised.contains {
            $0.key == terminal.key && $0.backingIdentity == terminal.backingIdentity
        }
        let terminalCompleted = participant?.completedMedia.contains {
            $0.key == terminal.key && $0.backingIdentity == terminal.backingIdentity
        } ?? false
        let preflight: String
        do {
            _ = try AVPlayerAACEndpointValidator.preflight(authority: endpointAuthority,
                completedPublication: completed)
            preflight = "ready"
        } catch let failure as AVPlayerAACEndpointValidationFailure {
            switch failure {
            case .authorityAlreadyConsumed: preflight = "authorityAlreadyConsumed"
            case .identityMismatch: preflight = "identityMismatch"
            case .incompleteHTTPBody: preflight = "incompleteHTTPBody"
            case .invalidTrim: preflight = "invalidTrim"
            case .effectiveEndMismatch: preflight = "effectiveEndMismatch"
            }
        } catch {
            preflight = "otherFixedFailure"
        }
        print("TASK21_TIMELINE_ENDPOINT cachedPublication=\(completed.publicationSequence) participantPresent=\(participant != nil) advertisedMediaCount=\(advertised.count) completedMediaCount=\(participant?.completedMedia.count ?? 0) authorityMediaCount=\(endpointAuthority.media.count) terminalSequence=\(terminal.key.logicalSequence) terminalAdvertised=\(terminalAdvertised) terminalCompleted=\(terminalCompleted) preflight=\(preflight)")
    }
}

/// A controllable KVO subject for wait-slot ownership tests, not an AVPlayer item.
final class NativeTrackWaitKVOProbe: NSObject, @unchecked Sendable {
    @objc dynamic var value = 0
}

final class NativeTrackWaitCallbackCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func record() { lock.withLock { count += 1 } }
}

final class FinalLockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.withLock { storage } }
    func set() { lock.withLock { storage = true } }
}

final class FinalNaturalEndDeadlineReceiver: PlaybackNaturalEndDeadlineReceiving, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID] = []
    var identities: [UUID] { lock.withLock { values } }
    func naturalEndDeadlineFired(identity: UUID) { lock.withLock { values.append(identity) } }
}

/// 首job只有原Registry join这一条异步调用；返回执行器即已悬挂于未结束的runner。
final class Task21JoinExecutor: TaskExecutor, @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.vplayer.tests.original-join")
    private let firstJobSuspended: XCTestExpectation
    private var first = true
    init(firstJobSuspended: XCTestExpectation) { self.firstJobSuspended = firstJobSuspended }
    func enqueue(_ job: UnownedJob) {
        queue.async { [self] in
            job.runSynchronously(on: asUnownedTaskExecutor())
            if first { first = false; firstJobSuspended.fulfill() }
        }
    }
}

func task21JoinOriginal(registry: ControlTaskRegistry, ticket: ControlTaskTicket,
                                executor: Task21JoinExecutor) -> Task<PlaybackBackendOperationResult, Never> {
    Task(executorPreference: executor) { await registry.joinOutputBackendOperation(ticket) }
}

actor Task21FactoryStartBarrier {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func arrive() async {
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
            if waiting.count == 8 {
                let ready = waiting
                waiting.removeAll()
                ready.forEach { $0.resume() }
            }
        }
    }
}

final class FinalLockedSeekCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool?
    var value: Bool? { lock.withLock { storage } }
    func resolve(_ finished: Bool) { lock.withLock { storage = finished } }
}

/// 只控制 production 第二次 direct read 的 deadline；两次读取仍由
/// `SystemAVPlayerDriver` 对同一真实 AVPlayer 执行。
final class FinalManualAVPlayerDeadlineScheduler:
    AVPlayerWaitDeadlineScheduling, @unchecked Sendable {
    private struct Entry {
        let identity: UUID
        let handler: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    var activeSlotCount: Int { lock.withLock { entries.count } }
    var nextIdentity: UUID? { lock.withLock { entries.first?.identity } }

    // Retain the real scheduled callback to model a delivery already copied by
    // the timer before cancellation; do not manufacture a new deadline identity.
    func retainNextCallback() -> (@Sendable () -> Void)? {
        lock.withLock { entries.first?.handler }
    }

    func schedule(after seconds: TimeInterval,
                  handler: @escaping @Sendable () -> Void) -> UUID? {
        _ = seconds
        let identity = UUID()
        return lock.withLock {
            guard entries.count < 4 else { return nil }
            entries.append(.init(identity: identity, handler: handler))
            return identity
        }
    }

    func cancel(_ identity: UUID) {
        lock.withLock { entries.removeAll { $0.identity == identity } }
    }

    @discardableResult
    func fireNext() -> Bool {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            guard !entries.isEmpty else { return nil }
            return entries.removeFirst().handler
        }
        handler?()
        return handler != nil
    }

    func occupyAllSlots() -> [UUID] {
        (0..<4).compactMap { _ in schedule(after: 20, handler: {}) }
    }
}

@MainActor
final class Task21AuthorityEventSink {
    var handler: (@MainActor () -> Void)?
}

func task21FixturePhase(_ phase: String, enabled: Bool) {
    if enabled { print("TASK21_FIXTURE_PHASE \(phase)") }
}

/// 轻量 Coordinator 单元夹具仍用 fake driver 控制竞态，但 publication、selection 与
/// timeline authority 必须来自同一真实 Loopback socket/send-terminal 链。
final class Task21HarnessAuthorityFixture: @unchecked Sendable {
    let server: LoopbackHTTPServer
    let source: LoopbackAVPlayerPreparationEvidenceSource
    let request: AVPlayerItemPreparationRequest
    private let publication: Task21RealHLSHarness
    private let endpointAuthority: AACEffectiveEndpointAuthority?
    private let diagnosticPhases: Bool

    private init(server: LoopbackHTTPServer,
                 source: LoopbackAVPlayerPreparationEvidenceSource,
                 request: AVPlayerItemPreparationRequest,
                 publication: Task21RealHLSHarness,
                 endpointAuthority: AACEffectiveEndpointAuthority?,
                 diagnosticPhases: Bool) {
        self.server = server
        self.source = source
        self.request = request
        self.publication = publication
        self.endpointAuthority = endpointAuthority
        self.diagnosticPhases = diagnosticPhases
    }

    static func make(lifecycle: OutputLifecycleEpoch,
                     audioOnly: Bool,
                     itemGeneration: UInt64 = 19,
                     completeMediaBodies: Bool = true,
                     startupPrefix: Bool = false,
                     advanceBeforeInitialHTTP: Bool = false,
                     omitInitialInitializationBodies: Bool = false,
                     diagnosticPhases: Bool = false) async throws -> Task21HarnessAuthorityFixture {
        task21FixturePhase("aac.seed.begin", enabled: diagnosticPhases)
        let seed = try await Task21RealAACSeed.make(
            itemGeneration: itemGeneration, outputLifecycleEpoch: lifecycle,
            retainRenditionBinding: startupPrefix && audioOnly)
        task21FixturePhase("aac.seed.ready", enabled: diagnosticPhases)
        let avSeed = audioOnly ? nil : try await Task21RealAVSeed.make(
            audio: seed, diagnosticPhases: diagnosticPhases)
        task21FixturePhase("av.seed.ready", enabled: diagnosticPhases)
        let box = FinalLockedValue<Task21RealHLSHarness>()
        task21FixturePhase("listener.begin", enabled: diagnosticPhases)
        let server = try await LoopbackHTTPSessionFactory().start(
            itemGeneration: itemGeneration, now: { 0 }, logger: { _ in },
            responseFailure: { _, _ in }
        ) { token in
            let publication = try Task21RealHLSHarness(
                token: token, seed: seed, avSeed: avSeed,
                endList: audioOnly && !startupPrefix, startupPrefix: startupPrefix,
                itemGeneration: itemGeneration)
            box.value = publication
            return LoopbackPreparedPublication(
                store: publication.store,
                declaration: publication.declaration,
                snapshot: try XCTUnwrap(publication.publisher.visible))
        }
        task21FixturePhase("listener.ready", enabled: diagnosticPhases)
        let publication = try XCTUnwrap(box.value)
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle, itemGeneration: itemGeneration)
        let bundle = try LoopbackAVPlayerPreparationBundle(
            evidenceSource: source, item: item)
        if advanceBeforeInitialHTTP {
            precondition(audioOnly && startupPrefix)
            try await publication.advanceStartupPrefix()
        }
        let snapshot = try XCTUnwrap(publication.publisher.visible)
        if advanceBeforeInitialHTTP {
            XCTAssertGreaterThan(snapshot.publicationSequence, bundle.request.publicationSequence)
            XCTAssertNil(source.preparationPublicationBasis(itemURL: bundle.request.itemURL,
                item: item, publicationSequence: bundle.request.publicationSequence))
        }
        var urls = [bundle.request.itemURL]
        let participantIDs: [UInt64]
        if let direct = bundle.request.directAudioOnlyRendition {
            participantIDs = [direct.rawValue]
        } else {
            participantIDs = snapshot.participantVector.map(\.participantID)
            urls += try snapshot.participantVector.map { entry in
                let path = try entry.declaration.playlistURI(
                    participantID: entry.participantID)
                return try XCTUnwrap(URL(string: path,
                    relativeTo: server.baseURL)?.absoluteURL)
            }
        }
        for participantID in participantIDs {
            let media = try XCTUnwrap(snapshot.media[participantID])
            let resources = (omitInitialInitializationBodies ? [] : media.initializationResources)
                + (completeMediaBodies ? media.resources : [])
            urls += try resources.map { key in
                try XCTUnwrap(URL(string: server.path(for: key),
                                  relativeTo: server.baseURL)?.absoluteURL)
            }
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for (index, url) in urls.enumerated() {
            task21FixturePhase("http.\(index).begin", enabled: diagnosticPhases)
            let (body, response) = try await session.data(from: url)
            task21FixturePhase("http.\(index).returned", enabled: diagnosticPhases)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200, !body.isEmpty else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
        }
        if completeMediaBodies {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            _ = try await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
                server.currentAudioSelectionCapability(
                    itemGeneration: itemGeneration,
                    publicationSequence: snapshot.publicationSequence
                ) != nil
            }
            _ = deadline
            guard server.currentAudioSelectionCapability(
                itemGeneration: itemGeneration,
                publicationSequence: snapshot.publicationSequence
            ) != nil else {
                // Read-only failure facts distinguish missing HTTP evidence from
                // admission pressure. These separate snapshots do not reserve or
                // consume publication/selection authority.
                print("TASK21_MEMBERSHIP_FAILURE \(server.preparationSelectionDiagnostics(publicationSequence: snapshot.publicationSequence))")
                let requests = server.acceptedGETSnapshot()
                let history = server.preparationHistoryFactCounts
                let usage = server.usage
                let resourceBytes = PlaybackResourceContextLedger.shared.chargedBytes
                print("TASK21_SELECTION_FAILURE resourceBytes=\(resourceBytes) "
                    + "soft=\(PlaybackResourceContextLedger.softBytes) "
                    + "hard=\(PlaybackResourceContextLedger.hardBytes) "
                    + "playlistGETs=\(requests.playlistCount) "
                    + "initializationGETs=\(requests.initializationCount) "
                    + "mediaGETs=\(requests.mediaCount) "
                    + "historyAuthorities=\(history.authorities) "
                    + "historyResources=\(history.resources) "
                    + "historySelections=\(history.selections) "
                    + "connections=\(usage.connections) responses=\(usage.activeResponses) "
                    + "sdkCallbackSlots=\(AVPlayerSDKCallbackLease.occupiedCount)")
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
            task21FixturePhase("selection.ready", enabled: diagnosticPhases)
        } else {
            XCTAssertNil(server.currentAudioSelectionCapability(
                itemGeneration: itemGeneration,
                publicationSequence: snapshot.publicationSequence),
                "Playlist and initialization bodies cannot select an audio rendition")
        }
        let timelineEndpoint: AACEffectiveEndpointAuthority?
        if startupPrefix {
            timelineEndpoint = nil
        } else if let avSeed {
            timelineEndpoint = avSeed.audioRenditionBinding.endpointAuthority
        } else {
            timelineEndpoint = seed.endpointAuthority
        }
        return .init(server: server, source: source,
                     request: bundle.request, publication: publication,
                     endpointAuthority: timelineEndpoint,
                     diagnosticPhases: diagnosticPhases)
    }

    func publishUnrelatedPausedSourceFailure(excluding requested: FMP4PresentationRange) async throws {
        let snapshot = try XCTUnwrap(publication.publisher.visible)
        let media = try XCTUnwrap(snapshot.media[2])
        let key = try XCTUnwrap(media.resources.last { key in
            guard let map = publication.store.decodeCoverageMap(for: key) else { return false }
            return map.samples.allSatisfy {
                CMTimeCompare($0.presentationRange.end.cmTime, requested.start.cmTime) <= 0
                    || CMTimeCompare($0.presentationRange.start.cmTime, requested.end.cmTime) >= 0
            }
        })
        let before = try XCTUnwrap(server.completedEvidence(for: key))
        XCTAssertTrue(before.isComplete)
        XCTAssertGreaterThanOrEqual(before.sealedBodyLength, 64)
        let url = try XCTUnwrap(URL(string: server.path(for: key), relativeTo: server.baseURL)?.absoluteURL)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // Initial full-body completion plus 64 distinct byte responses reaches
        // the real bounded HTTP evidence terminal, without poisoning target maps.
        for offset in 0..<64 {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("bytes=\(offset)-\(offset)", forHTTPHeaderField: "Range")
            let (_, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        }
        _ = try await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
            server.completedEvidence(for: key)?.evidence == .capacityExceeded
        }
        XCTAssertEqual(server.completedEvidence(for: key)?.evidence, .capacityExceeded)
        _ = server.acceptedGETSnapshot() // Join the server lane after recording the terminal.
        let (_, response) = try await session.data(from: request.itemURL)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200,
            "Publication termination is latched even while the server remains open")
    }

    func pausedFinalPublication() throws -> HLSCurrentFinalPublication {
        let snapshot = try XCTUnwrap(publication.publisher.visible)
        let media = try XCTUnwrap(snapshot.media[2])
        XCTAssertTrue(media.isFinal)
        XCTAssertTrue(media.text.hasSuffix("#EXT-X-ENDLIST\n"))
        let value = try XCTUnwrap(publication.store.currentFinalPublication(
            matching: publication.seed.endpoint.binding))
        XCTAssertEqual(value.publicationSequence, snapshot.publicationSequence)
        XCTAssertEqual(value.effectivePlaybackHorizon, media.effectivePlaybackHorizon)
        return value
    }

    func retirePausedFinalParticipant() {
        publication.store.retireParticipants([2])
        XCTAssertNil(publication.store.currentFinalPublication(matching: publication.seed.endpoint.binding))
    }

    func advancePausedPrefixAndCompleteBodies() async throws
        -> (sequence: UInt64, horizon: ExactMediaTime, isFinal: Bool) {
        try publication.assertStartupPrefix()
        let oldSequence = try XCTUnwrap(publication.publisher.visible?.publicationSequence)
        try await publication.advanceStartupPrefix()
        let snapshot = try XCTUnwrap(publication.publisher.visible)
        let media = try XCTUnwrap(snapshot.media[2])
        XCTAssertGreaterThan(snapshot.publicationSequence, oldSequence)
        XCTAssertFalse(media.isFinal)
        let resources = media.initializationResources + media.resources
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var urls = [request.itemURL]
        urls += try resources.map {
            try XCTUnwrap(URL(string: server.path(for: $0), relativeTo: server.baseURL)?.absoluteURL)
        }
        for url in urls {
            let (body, response) = try await session.data(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertFalse(body.isEmpty)
        }
        _ = try await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
            resources.allSatisfy { server.completedEvidence(for: $0)?.isComplete == true }
        }
        XCTAssertTrue(resources.allSatisfy { server.completedEvidence(for: $0)?.isComplete == true },
            "These must be actual completed server HTTP bodies, not publication metadata")
        return (snapshot.publicationSequence, try XCTUnwrap(media.effectivePlaybackHorizon), media.isFinal)
    }

    func assertLiveAVPrefixPrerequisites(file: StaticString = #filePath, line: UInt = #line) throws {
        let avSeed = try XCTUnwrap(publication.avSeed, file: file, line: line)
        let snapshot = try XCTUnwrap(publication.publisher.visible, file: file, line: line)
        let binding = avSeed.audioRenditionBinding
        let participantID = binding.publicationParticipantID.rawValue
        let audio = try XCTUnwrap(snapshot.media[participantID], file: file, line: line)
        XCTAssertTrue(snapshot.aacRenditionBindings[participantID] === binding, file: file, line: line)
        XCTAssertNil(binding.finalWriterReceipt, file: file, line: line)
        XCTAssertNil(binding.endpointAuthority, file: file, line: line)
        XCTAssertFalse(audio.text.hasSuffix("#EXT-X-ENDLIST\n"), file: file, line: line)
        XCTAssertFalse(audio.resources.contains(avSeed.endpointAuthority.receipt.terminalMedia.key),
            "this regression must retain an unpublished final tail", file: file, line: line)
    }

    func shutdown() {
        _ = finalWaitUntil(timeout: 2) {
            server.usage.connections == 0 && server.usage.activeResponses == 0
        }
        source.retirePreparation()
        let ticket = server.closeAdmission()
        try? server.drain(cleanupTicket: ticket)
        try? server.retire(cleanupTicket: ticket)
    }

    func retireTransportAwaitingCompletion() async throws {
        source.retirePreparation()
        let ticket = server.closeAdmission()
        _ = try await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
            server.usage.connections == 0 && server.usage.activeResponses == 0
                && FrozenPreparationOwner.activeHistoryServer !== server
        }
        guard server.usage.connections == 0, server.usage.activeResponses == 0,
              FrozenPreparationOwner.activeHistoryServer !== server else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        try server.drain(cleanupTicket: ticket)
        try server.retire(cleanupTicket: ticket)
        XCTAssertEqual(server.usage.distinctBackingBytes, 0)
        XCTAssertEqual(server.usage.parserAndStagingBytes, 0)
    }

    func makePreparedPlayhead() async throws -> PreparedPlayheadIdentity {
        let readiness = try XCTUnwrap(source.consumeCompletedPublication(
            itemURL: request.itemURL, item: request.item,
            publicationSequence: request.publicationSequence))
        let selection = try XCTUnwrap(readiness.audioSelectionCapability)
        task21FixturePhase("timeline.begin", enabled: diagnosticPhases)
        let consumedTimeline = try await source.consumePlayerItemTimelineMapping(
            endpointAuthority: endpointAuthority,
            itemURL: request.itemURL,
            item: request.item,
            publicationSequence: request.publicationSequence,
            selection: selection)
        task21FixturePhase("timeline.returned", enabled: diagnosticPhases)
        let timeline = try XCTUnwrap(consumedTimeline)
        let lead = ExactMediaTime(value: 3, timescale: 1)
        let mediaTime = try XCTUnwrap(
            try timeline.mapping.latestBoundary(withLead: lead))
        return PreparedPlayheadIdentity(
            outputLifecycleEpoch: request.item.outputLifecycleEpoch,
            itemGeneration: request.item.itemGeneration,
            publicationSequence: request.publicationSequence,
            mediaTime: mediaTime,
            playerItemTime: try timeline.playerItemTime(for: mediaTime),
            seekNonce: 1,
            renditionSelectionSlotNonce: 2,
            audioSelectionCapability: selection,
            timelineMappingAuthority: timeline)
    }

    deinit { shutdown() }
}

/// Owns one ordinary test fixture through async teardown. Alias-retention tests
/// continue using their explicit raw fixture lifetimes.
@MainActor
final class Task21OwnedTestHarness {
    private var harness: Task21Harness?
    private weak var registry: ControlTaskRegistry?
    private weak var backend: Task21RegistryBackend?
    private weak var coordinator: AVPlayerItemCoordinator?
    private let resourceBaseline: Int
    private let constructedResourceBytes: Int

    init(_ harness: Task21Harness, resourceBaseline: Int) {
        self.harness = harness
        registry = harness.graph.registry
        backend = harness.backend
        coordinator = harness.coordinator
        self.resourceBaseline = resourceBaseline
        constructedResourceBytes = PlaybackResourceContextLedger.shared.chargedBytes
    }

    func tearDown(file: StaticString = #filePath, line: UInt = #line) async throws {
        do { try await releaseOwnedHarness() }
        catch {
            reportFailure(phase: "owned_shutdown")
            throw error
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (registry != nil || backend != nil || coordinator != nil
               || PlaybackResourceContextLedger.shared.chargedBytes != resourceBaseline),
              ContinuousClock.now < deadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        let resourceBytes = PlaybackResourceContextLedger.shared.chargedBytes
        if registry != nil || backend != nil || coordinator != nil
            || resourceBytes != resourceBaseline {
            reportFailure(phase: "after_owned_join")
        }
        XCTAssertNil(registry, "The original registered runner must release its registry",
                     file: file, line: line)
        XCTAssertNil(backend, file: file, line: line)
        XCTAssertNil(coordinator, file: file, line: line)
        XCTAssertEqual(resourceBytes, resourceBaseline,
            "Exact fixture resource charges must return after the owned retirement joins",
            file: file, line: line)
    }

    func tearDownFailedTransport() async throws {
        guard let harness else { return }
        // Attempt the original owned terminal cleanup with the mismatch intact.
        // Its failure cannot issue a valid quiescence or retirement proof.
        await XCTAssertThrowsErrorAsync(try await harness.shutdown())
        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
        XCTAssertNil(harness.backend.quiescenceReceipt)
        XCTAssertNil(harness.backend.lastRetiredEpoch)
        try await harness.retireFailedTestTransport()
        self.harness = nil
    }

    func tearDownCallerForgedTransport() async throws {
        try await releaseCallerForgedHarness()
        try await tearDown()
    }

    private func releaseCallerForgedHarness() async throws {
        guard let harness else { return }
        if harness.backend.returnCallerForgedQuiescence {
            try await harness.retireCallerForgedTestTransport()
        } else {
            // Setup can fail before the fault is enabled. Only that ordinary
            // path may use its real successful quiescence/retirement proof.
            try await harness.shutdown()
        }
        self.harness = nil
    }

    private func releaseOwnedHarness() async throws {
        // Existing shutdown upgrades the exact owner, releases its retirement
        // gate, and joins the original task. Only success permits dropping it.
        try await harness?.shutdown()
        harness = nil
    }

    private func reportFailure(phase: String) {
        print("TASK21_OWNER_RETIREMENT_FAILURE phase=\(phase) "
            + "baseline=\(resourceBaseline) constructed=\(constructedResourceBytes) "
            + "actual=\(PlaybackResourceContextLedger.shared.chargedBytes) "
            + "registryAlive=\(registry != nil) backendAlive=\(backend != nil) "
            + "coordinatorAlive=\(coordinator != nil)")
    }
}

/// Production backend/controller assembly with genuine loopback publication and
/// retirement, substituting only the native player's observable clock/status.
@MainActor
final class WatchdogPlaybackFactory: PlaybackBackendFactory {
    private(set) var drivers: [Task21FakeDriver] = []
    private(set) weak var coordinator: AVPlayerItemCoordinator?
    private(set) var builder: WatchdogPlaybackBundleBuilder?
    private(set) var sourceAACBuilder: SourceAACCoordinatorBundleBuilder?
    private let usesSourceAAC: Bool
    let sourceAACDiagnostics: SourceAACFixtureDiagnostics?
    init(sourceAAC: Bool = false, sourceAACAttempt: Int = 1) {
        usesSourceAAC = sourceAAC
        sourceAACDiagnostics = sourceAAC ? SourceAACFixtureDiagnostics(attempt: sourceAACAttempt) : nil
    }
    private(set) var maximumAudibleOutputs = 0
    var driver: Task21FakeDriver? { drivers.last }

    nonisolated func makeBackend(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity,
        tuning: PlaybackTuning, channelID: String, url: URL,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws -> any PlaybackBackend {
        try await build(kind: kind, identity: identity, eventSink: eventSink)
    }

    private func build(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) throws -> any PlaybackBackend {
        guard kind == .hlsAVPlayer else {
            return TrackingPlaybackBackend(identity: identity, kind: kind, harness: nil)
        }
        let driver = Task21FakeDriver()
        driver.observedPlaybackTime = Task21Fixtures.time(0)
        driver.beforePositiveRateSideEffect = { [weak self, weak driver] _ in
            guard let self, let driver else { return }
            let others = self.drivers.filter { $0 !== driver && $0.rate > 0 }.count
            self.maximumAudibleOutputs = max(self.maximumAudibleOutputs, others + 1)
        }
        drivers.append(driver)
        let builder: any HLSOutputItemBundleBuilding
        if usesSourceAAC {
            let source = SourceAACCoordinatorBundleBuilder(diagnostics: sourceAACDiagnostics)
            sourceAACBuilder = source; builder = source
        } else {
            let ordinary = WatchdogPlaybackBundleBuilder(eventSink: eventSink, resetClock: {
                await MainActor.run { driver.observedPlaybackTime = Task21Fixtures.time(0) }
            }, releaseHistory: {
                await MainActor.run { driver.observedPlayheads.removeAll() }
            })
            self.builder = ordinary; builder = ordinary
        }
        let slot = ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot()
        return HLSAVPlayerPlaybackBackend(identity: identity, bundleBuilder: builder,
            presentationContext: AVPlayerPresentationContext(player: AVPlayer()),
            coordinatorFactory: { [weak self] replacement in
                try await MainActor.run {
                    let coordinator = try AVPlayerItemCoordinator(driver: driver,
                        evidenceSource: replacement.evidenceSource,
                        backendPublicationReplacementAuthoritySlot: slot)
                    self?.coordinator = coordinator
                    return coordinator
                }
            }, replacementSlot: slot)
    }

    func releaseObservations() {
        drivers.forEach { $0.observedPlayheads.removeAll() }
        drivers.removeAll()
        builder = nil; sourceAACBuilder = nil
    }
}

final class SourceAACCoordinatorBundleBuilder: HLSOutputItemBundleBuilding, @unchecked Sendable {
    private let lock = NSLock()
    private var current: SourceAACCoordinatorBundleOwner?
    private let diagnostics: SourceAACFixtureDiagnostics?
    init(diagnostics: SourceAACFixtureDiagnostics? = nil) { self.diagnostics = diagnostics }
    var fixture: SourceAACPublicationFixture? { lock.withLock { current?.fixture } }
    func makeBundle(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws -> HLSOutputItemBundle {
        let owner = SourceAACCoordinatorBundleOwner(lifecycle: invocation.outputLifecycleEpoch, diagnostics: diagnostics)
        lock.withLock { current = owner }
        return HLSOutputItemBundle(startProducer: { try await owner.start() }, retireProducer: { await owner.retire() })
    }
}
final class SourceAACCoordinatorBundleOwner: @unchecked Sendable {
    private let lock = NSLock()
    private let lifecycle: OutputLifecycleEpoch
    private var fixtureValue: SourceAACPublicationFixture?
    private var serverValue: LoopbackHTTPServer?
    private var evidenceValue: LoopbackAVPlayerPreparationEvidenceSource?
    var fixture: SourceAACPublicationFixture? { lock.withLock { fixtureValue } }
    private let diagnostics: SourceAACFixtureDiagnostics?
    init(lifecycle: OutputLifecycleEpoch, diagnostics: SourceAACFixtureDiagnostics? = nil) {
        self.lifecycle = lifecycle; self.diagnostics = diagnostics
    }
    func start() async throws -> AVPlayerItemReplacementBundle {
        do { return try await startObserved() }
        catch { diagnostics?.record("owner-error-before-retire", error: error); throw error }
    }
    private func startObserved() async throws -> AVPlayerItemReplacementBundle {
        diagnostics?.record("fixture-begin")
        let original = Task19.binding(id: 2, writer: 989_123)
        let binding = FMP4WriterBinding(outputLifecycleEpoch: lifecycle, itemGeneration: original.itemGeneration,
            mediaEpoch: original.mediaEpoch, publicationParticipantID: original.publicationParticipantID,
            renditionIdentity: original.renditionIdentity, writerIdentity: original.writerIdentity)
        let source = try await SourceAACPublicationFixture.make(binding: binding, diagnostics: diagnostics)
        diagnostics?.record("fixture-return")
        lock.withLock { fixtureValue = source }
        let snapshot = try XCTUnwrap(source.publisher.visible)
        diagnostics?.record("server-begin")
        let server = try await LoopbackHTTPServer.start(store: source.store, declaration: source.declaration,
            publishedSnapshot: snapshot, sessionCapability: source.session, now: { 1_000_000_000 }, logger: { _ in })
        diagnostics?.record("server-return")
        lock.withLock { serverValue = server }
        let evidence = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
        lock.withLock { evidenceValue = evidence }
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        let request = try server.makeAVPlayerPreparationRequest(item: item, publicationSequence: snapshot.publicationSequence)
        let playlist = try XCTUnwrap(snapshot.media[2])
        let resources = playlist.initializationResources + playlist.resources
        let urls = [request.itemURL] + (try resources.map {
            try XCTUnwrap(URL(string: server.path(for: $0), relativeTo: server.baseURL)?.absoluteURL)
        })
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        for (index, url) in urls.enumerated() {
            diagnostics?.record("http-request-begin", index: index)
            var get = URLRequest(url: url); get.setValue("close", forHTTPHeaderField: "Connection")
            let response = try await client.data(for: get)
            diagnostics?.record("http-request-return", index: index)
            guard (response.1 as? HTTPURLResponse)?.statusCode == 200, !response.0.isEmpty else { throw HLSSourceError.network }
        }
        _ = try await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
            resources.allSatisfy { server.completedEvidence(for: $0)?.isComplete == true }
        }
        guard resources.allSatisfy({ server.completedEvidence(for: $0)?.isComplete == true }) else { throw HLSSourceError.incompleteEvidence }
        diagnostics?.record("http-complete")
        return .init(request: request, evidenceSource: evidence)
    }
    func retire() async -> Bool {
        diagnostics?.record("retire-begin")
        let held = lock.withLock { (fixtureValue, serverValue, evidenceValue) }
        held.2?.retirePreparation()
        if let server = held.1 {
            let ticket = server.closeAdmission()
            _ = try? await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
                server.usage.connections == 0 && server.usage.activeResponses == 0
                    && FrozenPreparationOwner.activeHistoryServer !== server
            }
            do { try server.drain(cleanupTicket: ticket); try server.retire(cleanupTicket: ticket) }
            catch { diagnostics?.record("retire-http-error", error: error); return false }
        }
        held.0?.close()
        if let writer = held.0?.writer {
            diagnostics?.record("retire-writer-join-begin")
            _ = await writer.cancelAwaitingCompletion()
            diagnostics?.record("retire-writer-join-return")
        }
        lock.withLock { fixtureValue = nil; serverValue = nil; evidenceValue = nil }
        diagnostics?.record("retire-return")
        return true
    }
}

final class WatchdogPlaybackBundleBuilder: HLSOutputItemBundleBuilding, @unchecked Sendable {
    private let lock = NSLock()
    private var builds = 0
    private var retirements = 0
    private let eventSink: @Sendable (PlaybackPipelineEvent) -> Void
    private let resetClock: @Sendable () async -> Void
    private let releaseHistory: @Sendable () async -> Void
    var buildCount: Int { lock.withLock { builds } }
    var retirementCount: Int { lock.withLock { retirements } }

    init(eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void,
         resetClock: @escaping @Sendable () async -> Void,
         releaseHistory: @escaping @Sendable () async -> Void) {
        self.eventSink = eventSink
        self.resetClock = resetClock
        self.releaseHistory = releaseHistory
    }

    func makeBundle(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws -> HLSOutputItemBundle {
        lock.withLock { builds += 1 }
        let generation = invocation.outputLifecycleEpoch.outputNonce
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: invocation.outputLifecycleEpoch, audioOnly: true, itemGeneration: generation)
        let replacement = AVPlayerItemReplacementBundle(request: fixture.request, evidenceSource: fixture.source)
        let metadata = try HLSRuntimeFailureMetadataOwner.reserve(in: .shared)
        let scope = PlaybackBackendPrepareFailureScope(ticket: invocation.ticket)
        let sink = eventSink
        let relay = try HLSRuntimeFailureRelay(metadataOwner: metadata) { diagnostic, owner in
            sink(.backendFailed(diagnostic, prepareScope: scope, metadataOwner: owner))
        }
        await resetClock()
        return HLSOutputItemBundle(replacement: replacement, startProducer: { replacement },
            retireProducer: { [self] in
                await releaseHistory()
                do { try await fixture.retireTransportAwaitingCompletion() }
                catch { XCTFail("Watchdog production-bundle retirement failed: \(error)"); return false }
                lock.withLock { retirements += 1 }
                return true
            }, runtimeFailure: relay)
    }
}

final class Task21ProgressCleanupReceiver: PlaybackOwnedCleanupReceiving, Sendable {
    func performOwnedTerminalCleanup(owner: OutputTransitionOwnerTicket,
        task: ControlTaskTicket, terminalState: PlaybackState) async {}
}

@MainActor
final class Task21Harness {
    let progressScheduler: PlaybackDeadlineScheduler?
    private let progressReceiver: (any PlaybackOwnedCleanupReceiving)?
    let driver: Task21FakeDriver
    let evidence: Task21FakeEvidenceSource
    private let authorityEvents = Task21AuthorityEventSink()
    private let authorityFixture: Task21HarnessAuthorityFixture
    let coordinator: AVPlayerItemCoordinator
    let lifecycle: OutputLifecycleEpoch
    let graph: OutputGraphFixture
    let backend: Task21RegistryBackend
    private(set) var item: AVPlayerItemInstanceIdentity
    var sourceIdentity: ObjectIdentifier { ObjectIdentifier(authorityFixture.source) }
    var initialPublicationSequence: UInt64 { authorityFixture.request.publicationSequence }
    var installedItemURL: URL { authorityFixture.request.itemURL }
    let oldItem: AVPlayerItemInstanceIdentity
    private(set) var activation: ActivationEpoch
    private var latestReceipt: AVPlayerQuiescenceReceipt?
    var suspendTicket: OutputSuspendTicket { latestReceipt!.suspendTicket }
    var closeClaim: PotentiallyAudibleOutputCloseClaim { latestReceipt!.closeClaim! }
    private let liveEdge: ExactMediaTime
    private let boundaries: [ExactMediaTime]
    private let directAudioOnlyRendition: AudioRenditionIdentity?
    private let requiresAACEndpointAuthority: Bool
    private let additionalUnboundAACRendition: AudioRenditionIdentity?

    init(liveEdge: Double = 7, boundaries: [Double] = [1, 2, 3, 4],
         directAudioOnlyRendition: AudioRenditionIdentity? = nil,
         forgedDirectAudioOnlyRendition: AudioRenditionIdentity? = nil,
         prepareMutation: Task21PrepareMutation = .none,
         requiresAACEndpointAuthority: Bool = false,
         declaredSourceAACWithEncodedBinding: Bool = false,
         additionalUnboundAACRendition: AudioRenditionIdentity? = nil,
         completeMediaBodies: Bool = true,
         startupPrefix: Bool = false,
         advanceBeforeInitialHTTP: Bool = false,
         omitInitialInitializationBodies: Bool = false,
         diagnosticPhases: Bool = false,
         coordinatorAllocator: PlaybackIdentityAllocator = .shared,
         progressClock: ManualPlaybackClock? = nil,
         ownsProgressTerminalCleanup: Bool = false) async throws {
        self.liveEdge = Task21Fixtures.time(liveEdge)
        self.boundaries = boundaries.map(Task21Fixtures.time)
        self.directAudioOnlyRendition = directAudioOnlyRendition
        self.requiresAACEndpointAuthority = requiresAACEndpointAuthority
        self.additionalUnboundAACRendition = additionalUnboundAACRendition
        driver = Task21FakeDriver()
        driver.prepareMutation = prepareMutation
        driver.diagnosticPhases = diagnosticPhases
        backend = Task21RegistryBackend()
        graph = try OutputGraphFixture(clock: progressClock ?? .init(100), backendObject: backend)
        if progressClock != nil {
            let scheduler = PlaybackDeadlineScheduler(registry: graph.registry)
            let receiver: any PlaybackOwnedCleanupReceiving = ownsProgressTerminalCleanup
                ? Task21FinalEOSCleanupReceiver(registry: graph.registry, audioLane: graph.lane)
                : Task21ProgressCleanupReceiver()
            graph.registry.bindPlaybackRuntime(scheduler: scheduler, receiver: receiver)
            progressScheduler = scheduler
            progressReceiver = receiver
        } else {
            progressScheduler = nil
            progressReceiver = nil
        }
        lifecycle = graph.lifecycle
        authorityFixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: lifecycle, audioOnly: directAudioOnlyRendition != nil,
            completeMediaBodies: completeMediaBodies, startupPrefix: startupPrefix,
            advanceBeforeInitialHTTP: advanceBeforeInitialHTTP,
            omitInitialInitializationBodies: omitInitialInitializationBodies,
            diagnosticPhases: diagnosticPhases)
        evidence = Task21FakeEvidenceSource(
            source: authorityFixture.source,
            publicationSequence: authorityFixture.request.publicationSequence,
            diagnosticPhases: diagnosticPhases)
        evidence.mutation = prepareMutation
        if let directAudioOnlyRendition {
            evidence.completedRenditions = [directAudioOnlyRendition]
            evidence.masterPlaylistCompleted = false
            evidence.videoParticipantCount = 0
        } else {
            evidence.videoParticipantCount = 1
        }
        if let additionalUnboundAACRendition {
            evidence.completedRenditions.append(additionalUnboundAACRendition)
        }
        coordinator = try AVPlayerItemCoordinator(
            driver: driver, evidenceSource: startupPrefix
                ? authorityFixture.source as any AVPlayerPreparationEvidenceProviding : evidence,
            allocator: coordinatorAllocator,
            backendPublicationReplacementAuthoritySlot:
                backend.backendPublicationReplacementAuthoritySlot)
        backend.attach(coordinator, physicalDriver: driver)
        authorityEvents.handler = nil
        item = authorityFixture.request.item
        oldItem = item
        activation = .init(outputLifecycleEpoch: lifecycle,
                           audioAdmissionFenceRevision: 0, activationNonce: 0)
        backend.configure(identity: lifecycle.backendIdentity,
                          itemGeneration: item.itemGeneration)
        driver.conflictHandler = { [weak evidence] in
            evidence?.completedRenditions.append(.init(rawValue: 202))
        }
        var preparation = authorityFixture.request
        if requiresAACEndpointAuthority {
            preparation = .init(itemURL: preparation.itemURL, item: preparation.item,
                publicationSequence: preparation.publicationSequence,
                audioParticipants: preparation.audioParticipants.map {
                    .init(renditionIdentity: $0.renditionIdentity, codec: .aac)
                }, directAudioOnlyRendition: preparation.directAudioOnlyRendition)
        }
        if declaredSourceAACWithEncodedBinding {
            preparation = .init(itemURL: preparation.itemURL, item: preparation.item,
                publicationSequence: preparation.publicationSequence,
                audioParticipants: preparation.audioParticipants.map {
                    .init(renditionIdentity: $0.renditionIdentity, codec: .sourceAAC,
                        terminalBinding: $0.terminalBinding, renditionBinding: $0.renditionBinding)
                }, directAudioOnlyRendition: preparation.directAudioOnlyRendition)
        }
        if let additionalUnboundAACRendition {
            preparation = .init(itemURL: preparation.itemURL, item: preparation.item,
                publicationSequence: preparation.publicationSequence,
                audioParticipants: Array(preparation.audioParticipants) + [
                    .init(renditionIdentity: additionalUnboundAACRendition, codec: .aac)
                ], directAudioOnlyRendition: preparation.directAudioOnlyRendition)
        }
        if let forgedDirectAudioOnlyRendition {
            preparation = .init(itemURL: preparation.itemURL, item: preparation.item,
                publicationSequence: preparation.publicationSequence,
                audioParticipants: preparation.audioParticipants,
                directAudioOnlyRendition: forgedDirectAudioOnlyRendition)
        }
        try coordinator.install(preparation)
    }

    func publishUnrelatedPausedSourceFailure(excluding requested: FMP4PresentationRange) async throws {
        try await authorityFixture.publishUnrelatedPausedSourceFailure(excluding: requested)
    }

    func pausedFinalPublication() throws -> HLSCurrentFinalPublication {
        try authorityFixture.pausedFinalPublication()
    }

    func retirePausedFinalParticipant() { authorityFixture.retirePausedFinalParticipant() }

    func advancePausedPrefixAndCompleteBodies() async throws
        -> (sequence: UInt64, horizon: ExactMediaTime, isFinal: Bool) {
        try await authorityFixture.advancePausedPrefixAndCompleteBodies()
    }

    func malformedCurrentAuthorityURL() throws -> URL {
        var components = try XCTUnwrap(URLComponents(url: authorityFixture.request.itemURL,
                                                     resolvingAgainstBaseURL: false))
        components.percentEncodedPath += "/%2e%2e/media.m4s"
        return try XCTUnwrap(components.url)
    }

    func foreignAuthorityURLs() throws -> [(String, URL)] {
        let original = try XCTUnwrap(URLComponents(url: authorityFixture.request.itemURL,
                                                  resolvingAgainstBaseURL: false))
        var values: [(String, URL)] = [
            ("foreign-host", URL(string: "https://example.invalid/media.m4s")!)
        ]
        var changed = original
        changed.scheme = "https"
        values.append(("foreign-scheme", try XCTUnwrap(changed.url)))
        changed = original
        let port = try XCTUnwrap(original.port)
        changed.port = port == 65_535 ? 65_534 : port + 1
        values.append(("foreign-port", try XCTUnwrap(changed.url)))
        // Darwin URLComponents normalizes a percentEncodedHost assignment before
        // producing a URL. Construct the literal authority to test actual encoded
        // input at the classifier boundary, and prove the spelling survived.
        let originalURL = try XCTUnwrap(original.url)
        let literalAuthority = "http://127.0.0.1:\(port)"
        XCTAssertTrue(originalURL.absoluteString.hasPrefix(literalAuthority + "/"))
        let encodedAuthority = "http://%31%32%37.0.0.1:\(port)"
        let encodedHostURL = try XCTUnwrap(URL(string: encodedAuthority
            + String(originalURL.absoluteString.dropFirst(literalAuthority.count))))
        XCTAssertTrue(encodedHostURL.absoluteString.hasPrefix(encodedAuthority + "/"))
        let encodedIngress = try XCTUnwrap(URLComponents(url: encodedHostURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(encodedIngress.percentEncodedHost, "%31%32%37.0.0.1")
        XCTAssertFalse(encodedHostURL.absoluteString == originalURL.absoluteString,
                       "The encoded-host control must reach ingress with a distinct spelling")
        values.append(("encoded-host-spelling", encodedHostURL))
        for host in ["localhost", "127.1"] {
            changed = original
            changed.host = host
            values.append(("noncanonical-host", try XCTUnwrap(changed.url)))
        }
        return values
    }

    func sameOriginInvalidResourceURLs() throws -> [(String, URL)] {
        let original = try XCTUnwrap(URLComponents(url: authorityFixture.request.itemURL,
                                                  resolvingAgainstBaseURL: false))
        var values = [("noncanonical-path", try malformedCurrentAuthorityURL())]
        var changed = original
        changed.user = "unexpected"
        values.append(("credentials", try XCTUnwrap(changed.url)))
        changed = original
        changed.fragment = "unexpected"
        values.append(("fragment", try XCTUnwrap(changed.url)))
        var components = original.percentEncodedPath.split(separator: "/").map(String.init)
        guard components.count >= 3 else { throw AVPlayerItemCoordinatorFailure.invalidTimeline }
        changed = original
        components[1] = components[1] == String(repeating: "0", count: 32)
            ? String(repeating: "1", count: 32) : String(repeating: "0", count: 32)
        changed.percentEncodedPath = "/" + components.joined(separator: "/")
        values.append(("wrong-token", try XCTUnwrap(changed.url)))
        changed = original
        components = original.percentEncodedPath.split(separator: "/").map(String.init)
        components[2] = String(item.itemGeneration + 1)
        changed.percentEncodedPath = "/" + components.joined(separator: "/")
        values.append(("wrong-generation", try XCTUnwrap(changed.url)))
        return values
    }

    func classifyAccessLog(_ uri: URL) -> AccessLogURIClassification {
        evidence.classifyAccessLogURI(uri, itemURL: authorityFixture.request.itemURL,
            item: item, publicationSequence: authorityFixture.request.publicationSequence,
            selected: coordinator.selectedRenditions.first)
    }

    func assertLiveAVPrefixPrerequisites(file: StaticString = #filePath, line: UInt = #line) throws {
        try authorityFixture.assertLiveAVPrefixPrerequisites(file: file, line: line)
    }

    func prepare() async throws -> PreparedAVPlayerItem {
        if let prepared = backend.prepared { return prepared }
        let ticket = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        guard graph.registry.startOutputPrepareOperation(ticket) else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(ticket),
              let prepared = backend.prepared else {
            throw backend.lastError ?? AVPlayerItemCoordinatorFailure.staleIdentity
        }
        return prepared
    }

    func activate(stale: Bool = false) async throws -> BackendActivationResult {
        if stale { return .rejected }
        if backend.activationResult != nil { return .alreadyArmed(activation) }
        return try await activateThroughRegistry()
    }

    func resumeThroughRegistry() async throws -> BackendActivationResult {
        try await activateThroughRegistry()
    }

    private func activateThroughRegistry() async throws -> BackendActivationResult {
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        guard let ticket = try graph.registry.beginOutputActivation(
            contextNonce: context.contextNonce
        ) else { return .rejected }
        backend.clearActivationResult()
        guard graph.registry.startOutputActivationOperation(ticket) else { return .rejected }
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(ticket) else {
            return .rejected
        }
        guard let result = backend.activationResult else { return .rejected }
        if case .armed(let value) = result {
            activation = value
            latestReceipt = nil
        }
        return result
    }

    func observe(_ status: AVPlayer.TimeControlStatus) {
        coordinator.observeTimeControlStatus(status, item: item, activation: activation)
    }

    func stop(strongerReason: Bool = false) async throws -> AVPlayerQuiescenceReceipt {
        if let latestReceipt, !strongerReason { return latestReceipt }
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let conflictsWithExistingStop = strongerReason
            && (coordinator.phase == .stopping || coordinator.phase == .quiescent)
        let owner = try XCTUnwrap(graph.coordinator.begin(
            contextNonce: context.contextNonce,
            reason: conflictsWithExistingStop ? .stop : .pause,
            at: graph.registry.clock.nowNanoseconds
        ))
        guard await graph.registry.joinOutputBackendOperations(owner: owner),
              let stop = graph.registry.outputResourceContextSnapshot()?.suspend else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        // 同参数并发 caller 只能有一个人把固定 record 从 queued 推到 running；
        // 其余 caller 加入同一 ticket 的 runner，不能把“已经启动”误报成失败。
        let started = graph.registry.startOutputSuspendOperation(stop.task, owner: owner)
        if conflictsWithExistingStop && !started {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(stop.task) else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        guard let receipt = backend.quiescenceReceipt else {
            throw backend.lastError ?? AVPlayerItemCoordinatorFailure.staleIdentity
        }
        latestReceipt = receipt
        return receipt
    }

    func joinProgressTerminalCleanup() async throws {
        let receiver = try XCTUnwrap(progressReceiver as? Task21FinalEOSCleanupReceiver)
        await graph.registry.joinOwnedTerminalCleanup(session: lifecycle.backendIdentity.sessionIdentity)
        try receiver.result()
        authorityFixture.shutdown()
    }

    func shutdown() async throws {
        try await stopAndRetireTask21RegistryOutput(graph: graph, backend: backend)
        authorityFixture.shutdown()
    }

    /// Sequential subcases must observe actual history and socket retirement;
    /// the synchronous best-effort shutdown remains only a fallback elsewhere.
    func shutdownAndRetireTransport() async throws {
        try await stopAndRetireTask21RegistryOutput(graph: graph, backend: backend)
        // Join the original transport drain even if the test caller was canceled.
        let retirement = Task { try await authorityFixture.retireTransportAwaitingCompletion() }
        try await retirement.value
    }

    func retireFailedTestTransport() async throws {
        guard backend.quiescenceReceipt == nil, backend.lastError != nil,
              let invocation = backend.lastSuspendInvocation else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        // Join the original failed operation; no new output proof is issued.
        _ = await graph.registry.joinOutputBackendOperation(invocation.suspendTicket.task)
        backend.allowRetirementCompletion()
        try await authorityFixture.retireTransportAwaitingCompletion()
    }

    func retireCallerForgedTestTransport() async throws {
        guard backend.returnCallerForgedQuiescence,
              backend.lastProof == nil, backend.quiescenceReceipt == nil,
              backend.lastRetiredEpoch == nil, coordinator.lastQuiescenceReceipt == nil,
              let invocation = backend.lastSuspendInvocation else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        backend.allowRetirementCompletion()
        // Registry records unconfirmed retirement as canceled, without closing
        // the interval or accepting a quiescence receipt.
        guard case .canceled = await graph.registry.joinOutputBackendOperation(invocation.suspendTicket.task)
        else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
        XCTAssertNotNil(graph.registry.outputResourceContextSnapshot()?.interval)
        let cleanup = Task { try await authorityFixture.retireTransportAwaitingCompletion() }
        try await cleanup.value
        XCTAssertNotNil(graph.registry.outputResourceContextSnapshot()?.interval,
                        "Transport retirement cannot repair the rejected quiescence proof")
        XCTAssertNil(backend.lastProof)
        XCTAssertNil(backend.quiescenceReceipt)
        XCTAssertNil(coordinator.lastQuiescenceReceipt)
        XCTAssertNil(backend.lastRetiredEpoch)
        XCTAssertTrue(backend.returnCallerForgedQuiescence)
    }

    func reinstall() throws {
        if let latestReceipt {
            try coordinator.completeLifecycleCleanup(latestReceipt)
            if let owner = graph.registry.outputResourceContextSnapshot()?.owner {
                _ = try graph.registry.retireOutputControlRecord(latestReceipt.suspendTicket.task)
                _ = graph.registry.finishOutputPause(owner: owner)
            }
        }
        let candidate = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle,
            itemGeneration: item.itemGeneration + 1
        )
        try coordinator.install(Task21Fixtures.request(item: candidate, liveEdge: liveEdge,
            boundaries: boundaries, directAudioOnlyRendition: directAudioOnlyRendition,
            requiresAACEndpointAuthority: requiresAACEndpointAuthority))
        item = candidate
        latestReceipt = nil
        backend.reset(itemGeneration: item.itemGeneration)
    }
}

final class Task21RegistryBackend: PlaybackBackend,
    BackendPublicationReplacementAuthorityInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private let retirementCompletionGate = Task21RetirementCompletionGate()
    private var coordinatorValue: AVPlayerItemCoordinator?
    private let replacementAuthoritySlot:
        ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot
    private var configuredIdentity = PlaybackBackendIdentity(
        sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0
    )
    private weak var physicalDriver: (any AVPlayerDriving)?
    private var neverInstalledRetirement: (driver: Task21FakeDriver, lifecycle: OutputLifecycleEpoch)?

    @MainActor
    func configureNeverInstalledRetirement(driver: Task21FakeDriver, lifecycle: OutputLifecycleEpoch) {
        lock.withLock { neverInstalledRetirement = (driver, lifecycle) }
    }

    private var configuredItemGeneration: UInt64?
    private var preparedValue: PreparedAVPlayerItem?
    private var activationValue: BackendActivationResult?
    private var quiescenceValue: AVPlayerQuiescenceReceipt?
    private var quiescenceInvocation: ControlTaskRegistry.BackendSuspendInvocation?
    private var errorValue: Error?
    private var activationErrorValue: Error?
    private var suspendCallCountValue = 0
    private var retireCallCountValue = 0
    private var lastRetiredEpochValue: OutputLifecycleEpoch?
    private var retirementClaimGateValue: Task21RetirementClaimGate?
    private var requireRetirementAfterSuccessfulSuspendValue = false
    var retirementClaimGate: Task21RetirementClaimGate? {
        get { lock.withLock { retirementClaimGateValue } }
        set { lock.withLock { retirementClaimGateValue = newValue } }
    }
    var requireRetirementAfterSuccessfulSuspend: Bool {
        get { lock.withLock { requireRetirementAfterSuccessfulSuspendValue } }
        set { lock.withLock { requireRetirementAfterSuccessfulSuspendValue = newValue } }
    }
    func didClaimOutputRetirementForTesting(_ invocation: OutputBackendCleanupInvocation) async {
        await retirementClaimGate?.hold(invocation)
    }
    var returnCallerForgedQuiescence = false
    var beforeActivation: ((ControlTaskRegistry.BackendPositiveRateInvocation) -> Void)?
    private(set) var lastProof: ControlTaskRegistry.BackendQuiescenceProof?
    private(set) var lastActivationInvocation: ControlTaskRegistry.BackendPositiveRateInvocation?
    private(set) var lastSuspendInvocation: ControlTaskRegistry.BackendSuspendInvocation?

    @MainActor
    init(coordinator: AVPlayerItemCoordinator) {
        coordinatorValue = coordinator
        replacementAuthoritySlot = coordinator.backendPublicationReplacementAuthoritySlot
    }

    init() {
        coordinatorValue = nil
        replacementAuthoritySlot = .init()
    }

    @MainActor
    func attach(_ coordinator: AVPlayerItemCoordinator,
                physicalDriver: (any AVPlayerDriving)? = nil) {
        precondition(coordinatorValue == nil,
                     "真实 Registry backend 只能绑定一个 coordinator")
        precondition(coordinator.backendPublicationReplacementAuthoritySlot
                        === replacementAuthoritySlot,
                     "Registry 与 coordinator 必须共享同一个 replacement authority 槽")
        coordinatorValue = coordinator
        self.physicalDriver = physicalDriver
    }

    var identity: PlaybackBackendIdentity { lock.withLock { configuredIdentity } }
    var presentation: PlaybackPresentation? { nil }
    var outputItemGeneration: UInt64? { lock.withLock { configuredItemGeneration } }
    var backendPublicationReplacementAuthoritySlot:
        ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot {
        replacementAuthoritySlot
    }
    var prepared: PreparedAVPlayerItem? { lock.withLock { preparedValue } }
    func discardPreparedObservation() { lock.withLock { preparedValue = nil } }
    var activationResult: BackendActivationResult? { lock.withLock { activationValue } }
    var quiescenceReceipt: AVPlayerQuiescenceReceipt? { lock.withLock { quiescenceValue } }
    var lastError: Error? { lock.withLock { errorValue } }
    var lastActivationError: Error? { lock.withLock { activationErrorValue } }
    var suspendCallCount: Int { lock.withLock { suspendCallCountValue } }
    var retireCallCount: Int { lock.withLock { retireCallCountValue } }
    var lastRetiredEpoch: OutputLifecycleEpoch? { lock.withLock { lastRetiredEpochValue } }

    func waitForRetirementCall(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while retireCallCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        return retireCallCount > 0
    }

    func allowRetirementCompletion() {
        retirementCompletionGate.release()
    }

    private func requiredCoordinator() throws -> AVPlayerItemCoordinator {
        guard let coordinator = lock.withLock({ coordinatorValue }) else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        return coordinator
    }

    func configure(identity: PlaybackBackendIdentity, itemGeneration: UInt64) {
        lock.withLock {
            configuredIdentity = identity
            configuredItemGeneration = itemGeneration
        }
    }

    func reset(itemGeneration: UInt64) {
        lock.withLock {
            configuredItemGeneration = itemGeneration
            preparedValue = nil
            activationValue = nil
            quiescenceValue = nil
            quiescenceInvocation = nil
            errorValue = nil
        }
    }

    func clearActivationResult() {
        lock.withLock { activationValue = nil }
    }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        do {
            let coordinator = try requiredCoordinator()
            let value = try await coordinator.prepareCurrentItem(invocation: invocation)
            lock.withLock { preparedValue = value }
        } catch {
            lock.withLock { errorValue = error }
            throw error
        }
    }

    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        let coordinator = try requiredCoordinator()
        let value = try await coordinator.prepareCurrentItem(invocation: invocation)
        lock.withLock { preparedValue = value }
    }

    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        let hook = lock.withLock { () -> ((ControlTaskRegistry.BackendPositiveRateInvocation) -> Void)? in
            lastActivationInvocation = invocation
            defer { beforeActivation = nil }
            return beforeActivation
        }
        hook?(invocation)
        let coordinator = try requiredCoordinator()
        do {
            let value = try await coordinator.activate(invocation)
            lock.withLock { activationValue = value }
            guard value != .rejected else { throw AVPlayerItemCoordinatorFailure.staleIdentity }
        } catch {
            lock.withLock { if activationErrorValue == nil { activationErrorValue = error } }
            throw error
        }
    }

    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async
        -> BackendSuspendResult {
        lock.withLock { suspendCallCountValue += 1; lastSuspendInvocation = invocation }
        if returnCallerForgedQuiescence {
            return .requiresRetirement
        }
        do {
            let coordinator = try requiredCoordinator()
            let value = try await coordinator.stop(invocation)
            let attestation = try await coordinator.attestQuiescence(
                value, invocation: invocation, backendIdentity: identity)
            let proof = ControlTaskRegistry.BackendQuiescenceProof.avPlayer(attestation)
            lock.withLock {
                quiescenceValue = value
                quiescenceInvocation = invocation
                lastProof = proof
                lastSuspendInvocation = invocation
            }
            return requireRetirementAfterSuccessfulSuspend ? .requiresRetirement : .quiescent(proof)
        } catch {
            print("NATIVE_ADMISSION suspend-failed error=\(error) contextBytes=\(PlaybackResourceContextLedger.shared.chargedBytes) callbackCount=\(AVPlayerSDKCallbackLease.occupiedCount)")
            lock.withLock { errorValue = error }
            return .requiresRetirement
        }
    }

    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        lock.withLock { retireCallCountValue += 1 }
        // 测试必须先观察到真实 Registry retirement 调用，再由 terminal cleanup
        // 原子升级同一 owner；否则 Control 可在测试 MainActor 恢复前完成 reprepare
        // handoff。闸门只延迟这个真实调用的 completion，不伪造任何 proof/authority。
        await retirementCompletionGate.wait()
        let uninstalled = lock.withLock { () -> Task21FakeDriver? in
            guard let candidate = neverInstalledRetirement,
                  candidate.lifecycle == epoch, configuredIdentity == epoch.backendIdentity else { return nil }
            return candidate.driver
        }
        if let uninstalled, await MainActor.run(body: {
            !uninstalled.operations.contains(.install) && uninstalled.currentItemIdentity == nil
                && uninstalled.rate == 0 && uninstalled.timeControlStatus == .paused
        }) {
            // This opt-in test driver never installed an item. No quiescence
            // receipt is created; every installed path still uses its owned stop.
            lock.withLock { lastRetiredEpochValue = epoch }
            return .confirmedLocalOutputStopped
        }
        let cleanup = lock.withLock { () -> (
            AVPlayerItemCoordinator, AVPlayerQuiescenceReceipt
        )? in
            guard let coordinator = coordinatorValue,
                  let receipt = quiescenceValue,
                  receipt.item.outputLifecycleEpoch == epoch,
                  receipt.suspendTicket.lifecycle == epoch,
                  // Terminal ownership replaces a completed pause ticket. Its
                  // rejected second leaf must not replace the successful
                  // receipt's original issuer/invocation pair.
                  let invocation = quiescenceInvocation,
                  invocation.lifecycle == epoch,
                  invocation.suspendTicket == receipt.suspendTicket,
                  invocation.closeClaim == receipt.closeClaim else { return nil }
            return (coordinator, receipt)
        }
        guard let cleanup else { return .unconfirmed }
        let unloaded = await MainActor.run { () -> Bool in
            do {
                // The original lifecycle owner may already have detached this exact
                // item. Revalidate its retained receipt instead of invoking the
                // one-shot detach leaf a second time or inventing a new receipt.
                guard cleanup.0.accept(cleanup.1) else { return false }
                if cleanup.0.currentItemIdentity != nil {
                    try cleanup.0.completeLifecycleCleanup(cleanup.1)
                } else {
                    guard let physicalDriver = self.physicalDriver,
                          physicalDriver.currentItemIdentity == nil,
                          physicalDriver.rate == 0,
                          physicalDriver.timeControlStatus == .paused,
                          physicalDriver.disconnectedFromSystemAudio else { return false }
                }
                return cleanup.0.currentItemIdentity == nil
                    && cleanup.0.phase == .quiescent
                    && cleanup.0.accept(cleanup.1)
            } catch {
                return false
            }
        }
        guard unloaded else { return .unconfirmed }
        // Match the production backend's physical callback fence. Detaching the
        // item does not release a pending SDK log reader or its original escrow.
        guard await cleanup.0.joinRetiredNativeCallbackTails() else { return .unconfirmed }
        lock.withLock { lastRetiredEpochValue = epoch }
        return .confirmedLocalOutputStopped
    }
}

#if DEBUG
extension Task21RegistryBackend: OutputRetirementClaimObservingForTesting {}
#endif

final class Task21RetirementClaimGate: @unchecked Sendable {
    struct Snapshot: Sendable {
        let task: ControlTaskTicket
        let owner: OutputTransitionOwnerTicket
        let contextNonce: UInt64
        let lifecycle: OutputLifecycleEpoch?
    }
    private let lock = NSLock()
    private let claimed: XCTestExpectation
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var snapshotValue: Snapshot?
    private var claimCountValue = 0
    var snapshot: Snapshot? { lock.withLock { snapshotValue } }
    var claimCount: Int { lock.withLock { claimCountValue } }
    var hasWaiter: Bool { lock.withLock { waiter != nil } }

    init(claimed: XCTestExpectation) { self.claimed = claimed }

    func hold(_ invocation: OutputBackendCleanupInvocation) async {
        let first = lock.withLock {
            claimCountValue += 1
            guard snapshotValue == nil else { return false }
            snapshotValue = .init(task: invocation.task, owner: invocation.owner,
                contextNonce: invocation.contextNonce, lifecycle: invocation.lifecycle)
            return true
        }
        if first { claimed.fulfill() }
        await waitForRelease()
    }

    func waitForRelease(onWaiting: @Sendable () -> Void = {}) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    guard !released else { return true }
                    precondition(waiter == nil)
                    waiter = continuation
                    return false
                }
                onWaiting()
                if resumeNow { continuation.resume() }
            }
        } onCancel: { release() }
    }

    func release() {
        let continuation = lock.withLock {
            released = true
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume()
    }
}

final class Task21RetirementCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    var isWaiting: Bool { lock.withLock { waiter != nil } }

    func wait() async {
        if lock.withLock({ released }) { return }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                guard !released else { return true }
                precondition(waiter == nil, "每个 EOS fixture 只允许一个 retirement completion")
                waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let continuation = lock.withLock {
            released = true
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume()
    }
}

enum Task21ReceiptMutation: CaseIterable {
    case lifecycle, itemGeneration, suspendTicket, priorActivation, stopNonce, closeClaim

    func apply(to receipt: AVPlayerQuiescenceReceipt) -> AVPlayerQuiescenceReceipt {
        let staleLifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 99_001)
        let staleItem = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: staleLifecycle,
            itemGeneration: receipt.item.itemGeneration + 1
        )
        let staleActivation = ActivationEpoch(outputLifecycleEpoch: staleLifecycle,
            audioAdmissionFenceRevision: 999, activationNonce: 999)
        let staleSuspend = Task21Fixtures.suspendTicket(lifecycle: staleLifecycle,
                                                        activation: staleActivation, nonce: 999)
        let staleClaim = Task21Fixtures.closeClaim(item: staleItem, activation: staleActivation,
                                                  suspend: staleSuspend, nonce: 999)
        return AVPlayerQuiescenceReceipt(
            item: self == .lifecycle || self == .itemGeneration ? staleItem : receipt.item,
            suspendTicket: self == .suspendTicket ? staleSuspend : receipt.suspendTicket,
            priorActivationEpoch: self == .priorActivation ? staleActivation : receipt.priorActivationEpoch,
            stopNonce: self == .stopNonce ? receipt.stopNonce.map { $0 + 1 } : receipt.stopNonce,
            closeClaim: self == .closeClaim ? staleClaim : receipt.closeClaim,
            directlyConfirmedRateZero: receipt.directlyConfirmedRateZero
        )
    }
}

/// EOS 测试也必须走 Registry 正式 terminal owner。协议本身不能抛错，因此
/// receiver 只在固定结果槽保存首个失败，外部 join 同一注册 Task 后再原样抛出。
final class Task21FinalEOSCleanupReceiver: PlaybackOwnedCleanupReceiving,
    @unchecked Sendable {
    private let registry: ControlTaskRegistry
    private let audioLane: AudioSessionBlockingCallLane
    private let lock = NSLock()
    private var failure: (any Error)?
    private var completed = false

    init(registry: ControlTaskRegistry, audioLane: AudioSessionBlockingCallLane) {
        self.registry = registry
        self.audioLane = audioLane
    }

    func performOwnedTerminalCleanup(owner: OutputTransitionOwnerTicket,
                                     task: ControlTaskTicket,
                                     terminalState _: PlaybackState) async {
        do {
            try await finishTerminalCleanup(owner: owner, ownerTask: task)
            lock.withLock { completed = true }
        } catch {
            lock.withLock {
                if failure == nil { failure = error }
            }
        }
    }

    func result() throws {
        try lock.withLock {
            if let failure { throw failure }
            guard completed else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
        }
    }

    private func finishTerminalCleanup(owner: OutputTransitionOwnerTicket,
                                       ownerTask: ControlTaskTicket) async throws {
        let coordinator = OutputCleanupCoordinator(registry: registry)
        guard await registry.joinOutputBackendOperations(owner: owner) else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        _ = try coordinator.advance(owner: owner)
        guard await registry.joinOutputEventRelays(owner: owner) else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            if registry.ownedResourceSnapshot() == nil {
                guard registry.finishOwnedCleanupResources(ownerTask, owner: owner) else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                return
            }
            guard let context = registry.outputResourceContextSnapshot(),
                  context.owner == owner,
                  let reservation = registry.cleanupReservationSnapshot() else {
                throw AVPlayerItemCoordinatorFailure.staleIdentity
            }
            guard let ticket = try coordinator.advance(owner: owner) else {
                await Task.yield()
                continue
            }
            if ticket == context.suspend?.task {
                guard let cleanup = registry.claimOutputBackendCleanup(ticket, owner: owner),
                      let invocation = cleanup.suspendInvocation else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                let result = await cleanup.backend.suspendOutput(invocation: invocation)
                guard registry.completeOutputSuspend(
                    result,
                    invocation: invocation,
                    backend: cleanup.backend
                ) else { throw AVPlayerItemCoordinatorFailure.staleIdentity }
                continue
            }
            if ticket == reservation.task(for: .retirement) {
                guard let cleanup = registry.claimOutputBackendCleanup(ticket, owner: owner),
                      let lifecycle = cleanup.lifecycle else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                let retirement = await registry.performOutputRetirement(cleanup)
                guard retirement == .confirmedLocalOutputStopped,
                      coordinator.completeRetirement(ticket, lifecycle: lifecycle) else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                continue
            }
            if ticket == reservation.task(for: .teardown) {
                guard let cleanup = registry.claimOutputBackendCleanup(ticket, owner: owner),
                      coordinator.completeTeardown(
                        ticket,
                        backend: cleanup.backend.identity,
                        contextNonce: cleanup.contextNonce
                      ) != nil else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                continue
            }
            if ticket == reservation.task(for: .monitorStop) {
                guard registry.claimStart(ticket),
                      let lifecycle = currentMonitorLifecycle(),
                      coordinator.completeMonitorStop(ticket, lifecycle: lifecycle) else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                continue
            }
            if ticket == reservation.task(for: .audioSession) {
                _ = try graphAudioCall(
                    registry,
                    lane: audioLane,
                    ticket,
                    .deactivation(.succeeded)
                )
                continue
            }
            if ticket == reservation.task(for: .leaseRelease) {
                var release: OwnedOutputResourceRunner? =
                    registry.claimOwnedResourceReleaseRunner(ticket)
                guard release != nil else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                release = nil
                guard registry.complete(ticket) else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                continue
            }
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        throw AVPlayerItemCoordinatorFailure.operationInFlight
    }

    private func currentMonitorLifecycle() -> UInt64? {
        guard let snapshot = registry.ownedResourceSnapshot() else { return nil }
        switch snapshot.payload {
        case .monitor(_, let lifecycle):
            return lifecycle
        case .lease(_, _, let lifecycle, _),
             .backend(_, _, _, let lifecycle, _):
            return lifecycle
        }
    }
}

@MainActor
final class Task21RealIntegrationFixture {
    /// Holds the exact native fixture until its Registry retirement joins, then
    /// releases it before waiting for physical SDK log reads and queued wakes.
    @MainActor
    final class Owner {
        private var fixture: Task21RealIntegrationFixture?
        private weak var driver: SystemAVPlayerDriver?
        private let resourceBaseline: Int
        private let applicationBaseline: Int
        private let callbackBaseline: Int
        private let diagnosticScope: String
        private(set) var cleanRetirementVerified = false
        var fixtureIsReleased: Bool { fixture == nil }

        init(_ fixture: Task21RealIntegrationFixture) {
            self.fixture = fixture
            driver = fixture.driver
            resourceBaseline = fixture.resourceBaseline
            applicationBaseline = fixture.applicationBaseline
            callbackBaseline = fixture.callbackBaseline
            diagnosticScope = fixture.diagnosticScope
        }

        func tearDown(file: StaticString = #filePath, line: UInt = #line) async throws {
            fixture?.traceNativeStage("owner-release-begin")
            var cleanupError: (any Error)?
            do { try await releaseFixture() }
            catch { cleanupError = error }
            reportOwnerStage("owner-release-return")
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while (driver != nil
                   || AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline
                   || PlaybackResourceContextLedger.shared.chargedBytes != resourceBaseline
                   || HLSDeliveryApplicationChargeLedger.shared.chargedBytes != applicationBaseline),
                  ContinuousClock.now < deadline {
                await Task21RealIntegrationFixture.awaitMainQueueTurn()
            }
            reportOwnerStage("owner-alias-drain-return")
            if driver != nil || AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline
                || PlaybackResourceContextLedger.shared.chargedBytes != resourceBaseline
                || HLSDeliveryApplicationChargeLedger.shared.chargedBytes != applicationBaseline {
                print("NATIVE_FIXTURE_TAIL driverAlive=\(driver != nil) "
                    + "itemInstalled=\(driver?.currentItemIdentity != nil) "
                    + "callbacks=\(AVPlayerSDKCallbackLease.occupiedCount) expectedCallbacks=\(callbackBaseline) "
                    + "contextBytes=\(PlaybackResourceContextLedger.shared.chargedBytes) expectedContextBytes=\(resourceBaseline) "
                    + "applicationBytes=\(HLSDeliveryApplicationChargeLedger.shared.chargedBytes) expectedApplicationBytes=\(applicationBaseline)")
            }
            XCTAssertNil(driver, "The original native log reader must release its driver",
                         file: file, line: line)
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline,
                           "Actual SDK callback aliases must complete before the next fixture",
                           file: file, line: line)
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline,
                           "The queued native wake must release its original admission escrow",
                           file: file, line: line)
            XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes,
                           applicationBaseline, "The retired fixture must release its metadata",
                           file: file, line: line)
            if let cleanupError { throw cleanupError }
            cleanRetirementVerified = driver == nil
                && AVPlayerSDKCallbackLease.occupiedCount == callbackBaseline
                && PlaybackResourceContextLedger.shared.chargedBytes == resourceBaseline
                && HLSDeliveryApplicationChargeLedger.shared.chargedBytes == applicationBaseline
        }

        private func releaseFixture() async throws {
            defer { fixture = nil }
            try await fixture?.shutdownThroughRegistry()
        }

        private func reportOwnerStage(_ stage: String) {
            print("NATIVE_OWNER_STAGE \(diagnosticScope) stage=\(stage) "
                + "driverAlive=\(driver != nil) itemInstalled=\(driver?.currentItemIdentity != nil) "
                + "callbacks=\(AVPlayerSDKCallbackLease.occupiedCount)/\(callbackBaseline) "
                + "contextBytes=\(PlaybackResourceContextLedger.shared.chargedBytes)/\(resourceBaseline) "
                + "applicationBytes=\(HLSDeliveryApplicationChargeLedger.shared.chargedBytes)/\(applicationBaseline)")
        }
    }

    struct PlaybackResult {
        let presentedEnd: Double
        let endpointEnd: Double
        let didReachStableEnd: Bool
    }

    let player: AVPlayer
    private let driver: SystemAVPlayerDriver
    private let deadlineScheduler: FinalManualAVPlayerDeadlineScheduler
    private let publication: Task21RealHLSHarness
    private let server: LoopbackHTTPServer
    private let coordinator: AVPlayerItemCoordinator
    private let evidenceSource: LoopbackAVPlayerPreparationEvidenceSource
    private let graph: OutputGraphFixture
    private let backend: Task21RegistryBackend
    private let item: AVPlayerItemInstanceIdentity
    private let itemURL: URL
    private let resourceBaseline: Int
    private let applicationBaseline: Int
    private let callbackBaseline: Int
    private var prepared: PreparedAVPlayerItem?
    private var startupProducer: Task<Void, Error>?
    private let diagnosticIdentity = UUID().uuidString
    private var diagnosticStage = "installed"
    private var diagnosticAttemptMarker: String?

    private var diagnosticScope: String {
        let session = item.outputLifecycleEpoch.backendIdentity.sessionIdentity
        return "fixture=\(diagnosticIdentity) session=\(session.sessionID) "
            + "request=\(session.requestID.uuidString) "
            + "output=\(item.outputLifecycleEpoch.outputNonce) item=\(item.itemGeneration)"
    }

    func traceNativeStage(_ stage: String) {
        diagnosticStage = stage
        reportNativeStage(event: "stage")
    }

    func traceNativeFailure(_ event: String) {
        reportNativeStage(event: event)
    }

    private func reportNativeStage(event: String) {
        let context = graph.registry.outputResourceContextSnapshot()
        let sourceTask = context?.sourceTask
        let usage = server.usage
        let owner = evidenceSource.preparationOwner
        print("NATIVE_FIXTURE_STAGE \(diagnosticScope) event=\(event) stage=\(diagnosticStage) "
            + "attempt=\(diagnosticAttemptMarker ?? "none") phase=\(coordinator.state.phase) prepared=\(prepared != nil) "
            + "itemInstalled=\(driver.currentItemIdentity != nil) rate=\(driver.rate) status=\(driver.timeControlStatus.rawValue) "
            + "disconnected=\(driver.disconnectedFromSystemAudio) waitActive=\(driver.prepareWait.isActive) deadlines=\(deadlineScheduler.activeSlotCount) "
            + "waitPhase=\(String(describing: driver.prepareWait.activePhase)) "
            + "publishedStatus=\(coordinator.lastPublishedTimeControlStatus?.rawValue ?? -1) invalidations=\(coordinator.invalidationCount) "
            + "eosFirstRead=\(driver.naturalEndObservation != nil) eosStableRead=\(driver.naturalEndObservation?.stableCurrentTime != nil) "
            + "terminal=\(String(describing: driver.naturalEndTerminalResult)) "
            + "sourceTask=\(sourceTask.map { String($0.nonce) } ?? "nil") suspend=\(context?.suspend != nil) "
            + "ownedCleanup=\(graph.registry.cleanupReservationSnapshot() != nil) "
            + "suspendCalls=\(backend.suspendCallCount) retireCalls=\(backend.retireCallCount) "
            + "ownerSlot=\(owner.slot) historyActive=\(owner.isHistoryActive) retired=\(owner.isRetired) frozen=\(owner.completionIsFrozen) "
            + "connections=\(usage.connections) responses=\(usage.activeResponses) "
            + "callbacks=\(AVPlayerSDKCallbackLease.occupiedCount)/\(callbackBaseline) "
            + "contextBytes=\(PlaybackResourceContextLedger.shared.chargedBytes)/\(resourceBaseline) "
            + "applicationBytes=\(HLSDeliveryApplicationChargeLedger.shared.chargedBytes)/\(applicationBaseline)")
        if event != "stage", let marker = diagnosticAttemptMarker {
            // Store snapshots only: do not consume/freeze publication evidence,
            // adopt selection, run endpoint preflight, or wake the mapping slot.
            let endpoint = publication.avSeed?.endpointAuthority.receipt ?? publication.seed.endpoint
            let published = publication.publisher.visible
            let audioKeys = published?.media[endpoint.binding.publicationParticipantID.rawValue]?.resources ?? []
            let terminalKey = audioKeys.first { $0 == endpoint.terminalMedia.key }
            let terminal = terminalKey.flatMap { server.completedEvidence(for: $0) }
            let completedAudioCount = audioKeys.reduce(into: 0) { count, key in
                if server.completedEvidence(for: key)?.isComplete == true { count += 1 }
            }
            print("NATIVE_FIXTURE_HTTP \(diagnosticScope) attempt=\(marker) "
                + "publication=\(published?.publicationSequence ?? 0) "
                + "audioCompleted=\(completedAudioCount)/\(audioKeys.count) "
                + "terminalSequence=\(endpoint.terminalMedia.key.logicalSequence) "
                + "terminalAdvertised=\(terminalKey != nil) "
                + "terminalBackingMatches=\(terminal?.resourceIdentity == endpoint.terminalMedia.backingIdentity) "
                + "terminalDigestMatches=\(terminal?.sealedDigest == endpoint.terminalMedia.sealedDigest) "
                + "terminalCompleted=\(terminal?.isComplete == true) terminalResponses=\(terminal?.uniqueResponseCount ?? 0)")
            let history = PlaybackDiagnosticTracker.shared.recentHistory
            let suffix = history.range(of: marker, options: .backwards)
                .map { String(history[$0.upperBound...]) } ?? "attempt_marker_not_retained"
            print("NATIVE_FIXTURE_HISTORY \(diagnosticScope) attempt=\(marker) history=\(suffix)")
        }
    }

    private func nativeStageWatchdog() -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            // Read-only snapshots at 10, 20 and 30 seconds. Never keep a native
            // fixture alive across sleep or alter the operation's own deadline.
            for _ in 0..<3 {
                do { try await Task.sleep(for: .seconds(10)) }
                catch { return }
                self?.reportNativeStage(event: "watchdog")
            }
        }
    }

    func audibleGroupForAssertion(_ physical: AVPlayerItem) async throws -> AVMediaSelectionGroup? {
        traceNativeStage("assertion-audible-group-begin")
        let watchdog = nativeStageWatchdog()
        defer { watchdog.cancel() }
        let group = try await physical.asset.loadMediaSelectionGroup(for: .audible)
        traceNativeStage("assertion-audible-group-return")
        return group
    }

    private init(publication: Task21RealHLSHarness, server: LoopbackHTTPServer,
                 player: AVPlayer, driver: SystemAVPlayerDriver,
                 deadlineScheduler: FinalManualAVPlayerDeadlineScheduler,
                 coordinator: AVPlayerItemCoordinator,
                 evidenceSource: LoopbackAVPlayerPreparationEvidenceSource,
                 graph: OutputGraphFixture, backend: Task21RegistryBackend,
                 item: AVPlayerItemInstanceIdentity, itemURL: URL,
                 resourceBaseline: Int, applicationBaseline: Int,
                 callbackBaseline: Int) {
        self.publication = publication
        self.server = server
        self.player = player
        self.driver = driver
        self.deadlineScheduler = deadlineScheduler
        self.coordinator = coordinator
        self.evidenceSource = evidenceSource
        self.graph = graph
        self.backend = backend
        self.item = item
        self.itemURL = itemURL
        self.resourceBaseline = resourceBaseline
        self.applicationBaseline = applicationBaseline
        self.callbackBaseline = callbackBaseline
    }

    static func make(endList: Bool = true, includeVideo: Bool = false,
                     startupPrefix: Bool = false,
                     logReader: (any AVPlayerLogReading)? = nil) async throws
        -> Task21RealIntegrationFixture {
        // Registry 先冻结正式 output lifecycle；writer、publisher、server 与 item
        // 随后全部绑定这一身份，避免只比较 generation 的跨 lifecycle 拼接。
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let applicationBaseline = HLSDeliveryApplicationChargeLedger.shared.chargedBytes
        let callbackBaseline = AVPlayerSDKCallbackLease.occupiedCount
        let backend = Task21RegistryBackend()
        let graph = try OutputGraphFixture(backendObject: backend)
        let seed = try await Task21RealAACSeed.make(
            outputLifecycleEpoch: graph.lifecycle,
            retainRenditionBinding: startupPrefix && !includeVideo)
        let lifecycle = graph.lifecycle
        let avSeed = includeVideo ? try await Task21RealAVSeed.make(
            audio: seed, includeTerminalTail: endList) : nil
        let box = Task21LockedHarness()
        let preparePublication: @Sendable (LoopbackSessionToken) async throws
            -> LoopbackPreparedPublication = { token in
                let harness = try Task21RealHLSHarness(token: token, seed: seed,
                    avSeed: avSeed, endList: endList, startupPrefix: startupPrefix)
                box.value = harness
                if includeVideo && endList && !startupPrefix { try await harness.publishFiniteAVEnd() }
                guard let snapshot = harness.publisher.visible else {
                    throw LoopbackHTTPServerError.invalidConfiguration
                }
                return LoopbackPreparedPublication(store: harness.store,
                                                    declaration: harness.declaration,
                                                    snapshot: snapshot)
            }
        let server = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
            itemGeneration: 19, now: { 0 }, logger: { _ in },
            responseFailure: { _, _ in }, prepare: preparePublication)
        guard let harness = box.value else {
            throw LoopbackHTTPServerError.invalidConfiguration
        }
        let player = AVPlayer()
        let deadlineScheduler = FinalManualAVPlayerDeadlineScheduler()
        let driver = try SystemAVPlayerDriver.make(
            player: player, deadlineScheduler: deadlineScheduler, logReader: logReader)
        let snapshot = try XCTUnwrap(harness.publisher.visible)
        let evidence = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
        let coordinator = try AVPlayerItemCoordinator(
            driver: driver, evidenceSource: evidence,
            backendPublicationReplacementAuthoritySlot:
                backend.backendPublicationReplacementAuthoritySlot)
        backend.attach(coordinator, physicalDriver: driver)
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: lifecycle,
                                                itemGeneration: 19)
        backend.configure(identity: lifecycle.backendIdentity,
                          itemGeneration: item.itemGeneration)
        let preparation = try LoopbackAVPlayerPreparationBundle(
            evidenceSource: evidence, item: item,
            publicationSequence: snapshot.publicationSequence)
        try coordinator.install(preparation.request)
        let fixture = Task21RealIntegrationFixture(publication: harness, server: server,
            player: player, driver: driver, deadlineScheduler: deadlineScheduler,
            coordinator: coordinator,
            evidenceSource: evidence,
            graph: graph,
            backend: backend, item: item, itemURL: preparation.request.itemURL,
            resourceBaseline: resourceBaseline, applicationBaseline: applicationBaseline,
            callbackBaseline: callbackBaseline)
        if startupPrefix { fixture.startStartupProducer() }
        return fixture
    }

    private func startStartupProducer() {
        precondition(startupProducer == nil)
        startupProducer = Task { [publication, weak coordinator, item] in
            do { try await publication.advanceStartupPrefix() }
            catch {
                // Wake this exact native preparation if its real producer fails;
                // owned teardown still joins the original task and reports it.
                if !Task.isCancelled {
                    print("NATIVE_PREFIX_PRODUCER_FAILURE error=\(error)")
                    coordinator?.cancel(item: item)
                }
                throw error
            }
        }
    }

    private func stopStartupProducer() async throws {
        guard let task = startupProducer else { return }
        traceNativeStage("prefix-producer-join-begin")
        task.cancel()
        defer { startupProducer = nil }
        do { try await task.value }
        catch is CancellationError { /* The real clock waiter has joined. */ }
        traceNativeStage("prefix-producer-join-return")
    }

    func assertStartupPrefixPublication(file: StaticString = #filePath, line: UInt = #line) throws {
        try publication.assertStartupPrefix(file: file, line: line)
    }

    /// graph、writer、authority、listener、publisher、AVPlayer 与 prepare 全部在
    /// 单个场景内串行 JIT 创建；跨场景共享的只有不可变编码模板。
    static func makePreparedForFinalEOS() async throws -> Task21RealIntegrationFixture {
        let fixture = try await make(endList: false)
        do {
            try await fixture.primeCompletedSocketBodies()
            _ = try await fixture.prepare()
            return fixture
        } catch {
            let preparationError = error
            do {
                try await fixture.teardown()
            } catch {
                XCTFail("prepare 失败后的 Registry/server cleanup 同时失败：\(error)")
            }
            throw preparationError
        }
    }

    var completedBodyRequestCount: Int {
        prepared?.coverageDependencies.reduce(into: 0) { count, dependency in
            count += dependency.initializationBodyCompleted ? 1 : 0
            count += dependency.mediaBodyCompleted ? 1 : 0
        } ?? 0
    }

    var acceptedGETs: LoopbackAcceptedGETSnapshot { server.acceptedGETSnapshot() }
    var hasVideoParticipant: Bool { publication.declaration.video != nil }
    func assertFiniteAVPublication(file: StaticString = #filePath, line: UInt = #line) throws {
        let seed = try XCTUnwrap(publication.avSeed, file: file, line: line)
        let snapshot = try XCTUnwrap(publication.publisher.visible, file: file, line: line)
        let audio = try XCTUnwrap(snapshot.media[2], file: file, line: line)
        let video = try XCTUnwrap(snapshot.media[1], file: file, line: line)
        let audioTail = try XCTUnwrap(seed.audioPackets.last, file: file, line: line)
        let videoTail = try XCTUnwrap(seed.videoPackets.last, file: file, line: line)
        XCTAssertEqual(HLSResourceKey(audioTail.object), seed.endpointAuthority.receipt.terminalMedia.key,
                       "The finite seed must retain its original writer's actual terminal AAC body",
                       file: file, line: line)
        XCTAssertTrue(snapshot.aacTerminalBindings[2] === seed.endpointAuthority.terminalBinding,
                      file: file, line: line)
        XCTAssertEqual(audio.resources.last, HLSResourceKey(audioTail.object), file: file, line: line)
        XCTAssertEqual(video.resources.last, HLSResourceKey(videoTail.object), file: file, line: line)
        XCTAssertEqual(audio.logicalSequences.last, seed.endpointAuthority.receipt.terminalLogicalSequence,
                       file: file, line: line)
        XCTAssertEqual(video.logicalSequences.last, audio.logicalSequences.last, file: file, line: line)
        for media in [audio, video] {
            XCTAssertEqual(media.text.components(separatedBy: "#EXT-X-ENDLIST").count - 1, 1,
                           "A fixed native presentation must publish one real ENDLIST",
                           file: file, line: line)
            XCTAssertTrue(media.text.hasSuffix("#EXT-X-ENDLIST\n"), file: file, line: line)
        }
        XCTAssertEqual(publication.publisher.pendingLogicalSequenceCount, 0, file: file, line: line)
    }
    var endpointSourceTime: ExactMediaTime { publication.seed.endpoint.lastEffectiveEnd }
    var endpointItemTime: ExactMediaTime {
        get throws {
            try XCTUnwrap(prepared).identity.timelineMappingAuthority
                .playerItemTime(for: endpointSourceTime)
        }
    }
    var naturalEndObservation: AVPlayerNaturalEndObservation? {
        driver.naturalEndObservation
    }
    var writerBinding: FMP4WriterBinding { publication.seed.endpoint.binding }
    var endpointAuthorityIdentity: ObjectIdentifier {
        ObjectIdentifier(publication.seed.endpointAuthority)
    }
    var endpointAuthorityRejectsReplay: Bool {
        !publication.seed.endpointAuthority.consume()
    }
    var hasRegisteredSuspend: Bool {
        graph.registry.outputResourceContextSnapshot()?.suspend != nil
    }
    var backendRetireCount: Int { backend.retireCallCount }
    var backendSuspendCount: Int { backend.suspendCallCount }
    var coordinatorPhase: AVPlayerItemCoordinatorPhase { coordinator.phase }

    func prepare() async throws -> PreparedAVPlayerItem {
        if let prepared { return prepared }
        let preparationStarted = ContinuousClock.now
        let sourceTask = graph.registry.outputResourceContextSnapshot()?.sourceTask
        let attemptIdentity = UUID().uuidString
        let attemptMarker = "native_prepare_begin_\(attemptIdentity)"
        diagnosticAttemptMarker = attemptMarker
        let session = item.outputLifecycleEpoch.backendIdentity.sessionIdentity
        let attemptScope = "fixture=Task21RealIntegration session=\(session.sessionID) "
            + "request=\(session.requestID.uuidString) "
            + "backend=\(item.outputLifecycleEpoch.backendIdentity.backendGeneration) "
            + "output=\(item.outputLifecycleEpoch.outputNonce) item=\(item.itemGeneration) "
            + "sourceTask=\(sourceTask.map { String($0.nonce) } ?? "nil")"
        PlaybackDiagnosticTracker.shared.append(attemptMarker)
        print("NATIVE_PREPARE_ATTEMPT_BEGIN attempt=\(attemptIdentity) \(attemptScope)")
        traceNativeStage("prepare-begin")
        let watchdog = nativeStageWatchdog()
        defer { watchdog.cancel() }
        reportNativePublication(stage: "prepare-begin", elapsed: .zero)
        let value: PreparedAVPlayerItem
        do {
            let ticket = try XCTUnwrap(sourceTask)
            guard graph.registry.startOutputPrepareOperation(ticket) else {
                throw backend.lastError ?? AVPlayerItemCoordinatorFailure.staleIdentity
            }
            traceNativeStage("prepare-join-begin")
            let completion = await graph.registry.joinOutputBackendOperation(ticket)
            traceNativeStage("prepare-join-return")
            guard case .succeeded = completion,
                  let result = backend.prepared else {
                throw backend.lastError ?? AVPlayerItemCoordinatorFailure.staleIdentity
            }
            value = result
        }
        catch {
            reportNativeStage(event: "prepare-failure")
            let failureItem = player.currentItem
            let failureItemTime = CMTimeGetSeconds(player.currentTime())
            reportNativePublication(stage: "prepare-failed",
                elapsed: preparationStarted.duration(to: .now))
            let history = PlaybackDiagnosticTracker.shared.recentHistory
            let attemptHistory = history.range(of: attemptMarker, options: .backwards)
                .map { String(history[$0.upperBound...]) } ?? "attempt_marker_not_retained"
            print("NATIVE_PREPARE_ATTEMPT_FAILURE attempt=\(attemptIdentity) "
                + "\(attemptScope) "
                + "elapsed=\(preparationStarted.duration(to: .now)) "
                + "phase=\(coordinator.phase) error=\(error) history=\(attemptHistory)")
            print("NATIVE_ADMISSION prepare-failed error=\(error) contextBytes=\(PlaybackResourceContextLedger.shared.chargedBytes) callbackCount=\(AVPlayerSDKCallbackLease.occupiedCount) phase=\(coordinator.phase) history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
            let ranges = failureItem?.loadedTimeRanges.map {
                let value = $0.timeRangeValue
                return "\(CMTimeGetSeconds(value.start))...\(CMTimeGetSeconds(value.end))"
            }.joined(separator: ",") ?? "nil"
            let seekable = failureItem?.seekableTimeRanges.map {
                let value = $0.timeRangeValue
                return "\(CMTimeGetSeconds(value.start))...\(CMTimeGetSeconds(value.end))"
            }.joined(separator: ",") ?? "nil"
            let duration = failureItem.map { CMTimeGetSeconds($0.duration) } ?? .nan
            let errorLog = await failureItem?.errorLog
            let errorEvents = errorLog?.events ?? []
            print("NATIVE_ITEM_ERROR_LOG count=\(errorEvents.count)")
            for event in errorEvents.suffix(4) {
                // This fixture only serves generated loopback media. Keep the
                // bounded diagnostic free of URLs, paths, and session tokens.
                let comment = (event.errorComment ?? "none").replacingOccurrences(
                    of: publication.declaration.token, with: "<session>")
                let safeComment = String(comment.prefix(512)).split(whereSeparator: \.isWhitespace)
                    .map { word in
                        word.contains("/") || word.contains("\\") ? "<resource>" : String(word)
                    }.joined(separator: " ")
                print("NATIVE_ITEM_ERROR domain=\(String(event.errorDomain.prefix(96))) "
                    + "status=\(event.errorStatusCode) comment=\(safeComment)")
            }
            let accessLog = await failureItem?.accessLog
            let accessEvents = accessLog?.events.count ?? 0
            throw NSError(domain: "Task21RealIntegration", code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "AVPlayer 准备失败；itemTime=\(failureItemTime)；"
                    + "loaded=\(ranges)；seekable=\(seekable)；duration=\(duration)；"
                    + "accessEvents=\(accessEvents)；底层：\(error)"])
        }
        prepared = value
        traceNativeStage("prepare-return")
        print("NATIVE_PREPARE_ATTEMPT_RETURN attempt=\(attemptIdentity) \(attemptScope) "
            + "elapsed=\(preparationStarted.duration(to: .now))")
        return value
    }

    private func reportNativePublication(stage: String, elapsed: Duration) {
        guard let snapshot = publication.publisher.visible else { return }
        let requests = server.acceptedGETSnapshot()
        for participant in snapshot.media.keys.sorted().prefix(2) {
            guard let media = snapshot.media[participant] else { continue }
            let prefix = "#EXT-X-TARGETDURATION:"
            let targetDuration = media.text.split(separator: "\n")
                .first(where: { $0.hasPrefix(prefix) })
                .flatMap { Int($0.dropFirst(prefix.count)) } ?? -1
            print("NATIVE_PUBLICATION stage=\(stage) elapsed=\(elapsed) "
                + "publication=\(snapshot.publicationSequence) participant=\(participant) "
                + "first=\(media.logicalSequences.first ?? 0) last=\(media.logicalSequences.last ?? 0) "
                + "segments=\(media.resources.count) targetDuration=\(targetDuration) "
                + "endList=\(media.text.hasSuffix("#EXT-X-ENDLIST\n")) "
                + "playlistGETs=\(requests.playlistCount) initializationGETs=\(requests.initializationCount) "
                + "mediaGETs=\(requests.mediaCount)")
        }
    }

    func playToEnd() async throws -> PlaybackResult {
        let watchdog = nativeStageWatchdog()
        defer { watchdog.cancel() }
        _ = try await prepare()
        guard let currentItem = player.currentItem else {
            throw AVPlayerItemCoordinatorFailure.noCurrentItem
        }
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        traceNativeStage("eos-activation-begin")
        guard let activationTicket = try graph.registry.beginOutputActivation(
            contextNonce: context.contextNonce
        ), graph.registry.startOutputActivationOperation(activationTicket),
              case .succeeded = await graph.registry.joinOutputBackendOperation(activationTicket),
              case .armed = backend.activationResult else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        traceNativeStage("eos-activation-return")
        let currentItemIdentity = ObjectIdentifier(currentItem)
        traceNativeStage("eos-notification-wait-begin")
        let reachedEnd = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await notification in NotificationCenter.default.notifications(
                    named: AVPlayerItem.didPlayToEndTimeNotification,
                    object: nil
                ) {
                    guard let item = notification.object as? AVPlayerItem,
                          ObjectIdentifier(item) == currentItemIdentity else { continue }
                    return true
                }
                return false
            }
            group.addTask {
                try await Task.sleep(for: .seconds(20))
                return false
            }
            defer { group.cancelAll() }
            let first = try await group.next() ?? false
            return first
        }
        traceNativeStage("eos-notification-wait-return")
        guard reachedEnd else { throw AVPlayerItemCoordinatorFailure.insufficientCoverage }
        try await fireNaturalEndDeadline()
        guard case .success = try await naturalEndTerminalResult() else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let timeline = try XCTUnwrap(prepared).identity.timelineMappingAuthority
        let firstItemTime = try ExactMediaTime(player.currentTime())
        let terminalDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while naturalEndObservation?.stableCurrentTime == nil,
              !hasRegisteredSuspend, ContinuousClock.now < terminalDeadline {
            await Task.yield()
        }
        let stableItemTime = try ExactMediaTime(player.currentTime())
        // AVPlayer currentTime 的任意 Int32 timescale 与 writer source origin 的精确
        // 和未必还能放进 CMTime 的 Int32 timescale。EOS 比较留在同一 item timeline：
        // 播放头与由 server authority 精确映射的 endpoint 可直接比较，不能用
        // Double 拼 source origin，也不能迫使 ExactMediaTime 接受不可表示分数。
        let endpointItemTime = try timeline.playerItemTime(
            for: publication.seed.endpoint.lastEffectiveEnd)
        let stableEnd = CMTimeGetSeconds(stableItemTime.cmTime)
        let endpoint = CMTimeGetSeconds(endpointItemTime.cmTime)
        return PlaybackResult(presentedEnd: stableEnd, endpointEnd: endpoint,
            didReachStableEnd: firstItemTime == stableItemTime
                && naturalEndObservation?.stableCurrentTime == stableItemTime)
    }

    func reportIndependentAudioProbeExpectation() throws {
        let identity = try XCTUnwrap(prepared).identity
        let seed = publication.seed
        let firstInput = try XCTUnwrap(seed.encodedBuffers.first)
        let inputBase = try ExactMediaTime(CMSampleBufferGetOutputPresentationTimeStamp(firstInput))
        let originalFrames = seed.streamSummary.realSampleCount
        let inputEnd = try inputBase.adding(ExactMediaTime(value: originalFrames, timescale: 48_000))
        let sourceEnd = try inputEnd.adding(seed.endpoint.timelineOffset)
        let itemEnd = try identity.timelineMappingAuthority.playerItemTime(for: sourceEnd)
        // These expectations never enter the tap accumulator or crop its output.
        // The fixture plays a suffix; originalFrames describes all eight seconds.
        print("AAC_TAP_EXPECT \(diagnosticScope) originalFrames=\(originalFrames) inputBase=\(inputBase) "
            + "inputEnd=\(inputEnd) writerOffset=\(seed.endpoint.timelineOffset) sourceEnd=\(sourceEnd) "
            + "sourceEntry=\(identity.mediaTime) itemEntry=\(identity.playerItemTime) itemEnd=\(itemEnd)")
    }

    func activateForFinalEOSProbe() async throws {
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        guard let activationTicket = try graph.registry.beginOutputActivation(
            contextNonce: context.contextNonce
        ), graph.registry.startOutputActivationOperation(activationTicket),
              case .succeeded = await graph.registry.joinOutputBackendOperation(activationTicket),
              case .armed = backend.activationResult else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
    }

    func verifyNativePauseResumeConnections() async throws {
        _ = try await prepare()
        let physicalItem = try XCTUnwrap(player.currentItem)
        XCTAssertFalse(driver.disconnectedFromSystemAudio)
        var priorReceipt: AVPlayerQuiescenceReceipt?
        for cycle in 0..<2 {
            backend.clearActivationResult()
            try await activateForFinalEOSProbe()
            XCTAssertFalse(driver.disconnectedFromSystemAudio)
            XCTAssertTrue(player.currentItem === physicalItem)
            if let priorReceipt { XCTAssertFalse(coordinator.accept(priorReceipt)) }
            let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
                reason: .pause, at: graph.registry.clock.nowNanoseconds))
            let joined = await graph.registry.joinOutputBackendOperations(owner: owner)
            XCTAssertTrue(joined, "Native pause cycle \(cycle) must join its original activation")
            let suspend = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.suspend)
            XCTAssertTrue(graph.registry.startOutputSuspendOperation(suspend.task, owner: owner),
                "Native pause cycle \(cycle) must retain the original owner's first-start admission")
            guard case .succeeded = await graph.registry.joinOutputBackendOperation(suspend.task) else {
                throw backend.lastError ?? AVPlayerItemCoordinatorFailure.operationInFlight
            }
            let receipt = try XCTUnwrap(backend.quiescenceReceipt)
            XCTAssertTrue(coordinator.accept(receipt))
            XCTAssertTrue(driver.disconnectedFromSystemAudio)
            XCTAssertEqual(player.rate, 0)
            XCTAssertTrue(player.currentItem === physicalItem)
            priorReceipt = receipt
            if cycle == 0 { XCTAssertTrue(graph.registry.finishOutputPause(owner: owner)) }
        }
    }

    /// Native control/callback liveness only. Clock movement locates a real
    /// mid-play pause; it is never used as evidence of delivered audio frames.
    func verifyNativeProgressedPauseResumeWithPrepaidCallbacks() async throws {
        let original = try await prepare()
        let physical = try XCTUnwrap(player.currentItem)
        let timeline = original.identity.timelineMappingAuthority
        let originalSelection = coordinator.selectedRenditions
        let quarterSecond = ExactMediaTime(value: 1, timescale: 4)

        @MainActor func requireSameScope() throws {
            XCTAssertTrue(player.currentItem === physical)
            XCTAssertEqual(driver.currentItemIdentity, original.item)
            XCTAssertEqual(coordinator.currentItemIdentity, original.item)
            XCTAssertEqual(coordinator.selectedRenditions, originalSelection)
            XCTAssertTrue(try XCTUnwrap(prepared).identity.timelineMappingAuthority === timeline)
            // Read only the MainActor-owned DEBUG reference, never private concurrent
            // pool credit fields or fabricated mapping/cursor capabilities.
            XCTAssertTrue(coordinator.preparedTimelineMappingForTesting === timeline)
        }

        @MainActor func awaitControlProgress(from start: ExactMediaTime) async throws {
            let target = try start.adding(quarterSecond)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while CMTimeCompare(player.currentTime(), target.cmTime) < 0,
                  ContinuousClock.now < deadline {
                try Task.checkCancellation()
                try requireSameScope()
                await Self.awaitMainQueueTurn()
            }
            guard player.rate > 0, CMTimeCompare(player.currentTime(), target.cmTime) >= 0 else {
                throw AVPlayerItemCoordinatorFailure.operationInFlight
            }
        }

        @MainActor func ownedPause() async throws
            -> (AVPlayerQuiescenceReceipt, AVPlayerPausedCursorBinding) {
            let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
                reason: .pause, at: graph.registry.clock.nowNanoseconds))
            let joined = await graph.registry.joinOutputBackendOperations(owner: owner)
            XCTAssertTrue(joined)
            let suspend = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.suspend)
            XCTAssertTrue(graph.registry.startOutputSuspendOperation(suspend.task, owner: owner))
            guard case .succeeded = await graph.registry.joinOutputBackendOperation(suspend.task) else {
                throw backend.lastError ?? AVPlayerItemCoordinatorFailure.operationInFlight
            }
            let receipt = try XCTUnwrap(backend.quiescenceReceipt)
            XCTAssertTrue(coordinator.accept(receipt))
            let cursor = try XCTUnwrap(coordinator.capturedPausedCursor(for: receipt))
            XCTAssertTrue(cursor.stopIdentity === receipt.identity)
            XCTAssertEqual(cursor.item, original.item)
            XCTAssertEqual(cursor.physicalItemIdentity, ObjectIdentifier(physical))
            XCTAssertTrue(driver.disconnectedFromSystemAudio)
            XCTAssertEqual(player.rate, 0)
            try requireSameScope()
            XCTAssertTrue(graph.registry.finishOutputPause(owner: owner))
            return (receipt, cursor)
        }

        // This is the normal Registry initial activation, not a test player.play().
        try await activateForFinalEOSProbe()
        try await awaitControlProgress(from: original.identity.playerItemTime)
        let (predecessor, captured) = try await ownedPause()
        XCTAssertGreaterThanOrEqual(CMTimeCompare(captured.time.cmTime,
            try original.identity.playerItemTime.adding(quarterSecond).cmTime), 0)
        let sourceCursor = try timeline.sourceTime(for: captured.time)
        let endpoint = try XCTUnwrap(timeline.aacEndpointReceipt)
        XCTAssertLessThanOrEqual(CMTimeCompare(
            try sourceCursor.adding(original.minimumCoverageDuration).cmTime,
            endpoint.lastEffectiveEnd.cmTime), 0,
            "This control gate deliberately requires a full ordinary lead")
        XCTAssertNil(nativePausedResumePoolForDiagnostics())
        XCTAssertEqual(driver.activeWaiterCount, 0)
        print("NATIVE_PROGRESS_RESUME paused item=\(original.item.itemGeneration) "
            + "cursor=\(captured.time) mapping=\(ObjectIdentifier(timeline)) callbacks=\(AVPlayerSDKCallbackLease.occupiedCount)")

        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(contextNonce: context.contextNonce))
        backend.clearActivationResult()
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
        let observationState = Task21NativeResumeObservationState()
        var timedOut = false
        var sampledSeek = false
        var sampledLoaded = false
        var sampledPreroll = false
        var sawReturnWaiter = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let observation = Task { @MainActor in
            while !observationState.finished {
                // Reflection reads only the MainActor-owned pool reference. All
                // mutable credit/waiter state stays behind its existing lock API.
                if let pool = nativePausedResumePoolForDiagnostics() {
                    if let observedPoolIdentity = observationState.poolIdentity {
                        XCTAssertEqual(ObjectIdentifier(pool), observedPoolIdentity)
                    } else {
                        observationState.poolIdentity = ObjectIdentifier(pool)
                        observationState.pool = pool
                        let usage = pool.allocationUsage()
                        XCTAssertNotNil(usage)
                        if let usage {
                            print("NATIVE_PROGRESS_RESUME pool=\(ObjectIdentifier(pool)) "
                                + "rootBytes=\(usage.pool) contextTokenBytes=\(usage.context) applicationTokenBytes=\(usage.application)")
                        }
                    }
                    sawReturnWaiter = sawReturnWaiter || pool.hasOperationReturnWaiter
                }
                if let phase = driver.prepareWait.activePhase {
                    XCTAssertEqual(player.rate, 0,
                        "Every sampled in-flight resume prerequisite must still be paused")
                    switch phase {
                    case .seek: sampledSeek = true
                    case .loaded: sampledLoaded = true
                    case .preroll:
                        sampledPreroll = true
                        XCTAssertEqual(try? ExactMediaTime(player.currentTime()), captured.time)
                    default: break
                    }
                }
                if ContinuousClock.now >= deadline {
                    timedOut = true
                    // Cancel/join/rollback through the real Registry owner. Never
                    // fabricate callback completion or return a borrowed credit.
                    try await stopAndRetireRegistryOutput()
                    return
                }
                await Self.awaitMainQueueTurn()
            }
        }
        let result = await graph.registry.joinOutputBackendOperation(activation)
        observationState.finished = true
        try await observation.value
        guard !timedOut, case .succeeded = result, case .armed = backend.activationResult else {
            throw backend.lastActivationError ?? AVPlayerItemCoordinatorFailure.operationInFlight
        }
        try requireSameScope()
        XCTAssertFalse(driver.disconnectedFromSystemAudio)
        XCTAssertGreaterThan(player.rate, 0)
        XCTAssertEqual(driver.activeWaiterCount, 0)
        XCTAssertFalse(coordinator.accept(predecessor))
        XCTAssertNil(coordinator.capturedPausedCursor(for: predecessor))
        // The actual driver's pool remains retained for protected rollback after
        // successful play. Successful serial operation reuse requires preceding
        // native callback deinit; global occupiedCount cannot prove borrow state.
        do {
            let pool = try XCTUnwrap(nativePausedResumePoolForDiagnostics())
            if let observedPoolIdentity = observationState.poolIdentity { XCTAssertEqual(ObjectIdentifier(pool), observedPoolIdentity) }
            observationState.pool = pool
            observationState.poolIdentity = ObjectIdentifier(pool)
            XCTAssertFalse(pool.hasOperationReturnWaiter)
        }
        print("NATIVE_PROGRESS_RESUME armed sampledSeek=\(sampledSeek) sampledLoaded=\(sampledLoaded) "
            + "sampledPreroll=\(sampledPreroll) sawReturnWaiter=\(sawReturnWaiter) "
            + "pool=\(String(describing: observationState.poolIdentity)) "
            + "loadedCallbackGuaranteed=false prePlayExactReadbackGuaranteed=false completeAllocationGraphMeasured=false")
        try await awaitControlProgress(from: captured.time)
        let (successor, successorCursor) = try await ownedPause()
        XCTAssertFalse(successor.identity === predecessor.identity)
        XCTAssertGreaterThanOrEqual(CMTimeCompare(successorCursor.time.cmTime,
            try captured.time.adding(quarterSecond).cmTime), 0)
        XCTAssertEqual(captured.physicalItemIdentity, successorCursor.physicalItemIdentity)
        XCTAssertNil(nativePausedResumePoolForDiagnostics())
        let drainDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while observationState.pool != nil, ContinuousClock.now < drainDeadline {
            await Self.awaitMainQueueTurn()
        }
        XCTAssertNil(observationState.pool, "Original native callback aliases must release the retired pool")
        XCTAssertEqual(driver.activeWaiterCount, 0)
        XCTAssertEqual(backend.suspendCallCount, 2)
        // The test's existing Owner teardown performs terminal retirement and
        // checks physical driver, SDK callback and both allocation-ledger baselines.
    }

    private func nativePausedResumePoolForDiagnostics() -> AVPlayerSDKCallbackCreditPool? {
        driver.pausedResumeCallbackPoolForTesting
    }

    func verifyStopRacingNaturalEndPublication(stopFirst: Bool) async throws {
        inspectPreparationStorage(stage: "installed")
        _ = try await prepare()
        inspectPreparationStorage(stage: "prepared")
        try await activateForFinalEOSProbe()
        player.pause()
        XCTAssertLessThan(CMTimeCompare(player.currentTime(), try endpointItemTime.cmTime), 0,
            "夹具在准备播放头投递提前EOS；终态应由两次稳定直接读取判为endpointMismatch")
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: player.currentItem)
        try await waitForNaturalEndDeadline()
        XCTAssertTrue(deadlineScheduler.fireNext())
        // fireNext已取出原callback，但其MainActor发布尚未运行。同步stop CAS能确定赢下此序。
        if !stopFirst {
            let result = try await naturalEndTerminalResult()
            XCTAssertEqual(result, .failure(.endpointMismatch), "先到的准确失败终态应发布一次")
        }
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        XCTAssertNotNil(try graph.coordinator.begin(contextNonce: context.contextNonce,
            reason: .stop, at: graph.registry.clock.nowNanoseconds))
        await Self.awaitMainQueueTurn()
        if stopFirst {
            XCTAssertNil(driver.naturalEndTerminalResult, "interval先关闭必须抑制已出队终态")
        } else {
            XCTAssertEqual(driver.naturalEndTerminalResult, .failure(.endpointMismatch),
                "已发布终态保持原结果")
        }
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(driver.fixedTimerCount, 0)
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 0)
        inspectPreparationStorage(stage: "closed-interval")
    }

    func verifyEndpointReadAcrossLaterPausedRelay(coalescedPause: Bool = false) async throws {
        print("COALESCED_EOS_STAGE coalesced=\(coalescedPause) phase=activation_begin")
        try await activateForFinalEOSProbe()
        guard case .armed(let activation) = backend.activationResult else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        let physical = try XCTUnwrap(player.currentItem)
        if coalescedPause {
            player.pause()
            XCTAssertEqual(player.timeControlStatus, .paused)
            // Queue the matching status in the real installed hub without
            // yielding. The private NotificationCenter observer then adds the
            // actual endpoint token to this same delivery. This controls relay
            // batching, not AVFoundation's native callback arrival order.
            driver.eventHub.receive(.paused, item: item, activation: activation)
        }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: physical)
        if coalescedPause {
            XCTAssertNil(driver.naturalEndObservation,
                         "Neither event may deliver before the shared main-queue batch")
            XCTAssertEqual(coordinator.invalidationCount, 0)
            XCTAssertEqual(deadlineScheduler.activeSlotCount, 0)
        }
        try await waitForNaturalEndDeadline()
        print("COALESCED_EOS_STAGE coalesced=\(coalescedPause) phase=first_read_admitted")
        let firstRead = try XCTUnwrap(driver.naturalEndObservation).firstCurrentTime
        let originalDeadline = try XCTUnwrap(deadlineScheduler.nextIdentity)
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 1)
        XCTAssertNil(driver.naturalEndTerminalResult)
        // The default case delivers paused in a later native KVO/main-queue
        // batch; the coalesced case must have admitted the same bounded read.
        if !coalescedPause { player.pause() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (coordinator.lastPublishedTimeControlStatus != .paused
               || player.rate != 0 || player.timeControlStatus != .paused),
              !hasRegisteredSuspend, ContinuousClock.now < deadline {
            await Self.awaitMainQueueTurn()
        }
        XCTAssertEqual(coordinator.lastPublishedTimeControlStatus, .paused)
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(player.timeControlStatus, .paused,
                       "The strict pending query requires a physically paused item")
        XCTAssertEqual(driver.naturalEndObservation?.firstCurrentTime, firstRead,
                       "Waiting for native pause must not replace the admitted first read")
        XCTAssertEqual(deadlineScheduler.nextIdentity, originalDeadline,
                       "Waiting for native pause must not renew the original deadline")
        XCTAssertFalse(hasRegisteredSuspend,
                       "An admitted endpoint read must retain its original bounded second read")
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 1)
        guard !hasRegisteredSuspend, deadlineScheduler.activeSlotCount == 1 else { return }
        XCTAssertTrue(driver.hasPendingNaturalEndVerification(item: item, activation: activation),
                      "The matching item/activation must retain its first read and original deadline; coalesced=\(coalescedPause)")
        XCTAssertFalse(driver.hasPendingNaturalEndVerification(
            item: Task21Fixtures.staleGenerationItem(from: item), activation: activation))
        let staleActivation = ActivationEpoch(outputLifecycleEpoch: activation.outputLifecycleEpoch,
            audioAdmissionFenceRevision: activation.audioAdmissionFenceRevision,
            activationNonce: activation.activationNonce + 1)
        XCTAssertFalse(driver.hasPendingNaturalEndVerification(item: item, activation: staleActivation))
        let changedTime = try firstRead.adding(Task21Fixtures.time(1))
        XCTAssertLessThan(CMTimeCompare(changedTime.cmTime, try endpointItemTime.cmTime), 0)
        let secondRead = try await seekAndAwaitCompletion(to: changedTime, expectedItem: physical)
        XCTAssertNotEqual(secondRead, firstRead)
        XCTAssertTrue(deadlineScheduler.fireNext(),
                      "The original second-read deadline must still be fireable; coalesced=\(coalescedPause)")
        print("COALESCED_EOS_STAGE coalesced=\(coalescedPause) phase=second_read_fired")
        let terminal = try await naturalEndTerminalResult()
        XCTAssertEqual(terminal, .failure(.unstableDirectRead),
                       "Deferring paused cannot turn a changed native second read into EOS success")
        XCTAssertFalse(driver.hasPendingNaturalEndVerification(item: item, activation: activation))
        let retired = await waitForRegisteredSuspend()
        XCTAssertTrue(retired,
                      "The failed second read must reach exactly one Registry suspend and retirement; coalesced=\(coalescedPause) suspend=\(backendSuspendCount) retire=\(backendRetireCount)")
        XCTAssertEqual(backendRetireCount, 1)
    }

    func verifyUnexpectedPauseWithoutEndpointNotification() async throws {
        try await activateForFinalEOSProbe()
        guard case .armed(let activation) = backend.activationResult else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        XCTAssertNil(driver.naturalEndObservation)
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 0)
        player.pause()
        XCTAssertFalse(driver.hasPendingNaturalEndVerification(item: item, activation: activation))
        let retired = await waitForRegisteredSuspend()
        XCTAssertTrue(retired,
                      "A finite endpoint alone must not exempt an unexpected native pause")
        XCTAssertEqual(backendRetireCount, 1)
        XCTAssertNil(driver.naturalEndObservation)
        XCTAssertNil(driver.naturalEndTerminalResult)
    }

    func verifyAccessFaultWhileEndpointReadIsPending() async throws {
        try await activateForFinalEOSProbe()
        guard case .armed(let activation) = backend.activationResult else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        let physical = try XCTUnwrap(player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: physical)
        try await waitForNaturalEndDeadline()
        player.pause()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while coordinator.lastPublishedTimeControlStatus != .paused,
              !hasRegisteredSuspend, ContinuousClock.now < deadline {
            await Self.awaitMainQueueTurn()
        }
        XCTAssertEqual(coordinator.lastPublishedTimeControlStatus, .paused)
        XCTAssertFalse(hasRegisteredSuspend)
        XCTAssertTrue(driver.hasPendingNaturalEndVerification(item: item, activation: activation))
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 1)
        let lateRead = try XCTUnwrap(deadlineScheduler.retainNextCallback())
        var malformed = try XCTUnwrap(URLComponents(url: itemURL,
                                                    resolvingAgainstBaseURL: false))
        malformed.percentEncodedPath += "/%2e%2e/media.m4s"
        let uri = try XCTUnwrap(malformed.url)
        XCTAssertEqual(evidenceSource.classifyAccessLogURI(uri, itemURL: itemURL,
            item: item, publicationSequence: try XCTUnwrap(prepared).identity.publicationSequence,
            selected: coordinator.selectedRenditions.first), .invalidLocalResource)
        coordinator.observeAccessLogURI(uri, item: Task21Fixtures.staleGenerationItem(from: item))
        XCTAssertTrue(driver.hasPendingNaturalEndVerification(item: item, activation: activation),
                      "A stale item's access fault cannot cancel the current endpoint read")
        coordinator.observeAccessLogURI(uri, item: item)
        XCTAssertEqual(coordinator.state.phase, .stopping)
        XCTAssertEqual(coordinator.invalidationCount, 1)
        XCTAssertFalse(coordinator.requiresReplacementRetirement(item.outputLifecycleEpoch))
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(driver.fixedTimerCount, 0)
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 0)
        XCTAssertFalse(driver.hasPendingNaturalEndVerification(item: item, activation: activation))
        XCTAssertFalse(deadlineScheduler.fireNext())
        lateRead()
        await Self.awaitMainQueueTurn()
        XCTAssertNil(driver.naturalEndTerminalResult,
                     "The original second-read callback cannot publish EOS after an access fault")
        coordinator.observeAccessLogURI(uri, item: item)
        XCTAssertEqual(coordinator.invalidationCount, 1)
        do {
            _ = try await coordinator.prepareCurrentItem()
            XCTFail("The access fault must remain the current item's first failure")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .itemFailed)
        }
        // This fixture's test backend has no runtime failure relay. The separate
        // production-backend URI tests cover its first-error routing; here join
        // this same fixture's existing terminal owner after native cancellation.
        try await stopAndRetireRegistryOutput()
        XCTAssertEqual(backendSuspendCount, 1)
        XCTAssertEqual(backendRetireCount, 1)
        XCTAssertNil(graph.registry.outputResourceContextSnapshot())
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        lateRead()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: physical)
        await Self.awaitMainQueueTurn()
        XCTAssertNil(driver.naturalEndTerminalResult)
        XCTAssertFalse(driver.hasPendingNaturalEndVerification(item: item, activation: activation))
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 0)
    }

    func verifyCoalescedAccessFaultBeforeEndpoint() async throws {
        try await activateForFinalEOSProbe()
        guard case .armed(let activation) = backend.activationResult else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        let physical = try XCTUnwrap(player.currentItem)
        var malformed = try XCTUnwrap(URLComponents(url: itemURL,
                                                    resolvingAgainstBaseURL: false))
        malformed.percentEncodedPath += "/%2e%2e/media.m4s"
        let uri = try XCTUnwrap(malformed.url)
        XCTAssertEqual(driver.eventHub.classify(uri, item: item), .invalidLocalResource)
        // All three events enter the original installed hub in one actor turn.
        driver.eventHub.receive(uri, item: item)
        player.pause()
        driver.eventHub.receive(.paused, item: item, activation: activation)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: physical)
        XCTAssertEqual(driver.eventHub.pendingAccessFailure(item: item), .itemFailed)
        XCTAssertEqual(coordinator.invalidationCount, 0)
        XCTAssertNil(driver.naturalEndObservation)
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 0)
        await Self.awaitMainQueueTurn()
        XCTAssertEqual(coordinator.state.phase, .stopping)
        XCTAssertEqual(coordinator.invalidationCount, 1)
        XCTAssertFalse(driver.hasPendingNaturalEndVerification(item: item, activation: activation))
        XCTAssertEqual(deadlineScheduler.activeSlotCount, 0)
        XCTAssertNil(driver.naturalEndObservation?.stableCurrentTime)
        if case .success = driver.naturalEndTerminalResult {
            XCTFail("A coalesced endpoint cannot bless playback after the current access fault")
        }
        do {
            _ = try await coordinator.prepareCurrentItem()
            XCTFail("The current access fault must remain authoritative after both later relays")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .itemFailed)
        }
        XCTAssertFalse(coordinator.requiresReplacementRetirement(item.outputLifecycleEpoch))
        try await stopAndRetireRegistryOutput()
        XCTAssertEqual(backendSuspendCount, 1)
        XCTAssertEqual(backendRetireCount, 1)
        XCTAssertNil(graph.registry.outputResourceContextSnapshot())
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
    }

    private func inspectPreparationStorage(stage: String) {
        var allocations: [UInt: Int] = [:]
        func record(_ role: String, _ pointer: UnsafeRawPointer, _ bytes: Int) {
            let identity = UInt(bitPattern: pointer)
            if let existing = allocations[identity] { XCTAssertEqual(existing, bytes) }
            allocations[identity] = bytes
            print("TASK21_OWNER_STORAGE 真实driver-\(stage) \(role) identity=\(identity) actual=\(bytes)")
        }
        driver.inspectPreparationAllocations(record)
        coordinator.inspectRetainedPreparationRoots(record)
        inspectNativePreparationWeakSideTable("coordinator", coordinator, record)
        evidenceSource.inspectPreparationAllocations(record)
        server.inspectPreparationHistoryAllocations(record)
        print("TASK21_OWNER_STORAGE 真实driver-\(stage)部分根总计=\(allocations.values.reduce(0, +))")
    }

    func emitConstrainedEndpointMutation(sourceTime: ExactMediaTime) async throws {
        let itemTime = try XCTUnwrap(prepared).identity.timelineMappingAuthority
            .playerItemTime(for: sourceTime)
        guard let currentItem = player.currentItem else {
            throw AVPlayerItemCoordinatorFailure.noCurrentItem
        }
        currentItem.forwardPlaybackEndTime = itemTime.cmTime
        player.pause()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: currentItem)
        guard try await naturalEndTerminalResult()
                == .failure(.endpointMismatch) else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }

    func emitPrematureFinalEOS(sourceTime: ExactMediaTime) async throws {
        let itemTime = try XCTUnwrap(prepared).identity.timelineMappingAuthority
            .playerItemTime(for: sourceTime)
        _ = try await seekAndAwaitCompletion(to: itemTime, expectedItem: player.currentItem)
        player.pause()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: player.currentItem)
        try await fireNaturalEndDeadline()
        guard try await naturalEndTerminalResult()
                == .failure(.endpointMismatch) else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }

    func emitUnstableFinalEOS(firstSourceTime: ExactMediaTime,
                              secondSourceTime: ExactMediaTime) async throws {
        let timeline = try XCTUnwrap(prepared).identity.timelineMappingAuthority
        // 两个调用参数都已经是发布有效窗口内的位置；这里逐一精确映射，不能
        // 在 emitter 内反向解释或重新推导测试输入。
        let first = try timeline.playerItemTime(for: firstSourceTime)
        let second = try timeline.playerItemTime(for: secondSourceTime)
        guard let expectedItem = player.currentItem else {
            throw AVPlayerItemCoordinatorFailure.noCurrentItem
        }
        let expectedConstraint = expectedItem.forwardPlaybackEndTime
        let firstRead = try await seekAndAwaitCompletion(
            to: first, expectedItem: expectedItem)
        player.pause()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: expectedItem)
        try await waitForNaturalEndDeadline()
        let secondRead = try await seekAndAwaitCompletion(
            to: second, expectedItem: expectedItem)
        guard firstRead != secondRead,
              player.currentItem === expectedItem,
              CMTimeCompare(expectedItem.forwardPlaybackEndTime, expectedConstraint) == 0 else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        guard deadlineScheduler.fireNext() else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        guard try await naturalEndTerminalResult()
                == .failure(.unstableDirectRead) else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }

    func emitTimedOutFinalEOS(sourceTime: ExactMediaTime) async throws {
        let timeline = try XCTUnwrap(prepared).identity.timelineMappingAuthority
        let first = try timeline.playerItemTime(for: sourceTime.subtracting(
            Task21Fixtures.time(0.25)))
        guard let expectedItem = player.currentItem else {
            throw AVPlayerItemCoordinatorFailure.noCurrentItem
        }
        _ = try await seekAndAwaitCompletion(to: first, expectedItem: expectedItem)
        player.pause()
        guard deadlineScheduler.activeSlotCount == 0 else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        let occupied = deadlineScheduler.occupyAllSlots()
        guard occupied.count == 4 else {
            throw AVPlayerItemCoordinatorFailure.capacityExceeded
        }
        defer { occupied.forEach(deadlineScheduler.cancel) }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: expectedItem)
        guard try await naturalEndTerminalResult()
                == .failure(.deadlineCapacityExceeded) else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }

    private func seekAndAwaitCompletion(
        to target: ExactMediaTime,
        expectedItem: AVPlayerItem?
    ) async throws -> ExactMediaTime {
        guard let expectedItem, player.currentItem === expectedItem else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        let completion = FinalLockedSeekCompletion()
        player.seek(to: target.cmTime, toleranceBefore: .zero, toleranceAfter: .zero) {
            completion.resolve($0)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while completion.value == nil, ContinuousClock.now < deadline {
            await Self.awaitMainQueueTurn()
        }
        guard completion.value == true, player.currentItem === expectedItem else {
            expectedItem.cancelPendingSeeks()
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        return try ExactMediaTime(player.currentTime())
    }

    private func waitForNaturalEndDeadline() async throws {
        traceNativeStage("eos-deadline-wait-begin")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while deadlineScheduler.activeSlotCount == 0,
              driver.naturalEndTerminalResult == nil,
              ContinuousClock.now < deadline {
            await Self.awaitMainQueueTurn()
        }
        guard driver.naturalEndTerminalResult == nil,
              deadlineScheduler.activeSlotCount == 1 else {
            reportNativeStage(event: "eos-deadline-wait-failure")
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        traceNativeStage("eos-deadline-wait-return")
    }

    private func fireNaturalEndDeadline() async throws {
        try await waitForNaturalEndDeadline()
        guard deadlineScheduler.fireNext() else {
            reportNativeStage(event: "eos-deadline-fire-failure")
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        traceNativeStage("eos-deadline-fired")
    }

    private func naturalEndTerminalResult() async throws
        -> AVPlayerNaturalEndTerminalResult {
        traceNativeStage("eos-terminal-wait-begin")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while driver.naturalEndTerminalResult == nil,
              ContinuousClock.now < deadline {
            await Self.awaitMainQueueTurn()
        }
        guard let result = driver.naturalEndTerminalResult else {
            reportNativeStage(event: "eos-terminal-wait-failure")
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        traceNativeStage("eos-terminal-wait-return")
        return result
    }

    func waitForRegisteredSuspend() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (backendSuspendCount == 0 || backendRetireCount == 0),
              ContinuousClock.now < deadline {
            await Self.awaitMainQueueTurn()
        }
        return backendSuspendCount == 1 && backendRetireCount == 1
    }

    /// `Task.yield()` 只让出 Swift executor，不能保证已经排入 main dispatch queue
    /// 的 AVPlayer relay/seek block 得到运行。这个无 sleep barrier 把 continuation
    /// 排在它们之后，既保持固定 deadline，又确保等待的是生产队列真实进展。
    nonisolated private static func awaitMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func validateEndpoint() throws {
        guard prepared != nil,
              let completed = evidenceSource.retainedCompletedPublicationEvidence() else {
            throw AVPlayerItemCoordinatorFailure.noCurrentItem
        }
        try AVPlayerAACEndpointValidator.validate(
            authority: publication.seed.endpointAuthority,
            completedPublication: completed
        )
    }

    /// endpoint admission 的系统媒体链不依赖 AVPlayer readiness：真实 GET 让
    /// Loopback 的 full-body send terminal 签发 Task20 publication evidence。
    func validateEndpointThroughCompletedSocketBodies() async throws {
        let basis = try await primeCompletedSocketBodies()
        // This endpoint-only probe is the evidence consumer. A native prepare
        // must instead own this freeze after its seek/loaded coverage checks.
        let completed = try XCTUnwrap(server.freezePreparationCompletedEvidence(
            owner: basis.preparationOwner))
        try AVPlayerAACEndpointValidator.validate(
            authority: publication.seed.endpointAuthority,
            completedPublication: completed
        )
    }

    /// Prime real body/send-terminal facts without freezing the preparation owner
    /// or consuming its writer endpoint; production prepare owns both transitions.
    @discardableResult
    func primeCompletedSocketBodies() async throws
        -> LoopbackPreparationPublicationBasis {
        guard let media = publication.publisher.visible?.media[2] else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let keys = media.initializationResources + media.resources
        var urls = [itemURL]
        urls.append(contentsOf: try keys.map { key in
            let path = try server.path(for: key)
            guard let url = URL(string: path, relativeTo: server.baseURL)?.absoluteURL else {
                throw LoopbackHTTPServerError.invalidConfiguration
            }
            return url
        })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for url in urls {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (body, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200, !body.isEmpty else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
        }
        // endpoint admission 只消费冻结 playlist 实际引用且完成 full-body terminal 的 URL；
        // writer 中未进入当前呈现窗口的旧 backing 不属于 HTTP 完成前提。
        let expectedMediaKeys = Set(media.resources)
        var completed: LoopbackPreparationPublicationBasis?
        for _ in 0..<100 {
            if let evidence = evidenceSource.preparationPublicationBasis(
                itemURL: itemURL,
                item: item,
                publicationSequence: try XCTUnwrap(
                    publication.publisher.visible?.publicationSequence
                )
            ), let participant = evidence.participants.first(where: {
                   $0.participantID
                    == publication.seed.endpoint.binding.publicationParticipantID.rawValue
               }) {
                // This is deliberately still a live (unfrozen) completion view.
                // map may size an Array from count before another response adds
                // a completed resource, invalidating that allocation assumption.
                var observedKeys = Set<HLSResourceKey>()
                for resource in participant.completedMedia { observedKeys.insert(resource.key) }
                if observedKeys.isSuperset(of: expectedMediaKeys) {
                    completed = evidence
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let completed else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        XCTAssertFalse(completed.preparationOwner.completionIsFrozen,
                       "HTTP priming must leave the production preparation owner unfrozen")
        return completed
    }

    func shutdown() {
        player.pause()
        driver.replaceCurrentItemWithNil(item: item)
        let ticket = server.closeAdmission()
        guard finalWaitUntil(timeout: 2, condition: {
            server.usage.connections == 0 && server.usage.activeResponses == 0
        }) else {
            XCTFail("非 EOS 夹具关闭后仍有 socket owner")
            return
        }
        do {
            try server.drain(cleanupTicket: ticket)
            try server.retire(cleanupTicket: ticket)
        } catch {
            XCTFail("非 EOS 夹具 server cleanup 失败：\(error)")
        }
    }

    private func shutdownThroughRegistry() async throws {
        traceNativeStage("owned-shutdown-begin")
        let watchdog = nativeStageWatchdog()
        defer { watchdog.cancel() }
        var cleanupError: (any Error)?
        do { try await stopStartupProducer() }
        catch { cleanupError = error }
        do {
            try await stopAndRetireRegistryOutput()
            guard coordinator.currentItemIdentity == nil,
                  coordinator.phase == .quiescent else {
                throw AVPlayerItemCoordinatorFailure.operationInFlight
            }
        } catch {
            reportNativeStage(event: "owned-shutdown-failure")
            if cleanupError == nil { cleanupError = error }
            else { XCTFail("Native fixture Registry cleanup also failed: \(error)") }
            // A failed claim may still have an original registered runner. Join
            // that task before retiring this test's exact observation owners.
            await graph.registry.joinOwnedTerminalCleanup(
                session: item.outputLifecycleEpoch.backendIdentity.sessionIdentity)
            traceNativeStage("fallback-owned-join-return")
            driver.pause(item: item)
            traceNativeStage("fallback-pause-return")
            driver.replaceCurrentItemWithNil(item: item)
            traceNativeStage("fallback-detach-return")
            driver.removeObservers(item: item)
            evidenceSource.retirePreparation()
            traceNativeStage("fallback-source-retire-return")
            // This fallback signs no quiescence receipt and retains the failure.
            // Native callbacks keep their leases until their actual completion.
        }
        do {
            try await closeAndRetireServer()
        } catch {
            if cleanupError == nil { cleanupError = error }
            else { XCTFail("Native fixture HTTP cleanup also failed: \(error)") }
        }
        if let cleanupError { throw cleanupError }
        traceNativeStage("owned-shutdown-return")
    }

    private func closeAndRetireServer() async throws {
        traceNativeStage("http-close-begin")
        let ticket = server.closeAdmission()
        traceNativeStage("http-close-return")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (server.usage.connections != 0 || server.usage.activeResponses != 0),
              ContinuousClock.now < deadline {
            await Self.awaitMainQueueTurn()
        }
        guard server.usage.connections == 0, server.usage.activeResponses == 0 else {
            reportNativeStage(event: "http-owner-drain-failure")
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        traceNativeStage("http-owner-drain-return")
        try server.drain(cleanupTicket: ticket)
        traceNativeStage("http-drain-return")
        try server.retire(cleanupTicket: ticket)
        traceNativeStage("http-retire-return")
        guard server.usage.distinctBackingBytes == 0,
              server.usage.parserAndStagingBytes == 0 else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
    }

    /// Final EOS 夹具先加入或登记 Registry 唯一 terminal cleanup，等真实
    /// quiescence/retirement 后才卸载 item；随后关闭 HTTP admission 并证明
    /// socket/send owner 全部归零。任何一层失败都向测试传播。
    func teardown() async throws {
        traceNativeStage("eos-teardown-begin")
        let watchdog = nativeStageWatchdog()
        defer { watchdog.cancel() }
        var producerError: (any Error)?
        do { try await stopStartupProducer() }
        catch { producerError = error }
        try await stopAndRetireRegistryOutput()
        guard coordinator.currentItemIdentity == nil,
              coordinator.phase == .quiescent else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        let retainedMetadata = publication.store.preparationLeaseChargeSnapshot(
            ownerSlot: evidenceSource.preparationOwner.slot)
        traceNativeStage("eos-http-close-begin")
        let ticket = server.closeAdmission()
        traceNativeStage("eos-http-close-return")
        let drainDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(try server.drainIfIdle(cleanupTicket: ticket)) {
            guard ContinuousClock.now < drainDeadline else {
                throw AVPlayerItemCoordinatorFailure.operationInFlight
            }
            await Self.awaitMainQueueTurn()
        }
        traceNativeStage("eos-http-owner-drain-return")
        traceNativeStage("eos-http-drain-return")
        try server.retire(cleanupTicket: ticket)
        traceNativeStage("eos-http-retire-return")
        guard server.usage.connections == 0,
              server.usage.activeResponses == 0,
              server.usage.distinctBackingBytes == 0,
              server.usage.parserAndStagingBytes == 0 else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        let remainingMetadata = publication.store.preparationLeaseChargeSnapshot(
            ownerSlot: evidenceSource.preparationOwner.slot)
        XCTAssertEqual(Set(remainingMetadata.identities), Set(retainedMetadata.identities),
                       "夹具仍持 prepared/mapping 原 owner，真实退役不能抢退其 metadata 租约")
        XCTAssertEqual(remainingMetadata.charge, retainedMetadata.charge)
        XCTAssertTrue(remainingMetadata.charge.allReservationsRegistered)
        // usage.applicationChargedBytes is the process-wide ledger, not this
        // store's metadata alone. The fixture still owns driver/coordinator,
        // frozen preparation, and selection escrows after physical socket retirement.
        let callbackDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline,
              ContinuousClock.now < callbackDeadline {
            await Self.awaitMainQueueTurn()
        }
        traceNativeStage("eos-callback-drain-return")
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline,
                       "physical SDK callback aliases must retire before checking settled escrow")
        // These are the exact original reservations still owned by this fixture:
        // driver core 12 KiB, coordinator 12 KiB, frozen preparation 19 KiB,
        // and its one completed audio-selection capability 1 KiB.
        let retainedFixtureContextBytes = (12 + 12 + 19 + 1) * 1_024
        let expectedContextBytes = resourceBaseline + retainedFixtureContextBytes
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, expectedContextBytes,
                       "a retired SDK callback or server-history owner must not hide in the subtotal")
        // The captured application baseline already includes global bookkeeping
        // and any preexisting context or metadata; count each allocation once.
        XCTAssertEqual(server.usage.applicationChargedBytes,
                       applicationBaseline + remainingMetadata.charge.chargedBytes
                           + retainedFixtureContextBytes,
                       "retired sockets leave exactly the baseline plus this fixture's retained owners")
        inspectPreparationStorage(stage: "quiescent-external-owner")
        traceNativeStage("eos-teardown-return")
        _ = publication
        if let producerError { throw producerError }
    }

    private func stopAndRetireRegistryOutput() async throws {
        traceNativeStage("registry-retirement-begin")
        try await stopAndRetireTask21RegistryOutput(graph: graph, backend: backend,
            diagnostic: { [weak self] stage in self?.traceNativeStage(stage) })
        traceNativeStage("registry-retirement-return")
    }
}

/// 通用准备负例也必须结束真实 Registry 责任；不能让 EOS 专用闸门将旧
/// backend→coordinator→source 留在原 runner 中，消耗后续测试的两 owner 准入。
@MainActor
func stopAndRetireTask21RegistryOutput(
    graph: OutputGraphFixture, backend: Task21RegistryBackend,
    diagnostic: (@MainActor (String) -> Void)? = nil
) async throws {
        guard let context = graph.registry.outputResourceContextSnapshot() else { return }
        // natural-end failure 可能已经登记 recovery suspend。必须在 join 原 runner
        // 之前于 Registry 同一事务把原 owner 升级为 terminal；这样沿用原 ticket /
        // lifecycle，replacement 的 current-owner CAS 会失效，不能先换出一个尚无
        // AVPlayerItem 对应物的新 lifecycle。
        let owner = try XCTUnwrap(graph.coordinator.begin(
            contextNonce: context.contextNonce,
            reason: .stop,
            at: graph.registry.clock.nowNanoseconds,
            teardown: true
        ))
        diagnostic?("registry-terminal-owner-claimed")
        let receiver = Task21FinalEOSCleanupReceiver(
            registry: graph.registry,
            audioLane: graph.lane
        )
        guard graph.registry.startOwnedTerminalCleanup(
            owner: owner,
            receiver: receiver,
            terminalState: .stopped
        ) else {
            backend.allowRetirementCompletion()
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        backend.allowRetirementCompletion()
        diagnostic?("registry-owned-join-begin")
        await graph.registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
        diagnostic?("registry-owned-join-return")
        try receiver.result()
        diagnostic?("registry-cleanup-result-return")
        guard graph.registry.outputResourceContextSnapshot() == nil,
              graph.registry.ownedResourceSnapshot() == nil,
              graph.registry.cleanupReservationSnapshot() == nil else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
}

@MainActor
func withFinalEOSFixture(
    _ body: @MainActor (Task21RealIntegrationFixture) async throws -> Void
) async throws {
    let fixture = try await Task21RealIntegrationFixture.makePreparedForFinalEOS()
    var operationError: (any Error)?
    do {
        fixture.traceNativeStage("eos-body-begin")
        try await body(fixture)
        fixture.traceNativeStage("eos-body-return")
    } catch {
        fixture.traceNativeFailure("eos-body-failure")
        print("FINAL_EOS_FAILURE phase=body error=\(error)")
        operationError = error
    }
    do {
        try await fixture.teardown()
    } catch {
        fixture.traceNativeFailure("eos-teardown-failure")
        print("FINAL_EOS_FAILURE phase=teardown error=\(error)")
        if let operationError {
            XCTFail("EOS 主断言失败后 cleanup 也失败：\(error)")
            throw operationError
        }
        throw error
    }
    if let operationError { throw operationError }
}

final class Task21LockedHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Task21RealHLSHarness?
    var value: Task21RealHLSHarness? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

final class Task21RealHLSHarness: @unchecked Sendable {
    let store: SealedMediaStore
    let seed: Task21RealAACSeed
    let avSeed: Task21RealAVSeed?
    let publisher: HLSPublicationCoordinator
    let declaration: HLSItemDeclaration
    private let finitePublicationClock: HLSNaturalEndPublicationClock?
    private let startupPrefix: Bool

    init(token: LoopbackSessionToken, seed: Task21RealAACSeed,
         avSeed: Task21RealAVSeed?, endList: Bool, startupPrefix: Bool = false,
         itemGeneration: UInt64 = 19) throws {
        self.seed = seed
        self.avSeed = avSeed
        self.startupPrefix = startupPrefix
        finitePublicationClock = startupPrefix || (avSeed != nil && endList)
            ? try HLSNaturalEndPublicationClock.make() : nil
        store = SealedMediaStore(loopbackSession: token, itemGeneration: itemGeneration)
        var declared = try Task19.declaration(audioOnly: avSeed == nil)
        declared.token = token.value
        declared.itemGeneration = itemGeneration
        XCTAssertEqual(seed.initialization.binding.itemGeneration.rawValue, itemGeneration,
            "The real replacement fixture must share its Registry-signed generation")
        if let avSeed {
            declared.video?.width = Int(avSeed.videoDimensions.width)
            declared.video?.height = Int(avSeed.videoDimensions.height)
            declared.video?.codec = avSeed.videoCodec
            declared.video?.frameRateMilli = 24_000
        }
        declaration = declared
        let candidate: HLSAudioCandidateRegistration?
        if avSeed == nil {
            candidate = try store.registerAudioCandidate(
                initialization: seed.initialization,
                proof: seed.proof,
                declaration: declared
            )
        } else {
            candidate = nil
        }
        let audioInitialization = avSeed?.audioInitialization ?? seed.initialization
        let audioProof = avSeed?.audioProof ?? seed.proof
        let audioRelay = avSeed?.audioRelay ?? seed.relay
        var participants = [HLSInitialParticipant(
            initialization: audioInitialization,
            proof: audioProof,
            relay: audioRelay,
            candidateTicket: candidate?.ticket,
            candidate: candidate,
            aacTerminalBinding: (avSeed?.endpointAuthority ?? seed.endpointAuthority)
                .terminalBinding,
            // Live prefixes retain their original rendition mapping. The finite
            // batch uses the original sealed writer endpoint; this writer never
            // claimed an incremental rendition-final receipt.
            aacRenditionBinding: startupPrefix
                ? (avSeed?.audioRenditionBinding ?? seed.renditionBinding)
                : (endList ? nil : avSeed?.audioRenditionBinding)
        )]
        if let avSeed {
            participants.insert(.init(initialization: avSeed.videoInitialization,
                proof: avSeed.videoProof, relay: avSeed.videoRelay,
                candidateTicket: nil), at: 0)
        }
        publisher = try HLSPublicationCoordinator(store: store,
            participants: participants,
            declaration: declared,
            anchor: .init(mediaOrigin: avSeed?.sourceOrigin ?? Task21Fixtures.time(0),
                          utcMilliseconds: 1_788_912_000_000),
            initialWindowMinimumSeconds: startupPrefix ? 3 : 6,
            publicationClock: finitePublicationClock)
        let audioPackets = avSeed?.audioPackets ?? seed.packets
        let videoPackets = avSeed?.videoPackets ?? []
        let terminalSequence = (avSeed?.endpointAuthority ?? seed.endpointAuthority)
            .receipt.terminalLogicalSequence
        let packetCount = startupPrefix
            ? audioPackets.prefix(while: { $0.object.logicalSequence < terminalSequence }).count
            : max(audioPackets.count, videoPackets.count)
        if startupPrefix {
            // Eight encoded audio seconds and the seven-block A/V seed already
            // supply six/seven genuine nonterminal segments. Never include the
            // terminal tail or synthesize EOF just to satisfy live startup.
            guard packetCount >= 6, packetCount <= 7,
                  avSeed == nil || (videoPackets.count >= packetCount
                    && (0..<packetCount).allSatisfy({
                        videoPackets[$0].object.logicalSequence == audioPackets[$0].object.logicalSequence
                    })) else { throw AVPlayerItemCoordinatorFailure.insufficientCoverage }
        }
        for index in 0..<packetCount {
            let now: Int64 = try finitePublicationClock?.now().logical
                ?? (index >= 6 ? 1_000_000_000 : 0)
            if videoPackets.indices.contains(index) {
                let packet = videoPackets[index]
                _ = try publisher.offer(packet.object, receipt: packet.receipt,
                    relay: packet.relay, ticket: publisher.ticket, now: now)
            }
            if audioPackets.indices.contains(index) {
                let packet = audioPackets[index]
                _ = try publisher.offer(packet.object, receipt: packet.receipt,
                    relay: packet.relay, ticket: publisher.ticket, now: now)
            }
        }
        if startupPrefix {
            guard publisher.visible != nil else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
        } else if avSeed != nil && !endList {
            // 首六段建立初始 master/media snapshot；第七段再由同一 publisher
            // 推进真实滑窗，使 requested 三秒后的下一解码段可被系统加载。
            _ = try publisher.publish(ticket: publisher.ticket,
                                      now: 1_000_000_000)
        } else if avSeed == nil {
            // writer endpoint 的 terminal tail 必须先经同 publisher 的 natural-end
            // CAS 进入真实 HTTP snapshot；测试是否自动播放到尾不改变这项 authority。
            _ = endList
            var now: Int64 = 1_000_000_000
            var reachedEnd = false
            for _ in 0..<8 {
                _ = try publisher.publish(ticket: publisher.ticket, now: now,
                                          naturalEnd: true)
                if publisher.visible?.media.values.allSatisfy({
                    $0.text.hasSuffix("#EXT-X-ENDLIST\n")
                }) == true {
                    reachedEnd = true
                    break
                }
                now += 1_000_000_000
            }
            guard reachedEnd else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
        }
    }

    func assertStartupPrefix(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(startupPrefix, file: file, line: line)
        let clock = try XCTUnwrap(finitePublicationClock, file: file, line: line)
        XCTAssertLessThanOrEqual(clock.knownAllocationUpperBoundBytes,
                                HLSNaturalEndPublicationClock.reservationBytes, file: file, line: line)
        let binding = try XCTUnwrap(avSeed?.audioRenditionBinding ?? seed.renditionBinding,
                                    file: file, line: line)
        let snapshot = try XCTUnwrap(publisher.visible, file: file, line: line)
        let participant = binding.publicationParticipantID.rawValue
        XCTAssertTrue(snapshot.aacRenditionBindings[participant] === binding, file: file, line: line)
        XCTAssertNil(binding.endpointAuthority, file: file, line: line)
        XCTAssertNil(binding.sealedHTTPReceipt, file: file, line: line)
        XCTAssertTrue(snapshot.coverage.isSixSegmentWindowEligible, file: file, line: line)
        XCTAssertTrue(snapshot.media.values.allSatisfy {
            (6...7).contains($0.logicalSequences.count)
                && !$0.text.contains("#EXT-X-ENDLIST")
        }, file: file, line: line)
        let endpoint = (avSeed?.endpointAuthority ?? seed.endpointAuthority).receipt
        XCTAssertFalse(snapshot.media[participant]?.resources.contains(endpoint.terminalMedia.key) == true,
                       "Startup cannot depend on an unrequested legacy endpoint tail", file: file, line: line)
    }

    func advanceStartupPrefix() async throws {
        guard startupPrefix, let clock = finitePublicationClock else {
            throw AVPlayerItemCoordinatorFailure.invalidTimeline
        }
        defer { clock.stopWaiting() }
        let initialPending = publisher.pendingLogicalSequenceCount
        let initialSequence = try XCTUnwrap(publisher.visible?.publicationSequence)
        guard initialPending <= 4 else { throw AVPlayerItemCoordinatorFailure.capacityExceeded }
        while publisher.pendingLogicalSequenceCount > 0 {
            try Task.checkCancellation()
            clock.consumeSignal()
            let ticket = publisher.ticket
            let instant = try clock.now()
            let before = publisher.pendingLogicalSequenceCount
            switch try publisher.publish(ticket: ticket, now: instant.logical) {
            case .published:
                XCTAssertEqual(publisher.pendingLogicalSequenceCount, before - 1)
                print("NATIVE_PREFIX_ADVANCE publication=\(publisher.ticket.publicationSequence) "
                    + "pending=\(publisher.pendingLogicalSequenceCount) logical=\(instant.logical)")
            case .waiting:
                let visible = try XCTUnwrap(publisher.visible)
                let last = try XCTUnwrap(visible.media.values.first?.logicalSequences.last)
                let nextSequence = try HLSChecked.increment(last)
                let nextVideoDuration = avSeed?.videoPackets.first {
                    $0.object.logicalSequence == nextSequence
                }?.receipt.presentationRange.duration ?? HLSChecked.one
                let interval = max(Int64(1_000_000_000), try HLSChecked.nanoseconds(nextVideoDuration))
                let earliest = try HLSChecked.add(try XCTUnwrap(ticket.previousPublishInstant), interval)
                let deadline = try XCTUnwrap(ticket.absoluteDeadline)
                let next = instant.logical < earliest ? min(earliest, deadline) : deadline
                guard next > instant.logical else { throw HLSPublicationFailure.deadlineExceeded }
                try await clock.wait(until: clock.monotonicDeadline(for: next, from: instant))
            case .accepted, .releasedOnly:
                throw HLSPublicationFailure.invalidSequence
            }
        }
        XCTAssertEqual(publisher.visible?.publicationSequence,
                       initialSequence + UInt64(initialPending))
        try assertStartupPrefix()
    }

    func publishFiniteAVEnd() async throws {
        let avSeed = try XCTUnwrap(avSeed)
        _ = try XCTUnwrap(finitePublicationClock)
        let initial = try XCTUnwrap(publisher.visible)
        let pending = publisher.pendingLogicalSequenceCount
        guard pending > 0 else { throw AVPlayerItemCoordinatorFailure.insufficientCoverage }
        let packetSets: [UInt64: [Task19Packet]] = [1: avSeed.videoPackets, 2: avSeed.audioPackets]
        let audioTail = try XCTUnwrap(avSeed.audioPackets.last)
        let videoTail = try XCTUnwrap(avSeed.videoPackets.last)
        print("NATIVE_FINITE_AV_TAIL audioSequence=\(audioTail.object.logicalSequence) "
            + "videoSequence=\(videoTail.object.logicalSequence) "
            + "audioCount=\(avSeed.audioPackets.count) videoCount=\(avSeed.videoPackets.count) "
            + "audioEnd=\(audioTail.receipt.presentationRange.end) "
            + "videoEnd=\(videoTail.receipt.presentationRange.end) pending=\(pending)")
        guard avSeed.audioPackets.map({ $0.object.logicalSequence })
                == avSeed.videoPackets.map({ $0.object.logicalSequence }),
              HLSResourceKey(audioTail.object) == avSeed.endpointAuthority.receipt.terminalMedia.key,
              audioTail.receipt.presentationRange.end
                == avSeed.endpointAuthority.receipt.terminalPhysicalEnd else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let result = try await publisher.drainNaturalEnd()
        XCTAssertEqual(result, .endListPublished)
        let final = try XCTUnwrap(publisher.visible)
        XCTAssertEqual(final.publicationSequence, initial.publicationSequence + UInt64(pending),
                       "Each pending real segment must consume its own publication transaction")
        XCTAssertEqual(publisher.pendingLogicalSequenceCount, 0)
        for (participant, packets) in packetSets {
            let first = try XCTUnwrap(initial.media[participant])
            let last = try XCTUnwrap(final.media[participant])
            XCTAssertEqual(Set(first.logicalSequences + last.logicalSequences),
                           Set(packets.map { $0.object.logicalSequence }),
                           "Every accepted packet in this short finite fixture must appear in a committed window")
            XCTAssertEqual(last.resources.last, packets.last.map { HLSResourceKey($0.object) })
            XCTAssertEqual(last.logicalSequences.last, audioTail.object.logicalSequence)
            XCTAssertEqual(last.text.components(separatedBy: "#EXT-X-ENDLIST").count - 1, 1)
            XCTAssertTrue(last.text.hasSuffix("#EXT-X-ENDLIST\n"))
        }
        XCTAssertThrowsError(try publisher.publish(ticket: publisher.ticket,
            now: try XCTUnwrap(publisher.ticket.previousPublishInstant), naturalEnd: true)) { error in
            XCTAssertEqual(error as? HLSPublicationFailure, .closed,
                           "The exact terminal publication must be unique")
        }
    }

}

/// 两个真实集成 selector 共享的 Task15→Task17 产物。媒体字节只来自系统 AAC encoder
/// 与 AVAssetWriter segment callback；这里不构造裸 AAC/fMP4 payload。
final class Task21RealAACSeed: @unchecked Sendable {
    let relay: SegmentReportRelay
    let initialization: SealedMediaObject
    let proof: EpochFormatProof
    let packets: [Task19Packet]
    let endpointAuthority: AACEffectiveEndpointAuthority
    let renditionBinding: AACRenditionTerminalBinding?
    var endpoint: AACEffectiveEndpointReceipt { endpointAuthority.receipt }
    let commonBoundaries: [ExactMediaTime]
    let liveEdge: ExactMediaTime
    let encodedBuffers: [CMSampleBuffer]
    let streamSummary: AACStreamSummary

    init(relay: SegmentReportRelay, initialization: SealedMediaObject,
                 proof: EpochFormatProof, packets: [Task19Packet],
                 endpointAuthority: AACEffectiveEndpointAuthority,
                 renditionBinding: AACRenditionTerminalBinding?,
                 encodedBuffers: [CMSampleBuffer], streamSummary: AACStreamSummary) throws {
        self.relay = relay
        self.initialization = initialization
        self.proof = proof
        self.packets = packets
        self.endpointAuthority = endpointAuthority
        self.renditionBinding = renditionBinding
        self.encodedBuffers = encodedBuffers
        self.streamSummary = streamSummary
        let effectiveEnd = endpointAuthority.receipt.lastEffectiveEnd
        let latestThreeSecondBoundary = try effectiveEnd.subtracting(
            ExactMediaTime(value: 3, timescale: 1)
        )
        commonBoundaries = Array(Set(
            packets.map(\.receipt.presentationRange.start) + [latestThreeSecondBoundary]
        )).sorted { CMTimeCompare($0.cmTime, $1.cmTime) < 0 }
        // PublicationCoverage 的共同末端必须是可呈现有效端点；writer 物理尾端 Q
        // 含 AAC trailing prime，不能拿来计算 E-3 秒的 prepared playhead。
        liveEdge = effectiveEnd
    }

    static func make(itemGeneration: UInt64 = 19,
                     outputLifecycleEpoch: OutputLifecycleEpoch? = nil,
                     layoutLabels: [RenditionChannelLabel] = [.l, .r],
                     retainRenditionBinding: Bool = false) async throws
        -> Task21RealAACSeed {
        try await makePending(itemGeneration: itemGeneration,
                              outputLifecycleEpoch: outputLifecycleEpoch,
                              layoutLabels: layoutLabels).finish(retainRenditionBinding: retainRenditionBinding)
    }

    /// 只等待不可变 bytes/format/timing 模板。这里不会创建 Registry、writer、
    /// backing、endpoint authority、publisher 或 server。
    static func warmEncodingTemplate() async throws {
        _ = try await stereoEncodedTemplateTask.value
    }

    /// 系统 encoder 只缓存深拷贝后的 bytes/format/timing 描述。每个 fixture 都从
    /// 描述重建独立 block/sample buffer；writer、backing、server、publication 与
    /// 一次性 authority 从不进入缓存，也不在并发 writer 之间共享。
    private static let stereoEncodedTemplateTask = Task<Task21AACEncodedTemplate, Error> {
        try await makeEncodedTemplate(layoutLabels: [.l, .r])
    }

    private static let surround51EncodedTemplateTask = Task<Task21AACEncodedTemplate, Error> {
        try await makeEncodedTemplate(layoutLabels: [.c, .l, .r, .ls, .rs, .lfe])
    }

    private static func makeEncodedTemplate(
        layoutLabels: [RenditionChannelLabel]
    ) async throws -> Task21AACEncodedTemplate {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: layoutLabels),
            capabilityVersion: "task21-real-avplayer-v1")
        let calibration = try await calibrator.calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let channelCount = layoutLabels.count
        let maximumFramesPerChunk = channelCount == 0 ? 0 : 32_768 / channelCount
        guard maximumFramesPerChunk > 0 else {
            throw AACRenditionFailure.invalidLayout
        }
        var remainingFrames = 8 * 48_000
        var sourceFrame = 0
        var encoded: [CMSampleBuffer] = []
        let summary = try encoder.encodeStream(nextPCM: {
            guard remainingFrames > 0 else { return nil }
            let frames = min(8_192, maximumFramesPerChunk, remainingFrames)
            remainingFrames -= frames
            defer { sourceFrame += frames }
            var samples: [Float] = []
            samples.reserveCapacity(frames * channelCount)
            for offset in 0..<frames {
                let value = sin(Float(sourceFrame + offset) * 0.03125) * 0.2
                for channel in 0..<channelCount {
                    // 每个真实声道都由 encoder 消费；轻微的确定性增益差异避免
                    // 6ch 夹具退化成只复制 stereo payload 的伪多声道格式。
                    samples.append(value * Float(channel + 1)
                        / Float(channelCount))
                }
            }
            return samples
        }, append: { encoded.append($0) })
        guard let firstEncoded = encoded.first else {
            throw AACRenditionFailure.invalidInput
        }
        let firstEffectiveStart = CMSampleBufferGetOutputPresentationTimeStamp(firstEncoded)
        var secondBuckets: [[CMSampleBuffer]] = []
        for buffer in encoded {
            let relative = CMTimeSubtract(
                CMSampleBufferGetOutputPresentationTimeStamp(buffer),
                firstEffectiveStart
            )
            let second = max(0, Int(floor(CMTimeGetSeconds(relative))))
            while secondBuckets.count <= second { secondBuckets.append([]) }
            secondBuckets[second].append(buffer)
        }
        let coalesced = try secondBuckets.filter { !$0.isEmpty }.map(coalesce)
        guard let format = CMSampleBufferGetFormatDescription(
            try XCTUnwrap(coalesced.first)
        ) else {
            throw AACRenditionFailure.invalidInput
        }
        let frozenBuffers = try coalesced.map(freezeEncodedBuffer)
        calibrator.cancel()
        try calibrator.finishOnOwnedRunner()
        return Task21AACEncodedTemplate(format: format, buffers: frozenBuffers,
                                        streamSummary: summary)
    }

    private static func encodedTemplate(
        layoutLabels: [RenditionChannelLabel]
    ) async throws -> Task21AACEncodedTemplate {
        if layoutLabels == [.l, .r] {
            return try await stereoEncodedTemplateTask.value
        }
        if layoutLabels == [.c, .l, .r, .ls, .rs, .lfe] {
            return try await surround51EncodedTemplateTask.value
        }
        throw AACRenditionFailure.invalidLayout
    }

    static func makeEncodedInput(
        layoutLabels: [RenditionChannelLabel] = [.l, .r]
    ) async throws -> Task21AACEncodedInput {
        let template = try await encodedTemplate(layoutLabels: layoutLabels)
        let buffers = try template.buffers.map {
            try makeEncodedBuffer(from: $0, format: template.format)
        }
        return Task21AACEncodedInput(buffers: buffers.map { $0.buffer },
            outputTimings: buffers.map { $0.outputTiming }, summary: template.streamSummary)
    }

    static func makePending(
        itemGeneration: UInt64 = 19,
        outputLifecycleEpoch: OutputLifecycleEpoch? = nil,
        layoutLabels: [RenditionChannelLabel] = [.l, .r],
        publicationGate: Task21PrefixPublicationGate? = nil
    ) async throws
        -> Task21PendingAACSeed {
        let input = try await makeEncodedInput(layoutLabels: layoutLabels)
        let coalesced = input.buffers
        let summary = input.summary
        let workspace = AACCalibrationWorkspace()
        let payloadBytes = coalesced.reduce(0) {
            $0 + (CMSampleBufferGetDataBuffer($1).map(CMBlockBufferGetDataLength) ?? 0)
        }
        let epoch = AACEncodedEpoch(identity: summary.identity, buffers: coalesced,
            realSampleCount: Int(summary.realSampleCount),
            totalDecodedFrames: Int(summary.totalDecodedFrames),
            leadingFrames: summary.leadingFrames,
            trailingFrames: Int(summary.trailingFrames),
            actualLeadingPrimeFrames: summary.actualLeadingPrimeFrames,
            actualTrailingPrimeFrames: summary.actualTrailingPrimeFrames,
            bandwidth: summary.bandwidth,
            packetLease: try workspace.acquire(.aacPackets, bytes: payloadBytes),
            formatLease: try workspace.acquire(.nonPayload, bytes: 8_192),
            outputTimings: input.outputTimings)
        guard epoch.buffers.count <= 8,
              let first = epoch.buffers.first,
              let format = CMSampleBufferGetFormatDescription(first) else {
            throw AACRenditionFailure.capacityExceeded
        }
        let effectiveStart = CMSampleBufferGetOutputPresentationTimeStamp(first)
        let physicalStart = CMSampleBufferGetPresentationTimeStamp(first)
        let fallback = Task19.binding(id: 2, epoch: 1,
            writer: try PlaybackIdentityAllocator.shared.next(in: .nonce),
            item: itemGeneration)
        let binding = FMP4WriterBinding(
            outputLifecycleEpoch: outputLifecycleEpoch ?? fallback.outputLifecycleEpoch,
            itemGeneration: fallback.itemGeneration,
            mediaEpoch: fallback.mediaEpoch,
            publicationParticipantID: fallback.publicationParticipantID,
            renditionIdentity: fallback.renditionIdentity,
            writerIdentity: fallback.writerIdentity)
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: effectiveStart))
        try boundary.registerAudioRendition(binding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000),
            firstPhysicalStart: physicalStart,
            startTrimSamples: Int64(summary.leadingFrames),
            firstEffectiveStart: effectiveStart)
        let sink = Task19SystemSink(binding: binding)
        let relay = SegmentReportRelay(binding: binding, limits: .audio,
            capacity: 8, objectSink: { object in
                publicationGate?.beforeDelivery(object)
                sink.collect(object)
            })
        sink.relay = relay
        let writer = try SegmentedFMP4Writer(binding: binding, trackKind: .aac,
            sourceFormatHint: format, boundarySession: boundary.session,
            compressedFormatConfiguration: nil,
            ownershipLimits: .init(rolloverThreshold: 256, hardCapacity: 384),
            relay: relay, systemFactory: AVAssetSegmentedFMP4SystemWriterFactory())
        try writer.start(at: effectiveStart)
        try await writer.appendAACEncodedEpochAwaitingReadiness(epoch, coordinator: boundary)
        return Task21PendingAACSeed(
            writer: writer, sink: sink, relay: relay, epoch: epoch,
            encodedBuffers: coalesced, streamSummary: summary)
    }

    static func finish(_ pending: Task21PendingAACSeed,
                                   retainRenditionBinding: Bool = false) async throws
        -> Task21RealAACSeed {
        try (await pending.finishWriter()).sealEndpoint(retainRenditionBinding: retainRenditionBinding)
    }

    /// 只在一个正式的一秒共同边界内部合并 packet；边界后的首个 AU 因而仍落在
    /// `SegmentBoundaryCoordinator` 接受的单个 AAC sample 窗口内。
    private static func coalesce(_ buffers: [CMSampleBuffer]) throws -> CMSampleBuffer {
        guard let first = buffers.first,
              let format = CMSampleBufferGetFormatDescription(first) else {
            throw AACRenditionFailure.invalidInput
        }
        var payload = Data()
        var descriptions: [AudioStreamPacketDescription] = []
        for buffer in buffers {
            guard let candidate = CMSampleBufferGetFormatDescription(buffer),
                  CMFormatDescriptionEqual(candidate, otherFormatDescription: format),
                  let block = CMSampleBufferGetDataBuffer(buffer) else {
                throw AACRenditionFailure.invalidInput
            }
            var pointer: UnsafePointer<AudioStreamPacketDescription>?
            var descriptionBytes = 0
            try AACRenditionEncoder.check(
                CMSampleBufferGetAudioStreamPacketDescriptionsPtr(
                    buffer,
                    packetDescriptionsPointerOut: &pointer,
                    sizeOut: &descriptionBytes
                )
            )
            guard let pointer,
                  descriptionBytes == CMSampleBufferGetNumSamples(buffer)
                    * MemoryLayout<AudioStreamPacketDescription>.stride else {
                throw AACRenditionFailure.invalidInput
            }
            for index in 0..<CMSampleBufferGetNumSamples(buffer) {
                var description = pointer[index]
                let byteCount = Int(description.mDataByteSize)
                var bytes = Data(count: byteCount)
                try bytes.withUnsafeMutableBytes { destination in
                    try AACRenditionEncoder.check(CMBlockBufferCopyDataBytes(
                        block,
                        atOffset: Int(description.mStartOffset),
                        dataLength: byteCount,
                        destination: destination.baseAddress!
                    ))
                }
                description.mStartOffset = Int64(payload.count)
                descriptions.append(description)
                payload.append(bytes)
            }
        }
        var block: CMBlockBuffer?
        try AACRenditionEncoder.check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &block
        ))
        try payload.withUnsafeBytes { source in
            try AACRenditionEncoder.check(CMBlockBufferReplaceDataBytes(
                with: source.baseAddress!,
                blockBuffer: try XCTUnwrap(block),
                offsetIntoDestination: 0,
                dataLength: payload.count
            ))
        }
        var result: CMSampleBuffer?
        try AACRenditionEncoder.check(CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: try XCTUnwrap(block),
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: descriptions.count,
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(first),
            packetDescriptions: descriptions,
            sampleBufferOut: &result
        ))
        let combined = try XCTUnwrap(result)
        try AACRenditionEncoder.check(CMSampleBufferSetOutputPresentationTimeStamp(
            combined,
            newValue: CMSampleBufferGetOutputPresentationTimeStamp(first)
        ))
        if let leading = CMGetAttachment(
            first,
            key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
            attachmentModeOut: nil
        ) {
            CMSetAttachment(
                combined,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                value: leading,
                attachmentMode: kCMAttachmentMode_ShouldPropagate
            )
        }
        if let last = buffers.last,
           let trailing = CMGetAttachment(
               last,
               key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd,
               attachmentModeOut: nil
           ) {
            CMSetAttachment(
                combined,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd,
                value: trailing,
                attachmentMode: kCMAttachmentMode_ShouldPropagate
            )
        }
        return combined
    }

    private static func freezeEncodedBuffer(_ buffer: CMSampleBuffer) throws
        -> Task21AACEncodedBufferTemplate {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else {
            throw AACRenditionFailure.invalidInput
        }
        let byteCount = CMBlockBufferGetDataLength(block)
        var payload = Data(count: byteCount)
        try payload.withUnsafeMutableBytes { destination in
            try AACRenditionEncoder.check(CMBlockBufferCopyDataBytes(
                block,
                atOffset: 0,
                dataLength: byteCount,
                destination: destination.baseAddress!
            ))
        }
        var pointer: UnsafePointer<AudioStreamPacketDescription>?
        var descriptionBytes = 0
        try AACRenditionEncoder.check(
            CMSampleBufferGetAudioStreamPacketDescriptionsPtr(
                buffer,
                packetDescriptionsPointerOut: &pointer,
                sizeOut: &descriptionBytes
            )
        )
        let sampleCount = CMSampleBufferGetNumSamples(buffer)
        guard let pointer,
              descriptionBytes == sampleCount
                * MemoryLayout<AudioStreamPacketDescription>.stride else {
            throw AACRenditionFailure.invalidInput
        }
        let descriptions = Array(UnsafeBufferPointer(start: pointer, count: sampleCount))
        return Task21AACEncodedBufferTemplate(
            payload: payload,
            packetDescriptions: descriptions,
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(buffer),
            outputPresentationTimeStamp:
                CMSampleBufferGetOutputPresentationTimeStamp(buffer),
            leadingTrim: trimTime(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtStart),
            trailingTrim: trimTime(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd))
    }

    private static func makeEncodedBuffer(
        from template: Task21AACEncodedBufferTemplate,
        format: CMAudioFormatDescription
    ) throws -> (buffer: CMSampleBuffer, outputTiming: WriterInputOutputTiming) {
        var block: CMBlockBuffer?
        try AACRenditionEncoder.check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: template.payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: template.payload.count,
            flags: 0,
            blockBufferOut: &block
        ))
        try template.payload.withUnsafeBytes { source in
            try AACRenditionEncoder.check(CMBlockBufferReplaceDataBytes(
                with: source.baseAddress!,
                blockBuffer: try XCTUnwrap(block),
                offsetIntoDestination: 0,
                dataLength: template.payload.count
            ))
        }
        var result: CMSampleBuffer?
        try AACRenditionEncoder.check(CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: try XCTUnwrap(block),
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: template.packetDescriptions.count,
            presentationTimeStamp: template.presentationTimeStamp,
            packetDescriptions: template.packetDescriptions,
            sampleBufferOut: &result
        ))
        let buffer = try XCTUnwrap(result)
        let outputTiming = try WriterInputOutputTiming.settingExplicit(
            template.outputPresentationTimeStamp, on: buffer)
        if let leadingTrim = template.leadingTrim {
            CMSetAttachment(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                value: CMTimeCopyAsDictionary(leadingTrim,
                    allocator: kCFAllocatorDefault)!,
                attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        if let trailingTrim = template.trailingTrim {
            CMSetAttachment(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd,
                value: CMTimeCopyAsDictionary(trailingTrim,
                    allocator: kCFAllocatorDefault)!,
                attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        return (buffer, outputTiming)
    }

    static func trimTime(_ buffer: CMSampleBuffer,
                                     key: CFString) -> CMTime? {
        guard let value = CMGetAttachment(buffer, key: key,
                                          attachmentModeOut: nil) else {
            return nil
        }
        guard CFGetTypeID(value) == CFDictionaryGetTypeID() else { return nil }
        let time = CMTimeMakeFromDictionary((value as! CFDictionary))
        return time.isValid ? time : nil
    }

}

/// Fresh buffers rebuilt from the immutable encoding template for one fixture owner.
struct Task21AACEncodedInput: @unchecked Sendable {
    let buffers: [CMSampleBuffer]
    let outputTimings: [WriterInputOutputTiming]
    let summary: AACStreamSummary
}

struct Task21AACEncodedBufferTemplate: @unchecked Sendable {
    let payload: Data
    let packetDescriptions: [AudioStreamPacketDescription]
    let presentationTimeStamp: CMTime
    let outputPresentationTimeStamp: CMTime
    let leadingTrim: CMTime?
    let trailingTrim: CMTime?
}

final class Task21AACEncodedTemplate: @unchecked Sendable {
    let format: CMAudioFormatDescription
    let buffers: [Task21AACEncodedBufferTemplate]
    let streamSummary: AACStreamSummary

    init(format: CMAudioFormatDescription,
         buffers: [Task21AACEncodedBufferTemplate],
         streamSummary: AACStreamSummary) {
        self.format = format
        self.buffers = buffers
        self.streamSummary = streamSummary
    }
}

/// Test-only ordering gate on the original publication queue, after five real
/// media objects. Native append/callback production remains free to complete.
final class Task21PrefixPublicationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var mediaCount = 0
    private var holding = false
    private var released = false
    var isHolding: Bool { condition.withLock { holding } }
    func beforeDelivery(_ object: SealedMediaObject) {
        condition.lock()
        defer { condition.unlock() }
        guard object.kind == .media else { return }
        mediaCount += 1
        guard mediaCount == 6 else { return }
        holding = true
        while !released { condition.wait() }
    }
    func release() {
        condition.withLock { released = true; condition.broadcast() }
    }
}

final class Task21PendingAACSeed: @unchecked Sendable {
    let writer: SegmentedFMP4Writer
    let sink: Task19SystemSink
    let relay: SegmentReportRelay
    let epoch: AACEncodedEpoch
    let encodedBuffers: [CMSampleBuffer]
    let streamSummary: AACStreamSummary

    init(writer: SegmentedFMP4Writer, sink: Task19SystemSink,
         relay: SegmentReportRelay, epoch: AACEncodedEpoch,
         encodedBuffers: [CMSampleBuffer], streamSummary: AACStreamSummary) {
        self.writer = writer
        self.sink = sink
        self.relay = relay
        self.epoch = epoch
        self.encodedBuffers = encodedBuffers
        self.streamSummary = streamSummary
    }

    func awaitMaterializedPrefix(onPending: (@Sendable () -> Void)? = nil) async throws {
        let deadline = ContinuousClock.now.advanced(
            by: .seconds(Task19SystemSink.objectDeliveryTimeout))
        do {
            while true {
                try Task.checkCancellation()
                if let terminal = writer.terminalReceipt {
                    switch terminal.terminalReason {
                    case .cancelled: throw CancellationError()
                    case .failed: throw SegmentedFMP4WriterFailure.systemFailure
                    case .finished: throw SegmentedFMP4WriterFailure.illegalState
                    }
                }
                let callbacks = writer.usage.pendingCallbackCount
                let published = relay.usage.unpublishedLogicalSegmentCount
                let collected = sink.collectedObjectCounts
                if callbacks == 0, collected.initialization == 1,
                   collected.media >= 6, collected.media == published {
                    try Task.checkCancellation()
                    guard writer.terminalReceipt == nil else { continue }
                    return
                }
                guard ContinuousClock.now < deadline else {
                    print("PENDING_PREFIX_FAILURE pendingCallbacks=\(callbacks) published=\(published) "
                        + "initialization=\(collected.initialization) media=\(collected.media)")
                    throw AVPlayerItemCoordinatorFailure.insufficientCoverage
                }
                onPending?()
                await Task.yield()
            }
        } catch {
            let firstFailure = error
            await retireUnpublishedSeed()
            throw firstFailure
        }
    }

    func retireUnpublishedSeed() async {
        _ = await writer.cancelAwaitingCompletion()
        sink.retireCollectedObjects()
        // Cancellation joins native input/cleanup, not the separate publication
        // queue. Keep this original relay alive while late sink deliveries release
        // their exact objects; the caller cannot abandon those transfers.
        while relay.usage.sealedObjectByteCount != 0 {
            await Task.yield()
        }
        XCTAssertEqual(writer.usage.pendingCallbackCount, 0)
        XCTAssertEqual(relay.usage.reservedSlots, 0)
        XCTAssertEqual(relay.usage.publicationCapabilityCount, 0)
    }

    var terminalBinding: AACWriterTerminalBinding {
        get throws { try XCTUnwrap(writer.aacTerminalBinding) }
    }

    func finish(retainRenditionBinding: Bool = false) async throws -> Task21RealAACSeed {
        try await Task21RealAACSeed.finish(self, retainRenditionBinding: retainRenditionBinding)
    }

    func finishWriter() async throws -> Task21FinishedAACSeed {
        _ = try await writer.finish()
        let initialization = try XCTUnwrap(sink.take(.initialization))
        var media: [SealedMediaObject] = []
        while let object = sink.take(.media) { media.append(object) }
        guard media.count >= 6 else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let proof = try FinalFMP4Validator(binding: writer.binding, mediaType: .audio)
            .validateInitialization(initialization)
        let timeline = SegmentTimelineValidator(proof: proof)
        let packets = try media.map { object in
            Task19Packet(object: object,
                receipt: try timeline.validate(object, using: proof), relay: relay)
        }
        return Task21FinishedAACSeed(
            writer: writer, relay: relay, epoch: epoch,
            initialization: initialization, media: media, proof: proof,
            packets: packets, encodedBuffers: encodedBuffers,
            streamSummary: streamSummary)
    }
}

final class Task21FinishedAACSeed: @unchecked Sendable {
    let writer: SegmentedFMP4Writer
    let relay: SegmentReportRelay
    let epoch: AACEncodedEpoch
    let initialization: SealedMediaObject
    let media: [SealedMediaObject]
    let proof: EpochFormatProof
    let packets: [Task19Packet]
    let encodedBuffers: [CMSampleBuffer]
    let streamSummary: AACStreamSummary

    init(writer: SegmentedFMP4Writer, relay: SegmentReportRelay,
         epoch: AACEncodedEpoch, initialization: SealedMediaObject,
         media: [SealedMediaObject], proof: EpochFormatProof,
         packets: [Task19Packet], encodedBuffers: [CMSampleBuffer],
         streamSummary: AACStreamSummary) {
        self.writer = writer
        self.relay = relay
        self.epoch = epoch
        self.initialization = initialization
        self.media = media
        self.proof = proof
        self.packets = packets
        self.encodedBuffers = encodedBuffers
        self.streamSummary = streamSummary
    }

    func sealEndpoint(retainRenditionBinding: Bool = false) throws -> Task21RealAACSeed {
        let authority = try writer.makeAACEffectiveEndpointAuthority(
            epoch: epoch, initializationObject: initialization,
            mediaObjects: media)
        return try Task21RealAACSeed(
            relay: relay, initialization: initialization, proof: proof,
            packets: packets, endpointAuthority: authority,
            renditionBinding: retainRenditionBinding ? XCTUnwrap(writer.aacRenditionTerminalBinding) : nil,
            encodedBuffers: encodedBuffers, streamSummary: streamSummary)
    }
}

final class FinalWriterTerminalHTTPFixture: @unchecked Sendable {
    let publication: FinalWriterTerminalPublicationHarness
    let server: LoopbackHTTPServer
    let bundle: LoopbackAVPlayerPreparationBundle
    let publicationSequence: UInt64

    private init(publication: FinalWriterTerminalPublicationHarness,
                 server: LoopbackHTTPServer,
                 bundle: LoopbackAVPlayerPreparationBundle,
                 publicationSequence: UInt64) {
        self.publication = publication
        self.server = server
        self.bundle = bundle
        self.publicationSequence = publicationSequence
    }

    static func start(pending: Task21PendingAACSeed,
                      item: AVPlayerItemInstanceIdentity) async throws
        -> FinalWriterTerminalHTTPFixture {
        try await pending.awaitMaterializedPrefix()
        let box = FinalLockedValue<FinalWriterTerminalPublicationHarness>()
        let server = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
            itemGeneration: 19, now: { 0 }, logger: { _ in },
            responseFailure: { _, _ in }
        ) { token in
            let publication = try FinalWriterTerminalPublicationHarness(
                token: token, pending: pending,
                publicationClock: HLSNaturalEndPublicationClock.make())
            try await publication.publishMaterializedPrefix()
            box.value = publication
            return LoopbackPreparedPublication(
                store: publication.store,
                declaration: publication.declaration,
                snapshot: try XCTUnwrap(publication.publisher.visible))
        }
        let publication = try XCTUnwrap(box.value)
        let pendingPublication = try publication.publisher
            .reserveNextPublicationForPreparation()
        let expectedSequence = try XCTUnwrap(publication.publisher.visible)
            .publicationSequence + 1
        let bundle = try LoopbackAVPlayerPreparationBundle(
            server: server, item: item,
            pendingPublication: pendingPublication)
        XCTAssertEqual(bundle.request.publicationSequence, expectedSequence)
        return FinalWriterTerminalHTTPFixture(
            publication: publication, server: server, bundle: bundle,
            publicationSequence: expectedSequence)
    }

    static func startPrefix(pending: Task21PendingAACSeed,
                            item: AVPlayerItemInstanceIdentity) async throws
        -> FinalWriterTerminalHTTPFixture {
        try await pending.awaitMaterializedPrefix()
        let box = FinalLockedValue<FinalWriterTerminalPublicationHarness>()
        let server = try await LoopbackHTTPSessionFactory().start(
            itemGeneration: 19, now: { 0 }, logger: { _ in },
            responseFailure: { _, _ in }
        ) { token in
            let publication = try FinalWriterTerminalPublicationHarness(
                token: token, pending: pending,
                includeRenditionBinding: true)
            box.value = publication
            return LoopbackPreparedPublication(
                store: publication.store,
                declaration: publication.declaration,
                snapshot: try XCTUnwrap(publication.publisher.visible))
        }
        let publication = try XCTUnwrap(box.value)
        let sequence = try XCTUnwrap(publication.publisher.visible)
            .publicationSequence
        let bundle = try LoopbackAVPlayerPreparationBundle(
            server: server, item: item, publicationSequence: sequence)
        return FinalWriterTerminalHTTPFixture(
            publication: publication, server: server, bundle: bundle,
            publicationSequence: sequence)
    }

    func finishWriter() async throws -> Task21FinishedAACSeed {
        try await publication.finishWriter()
    }

    func publishNaturalEnd(seed: Task21RealAACSeed) async throws {
        try await publication.publishNaturalEnd(seed: seed,
                                                expectedSequence: publicationSequence)
    }

    func serveCompletedPublication() async throws {
        let media = try XCTUnwrap(publication.publisher.visible?.media[2])
        var urls = [bundle.request.itemURL]
        urls += try (media.initializationResources + media.resources).map { key in
            try XCTUnwrap(URL(
                string: server.path(for: key),
                relativeTo: server.baseURL)?.absoluteURL)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for url in urls {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (body, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertFalse(body.isEmpty)
        }
        let terminalKey = try XCTUnwrap(publication.publisher.visible?.media[2]?.resources.last)
        let terminalObject = try XCTUnwrap(publication.terminalMediaObject)
        XCTAssertEqual(terminalKey, HLSResourceKey(terminalObject),
                       "The advertised tail must be the actual final writer object")
        func terminalBodyCompleted() -> Bool {
            guard let evidence = server.completedEvidence(for: terminalKey) else { return false }
            return evidence.isComplete && evidence.uniqueResponseCount > 0
                && evidence.itemGeneration == terminalKey.itemGeneration
                && evidence.mediaEpoch == terminalKey.mediaEpoch
                && evidence.renditionIdentity == terminalObject.binding.renditionIdentity
                && evidence.resourceIdentity == terminalObject.backing.identity
                && evidence.sealedDigest == terminalObject.digest
                && evidence.sealedBodyLength == terminalObject.bytes.count
                && evidence.normalizedByteRanges == [0..<terminalObject.bytes.count]
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (server.currentAudioSelectionCapability(
            itemGeneration: 19,
            publicationSequence: publicationSequence
        ) == nil || !terminalBodyCompleted()), ContinuousClock.now < deadline {
            await Task.yield()
        }
        // A DEBUG completed-publication capability freezes the active preparation
        // owner's completed-resource set. The concurrently running coordinator
        // must remain its sole freezer after seek/loaded-range coverage checks.
        // Observe the exact real send-terminal body without minting that capability.
        guard server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: publicationSequence) != nil,
              terminalBodyCompleted() else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }

    func serveCurrentPublication() async throws {
        let media = try XCTUnwrap(
            publication.publisher.visible?.media[2])
        var urls = [bundle.request.itemURL]
        urls += try (media.initializationResources + media.resources).map { key in
            try XCTUnwrap(URL(string: server.path(for: key),
                              relativeTo: server.baseURL)?.absoluteURL)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for url in urls {
            let (body, response) = try await session.data(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertFalse(body.isEmpty)
        }
    }

    func shutdown() {
        _ = finalWaitUntil(timeout: 2) {
            server.usage.connections == 0 && server.usage.activeResponses == 0
        }
        bundle.evidenceSource.retirePreparation()
        let ticket = server.closeAdmission()
        try? server.drain(cleanupTicket: ticket)
        try? server.retire(cleanupTicket: ticket)
    }
}

final class FinalWriterTerminalPublicationHarness: @unchecked Sendable {
    let store: SealedMediaStore
    let declaration: HLSItemDeclaration
    let publisher: HLSPublicationCoordinator
    private let publicationClock: HLSNaturalEndPublicationClock?
    private var publishedLogicalSequences: [UInt64] = []
    private let pending: Task21PendingAACSeed
    private let initialization: SealedMediaObject
    private let proof: EpochFormatProof
    private let timeline: SegmentTimelineValidator
    private var media: [SealedMediaObject]
    private var packets: [Task19Packet]

    var terminalMediaObject: SealedMediaObject? { media.last }

    init(token: LoopbackSessionToken, pending: Task21PendingAACSeed,
         includeRenditionBinding: Bool = false,
         publicationClock: HLSNaturalEndPublicationClock? = nil) throws {
        self.pending = pending
        self.publicationClock = publicationClock
        initialization = try XCTUnwrap(pending.sink.take(.initialization))
        var initialMedia: [SealedMediaObject] = []
        while let object = pending.sink.take(.media) { initialMedia.append(object) }
        guard initialMedia.count >= 6 else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let initialProof = try FinalFMP4Validator(binding: pending.writer.binding,
                                                  mediaType: .audio)
            .validateInitialization(initialization)
        let initialTimeline = SegmentTimelineValidator(proof: initialProof)
        let initialPackets = try initialMedia.map { object in
            Task19Packet(object: object,
                receipt: try initialTimeline.validate(object, using: initialProof),
                relay: pending.relay)
        }
        proof = initialProof
        timeline = initialTimeline
        media = initialMedia
        packets = initialPackets
        store = SealedMediaStore(loopbackSession: token, itemGeneration: 19)
        var declaration = try Task19.declaration(audioOnly: true)
        declaration.token = token.value
        self.declaration = declaration
        let candidate = try store.registerAudioCandidate(
            initialization: initialization,
            proof: proof,
            declaration: declaration)
        publisher = try HLSPublicationCoordinator(
            store: store,
            participants: [.init(
                initialization: initialization,
                proof: proof,
                relay: pending.relay,
                candidateTicket: candidate.ticket,
                candidate: candidate,
                aacTerminalBinding: try pending.terminalBinding,
                aacRenditionBinding: includeRenditionBinding
                    ? pending.writer.aacRenditionTerminalBinding : nil)],
            declaration: declaration,
            anchor: .init(mediaOrigin: Task21Fixtures.time(0),
                          utcMilliseconds: 1_788_912_000_000),
            publicationClock: publicationClock)
        for (index, packet) in packets.enumerated() {
            _ = try publisher.offer(
                packet.object, receipt: packet.receipt, relay: pending.relay,
                ticket: publisher.ticket,
                now: index >= 6 ? 1_000_000_000 : 0)
        }
        if publisher.visible == nil {
            _ = try publisher.publish(ticket: publisher.ticket,
                                      now: 1_000_000_000)
        }
    }

    func publishMaterializedPrefix() async throws {
        let clock = try XCTUnwrap(publicationClock)
        publishedLogicalSequences = try XCTUnwrap(publisher.visible?.media[2]?.logicalSequences)
        while publisher.pendingLogicalSequenceCount > 0 {
            try Task.checkCancellation()
            clock.consumeSignal()
            let ticket = publisher.ticket
            let before = publisher.pendingLogicalSequenceCount
            let instant = try clock.now()
            switch try publisher.publish(ticket: ticket, now: instant.logical) {
            case .published:
                let sequence = try XCTUnwrap(publisher.visible?.media[2]?.logicalSequences.last)
                XCTAssertEqual(sequence, try XCTUnwrap(publishedLogicalSequences.last) + 1)
                XCTAssertEqual(publisher.pendingLogicalSequenceCount, before - 1)
                XCTAssertFalse(publisher.visible!.media[2]!.text.contains("#EXT-X-ENDLIST"))
                publishedLogicalSequences.append(sequence)
            case .waiting:
                // This factory has no HTTP leases yet; only the real one-second
                // audio publication gate may delay its already-materialized prefix.
                XCTAssertEqual(store.capacityWaiterCount, 0)
                let earliest = try HLSChecked.add(try XCTUnwrap(ticket.previousPublishInstant), 1_000_000_000)
                let deadline = try XCTUnwrap(ticket.absoluteDeadline)
                let next = min(earliest, deadline)
                guard next > instant.logical else { throw HLSPublicationFailure.deadlineExceeded }
                try await clock.wait(until: clock.monotonicDeadline(for: next, from: instant))
            case .accepted, .releasedOnly:
                throw HLSPublicationFailure.invalidSequence
            }
        }
        XCTAssertEqual(publishedLogicalSequences, packets.map { $0.object.logicalSequence })
        XCTAssertNil(try pending.terminalBinding.endpointAuthority,
                     "The pre-EOF prefix must not manufacture a writer terminal authority")
    }

    func finishWriter() async throws -> Task21FinishedAACSeed {
        _ = try await pending.writer.finish()
        var tail: [SealedMediaObject] = []
        while let object = pending.sink.take(.media) { tail.append(object) }
        if publicationClock != nil {
            XCTAssertEqual(tail.count, 1,
                "The exact next-publication reservation is valid only for this real single terminal tail")
        }
        let tailPackets = try tail.map { object in
            Task19Packet(object: object,
                receipt: try timeline.validate(object, using: proof),
                relay: pending.relay)
        }
        for packet in tailPackets {
            _ = try publisher.offer(packet.object, receipt: packet.receipt,
                relay: pending.relay, ticket: publisher.ticket,
                now: 2_000_000_000)
        }
        media.append(contentsOf: tail)
        packets.append(contentsOf: tailPackets)
        return Task21FinishedAACSeed(
            writer: pending.writer, relay: pending.relay, epoch: pending.epoch,
            initialization: initialization, media: media, proof: proof,
            packets: packets, encodedBuffers: pending.encodedBuffers,
            streamSummary: pending.streamSummary)
    }

    func publishNaturalEnd(seed: Task21RealAACSeed,
                           expectedSequence: UInt64) async throws {
        guard seed.endpointAuthority.terminalBinding === (try pending.terminalBinding),
              publicationClock != nil else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        XCTAssertEqual(publisher.pendingLogicalSequenceCount, 1)
        let result = try await publisher.drainNaturalEnd()
        XCTAssertEqual(result, .endListPublished)
        let terminal = try XCTUnwrap(publisher.visible?.media[2]?.logicalSequences.last)
        publishedLogicalSequences.append(terminal)
        XCTAssertEqual(publishedLogicalSequences, packets.map { $0.object.logicalSequence },
                       "Every accepted real segment must become visible in logical order")
        XCTAssertEqual(terminal, seed.endpoint.terminalLogicalSequence)
        XCTAssertEqual(publisher.pendingLogicalSequenceCount, 0)
        guard publisher.visible?.publicationSequence == expectedSequence,
              publisher.visible?.media.values.allSatisfy({
                  $0.text.hasSuffix("#EXT-X-ENDLIST\n")
              }) == true else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        XCTAssertThrowsError(try publisher.publish(ticket: publisher.ticket,
            now: publisher.ticket.previousPublishInstant!, naturalEnd: true)) { error in
            XCTAssertEqual(error as? HLSPublicationFailure, .closed,
                           "The real terminal transaction must be unique")
        }
    }
}

final class FinalLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value?
    var value: Value? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

func finalWaitUntil(timeout: TimeInterval,
                            condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    } while Date() < deadline
    return condition()
}

/// 独立的真实 A/V readiness 夹具。音频仍来自 Task15 系统 AAC encoder，视频来自
/// production VTVideoEncoder；两轨再进入共享 Task17 boundary session 和各自的系统 writer。
/// 这里只验证 master/两轨共同三秒 coverage，AAC 尾端权威仍由上面的未改写音频链验证。
final class Task21RealAVSeed: @unchecked Sendable {
    struct AdditionalAudio: @unchecked Sendable {
        let relay: SegmentReportRelay
        let initialization: SealedMediaObject
        let proof: EpochFormatProof
        let packets: [Task19Packet]
        let endpointAuthority: AACEffectiveEndpointAuthority
    }

    let audioRelay: SegmentReportRelay
    let audioInitialization: SealedMediaObject
    let audioProof: EpochFormatProof
    let audioPackets: [Task19Packet]
    let endpointAuthority: AACEffectiveEndpointAuthority
    let audioRenditionBinding: AACRenditionTerminalBinding
    let videoRelay: SegmentReportRelay
    let videoInitialization: SealedMediaObject
    let videoProof: EpochFormatProof
    let videoPackets: [Task19Packet]
    let sourceOrigin: ExactMediaTime
    let commonBoundaries: [ExactMediaTime]
    let liveEdge: ExactMediaTime
    let videoDimensions: CMVideoDimensions
    let videoCodec: String
    let additionalAudio: AdditionalAudio?

    private init(audioRelay: SegmentReportRelay,
                 audioInitialization: SealedMediaObject,
                 audioProof: EpochFormatProof,
                 audioPackets: [Task19Packet],
                 endpointAuthority: AACEffectiveEndpointAuthority,
                 audioRenditionBinding: AACRenditionTerminalBinding,
                 videoRelay: SegmentReportRelay,
                 videoInitialization: SealedMediaObject,
                 videoProof: EpochFormatProof,
                 videoPackets: [Task19Packet],
                 sourceOrigin: ExactMediaTime,
                 commonBoundaries: [ExactMediaTime],
                 liveEdge: ExactMediaTime,
                 videoDimensions: CMVideoDimensions,
                 videoCodec: String,
                 additionalAudio: AdditionalAudio?) {
        self.audioRelay = audioRelay
        self.audioInitialization = audioInitialization
        self.audioProof = audioProof
        self.audioPackets = audioPackets
        self.endpointAuthority = endpointAuthority
        self.audioRenditionBinding = audioRenditionBinding
        self.videoRelay = videoRelay
        self.videoInitialization = videoInitialization
        self.videoProof = videoProof
        self.videoPackets = videoPackets
        self.sourceOrigin = sourceOrigin
        self.commonBoundaries = commonBoundaries
        self.liveEdge = liveEdge
        self.videoDimensions = videoDimensions
        self.videoCodec = videoCodec
        self.additionalAudio = additionalAudio
    }

    static func make(audio: Task21RealAACSeed,
                     additionalAudioSeed: Task21RealAACSeed? = nil,
                     additionalAudioParticipantID: UInt64? = nil,
                     includeTerminalTail: Bool = false,
                     diagnosticPhases: Bool = false) async throws
        -> Task21RealAVSeed {
        // Live A/V keeps its seven-segment prefix; explicit finite A/V retains
        // every actual terminal object from the same unmodified encoded input.
        // dual-audio 专用夹具只送 6 个
        // 编码块：系统 writer 的最终 flush 段因此仍落在 HLS 最多 7 段的
        // 可见窗口内，两个 terminal media key 都能由同一 snapshot 广告。
        let inputBufferCount = additionalAudioSeed == nil ? 7 : 6
        let retimedInput = try retimedAudioInput(
            Array(audio.encodedBuffers.prefix(inputBufferCount)))
        let retimedAudio = retimedInput.buffers
        guard retimedAudio.count >= 6,
              let firstAudio = retimedAudio.first,
              let audioFormat = CMSampleBufferGetFormatDescription(firstAudio) else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let sourceStart = CMSampleBufferGetOutputPresentationTimeStamp(firstAudio)
        let sourceOrigin = try ExactMediaTime(sourceStart)
        guard (additionalAudioSeed == nil) == (additionalAudioParticipantID == nil) else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        let additionalRetimedInput = try additionalAudioSeed.map { seed in
            try retimedAudioInput(
                Array(seed.encodedBuffers.prefix(inputBufferCount)),
                startingAt: sourceStart)
        }
        let additionalRetimedAudio = additionalRetimedInput?.buffers
        let additionalAudioFormat = additionalRetimedAudio?.first.flatMap {
            CMSampleBufferGetFormatDescription($0)
        }
        if additionalAudioSeed != nil {
            guard retimedAudio.count <= 384,
                  let additionalRetimedAudio,
                  additionalRetimedAudio.count >= 6,
                  additionalRetimedAudio.count <= 384,
                  additionalAudioFormat != nil else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
        }
        // reencodedClosedGOP 要求 IDR 精确落在共同秒边界；24fps 的整数秒
        // cadence 能满足该合同，不能拿 AAC 的 1024/48000 AU cadence 充当视频帧率。
        let frameDuration = CMTime(value: 1, timescale: 24)
        let inputAudioEnd = retimedAudio.reduce(sourceStart) { _, buffer in
            CMTimeAdd(CMSampleBufferGetOutputPresentationTimeStamp(buffer),
                      CMSampleBufferGetDuration(buffer))
        }
        let audioDuration = CMTimeSubtract(inputAudioEnd, sourceStart)
        let frameCount: Int
        if additionalAudioSeed != nil {
            let exactDuration = try ExactMediaTime(audioDuration)
            let completeSeconds = exactDuration.value
                / Int64(exactDuration.timescale)
            let product = completeSeconds.multipliedReportingOverflow(by: 24)
            guard completeSeconds > 0, !product.overflow,
                  let exactFrameCount = Int(exactly: product.partialValue) else {
                throw AVPlayerItemCoordinatorFailure.capacityExceeded
            }
            // dual-audio 的视频只覆盖不超过两条 AAC 有效窗口的完整秒。
            // 24fps 整数帧数让系统 writer 精确停在共同秒边界，不能用
            // ceil 制造一个不足一秒、且没有音频同伴的尾部 segment。
            frameCount = exactFrameCount
        } else {
            frameCount = Int(ceil(CMTimeGetSeconds(audioDuration) * 24))
        }
        guard frameCount >= 6 * 24, frameCount <= 9 * 24 else {
            throw AVPlayerItemCoordinatorFailure.capacityExceeded
        }
        let videoOutputs = try await encodeVideo(
            frameCount: frameCount,
            start: sourceStart,
            duration: frameDuration
        )
        guard let firstVideo = videoOutputs.first,
              let videoFormat = CMSampleBufferGetFormatDescription(firstVideo.sampleBuffer) else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }

        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(
            epochStart: sourceStart,
            videoMode: .reencodedClosedGOP
        ))
        let audioFallback = Task19.binding(id: 2, epoch: 1,
            writer: try PlaybackIdentityAllocator.shared.next(in: .nonce), item: 19)
        let videoFallback = Task19.binding(id: 1, epoch: 1,
            writer: try PlaybackIdentityAllocator.shared.next(in: .nonce), item: 19)
        let additionalAudioFallback = try additionalAudioParticipantID.map { participantID in
            Task19.binding(id: participantID, epoch: 1,
                writer: try PlaybackIdentityAllocator.shared.next(in: .nonce), item: 19)
        }
        let lifecycle = audio.proof.binding.outputLifecycleEpoch
        let audioBinding = FMP4WriterBinding(outputLifecycleEpoch: lifecycle,
            itemGeneration: audioFallback.itemGeneration,
            mediaEpoch: audioFallback.mediaEpoch,
            publicationParticipantID: audioFallback.publicationParticipantID,
            renditionIdentity: audioFallback.renditionIdentity,
            writerIdentity: audioFallback.writerIdentity)
        let videoBinding = FMP4WriterBinding(outputLifecycleEpoch: lifecycle,
            itemGeneration: videoFallback.itemGeneration,
            mediaEpoch: videoFallback.mediaEpoch,
            publicationParticipantID: videoFallback.publicationParticipantID,
            renditionIdentity: videoFallback.renditionIdentity,
            writerIdentity: videoFallback.writerIdentity)
        let additionalAudioBinding = additionalAudioFallback.map {
            FMP4WriterBinding(outputLifecycleEpoch: lifecycle,
                itemGeneration: $0.itemGeneration,
                mediaEpoch: $0.mediaEpoch,
                publicationParticipantID: $0.publicationParticipantID,
                renditionIdentity: $0.renditionIdentity,
                writerIdentity: $0.writerIdentity)
        }
        try boundary.registerAudioRendition(audioBinding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000), firstEffectiveStart: sourceStart)
        if let additionalAudioBinding {
            try boundary.registerAudioRendition(additionalAudioBinding.renditionIdentity,
                accessUnit: .aac(sampleRate: 48_000), firstEffectiveStart: sourceStart)
        }

        let audioSink = Task19SystemSink(binding: audioBinding)
        let videoSink = Task19SystemSink(binding: videoBinding)
        let additionalAudioSink = additionalAudioBinding.map { Task19SystemSink(binding: $0) }
        let audioRelay = SegmentReportRelay(binding: audioBinding, limits: .audio,
            capacity: 8, objectSink: audioSink.collect)
        let videoRelay = SegmentReportRelay(binding: videoBinding, limits: .video,
            capacity: 8, objectSink: videoSink.collect)
        let additionalAudioRelay = additionalAudioBinding.map { binding in
            SegmentReportRelay(binding: binding, limits: .audio,
                capacity: 8, objectSink: additionalAudioSink!.collect)
        }
        audioSink.relay = audioRelay
        videoSink.relay = videoRelay
        additionalAudioSink?.relay = additionalAudioRelay
        let ownership = try finiteSeedOwnershipLimits(submissionCounts: [
            retimedAudio.count, videoOutputs.count,
        ] + (additionalRetimedAudio.map { [$0.count] } ?? []))
        let audioWriter = try SegmentedFMP4Writer(binding: audioBinding,
            trackKind: .aac, sourceFormatHint: audioFormat,
            boundarySession: boundary.session, compressedFormatConfiguration: nil,
            ownershipLimits: ownership, relay: audioRelay,
            systemFactory: AVAssetSegmentedFMP4SystemWriterFactory())
        let videoWriter = try SegmentedFMP4Writer(binding: videoBinding,
            trackKind: .video, sourceFormatHint: videoFormat,
            boundarySession: boundary.session, compressedFormatConfiguration: nil,
            ownershipLimits: ownership, relay: videoRelay,
            systemFactory: AVAssetSegmentedFMP4SystemWriterFactory())
        let additionalAudioWriter = try additionalAudioBinding.map { binding in
            try SegmentedFMP4Writer(binding: binding,
                trackKind: .aac,
                sourceFormatHint: try XCTUnwrap(additionalAudioFormat),
                boundarySession: boundary.session, compressedFormatConfiguration: nil,
                ownershipLimits: ownership, relay: additionalAudioRelay!,
                systemFactory: AVAssetSegmentedFMP4SystemWriterFactory())
        }
        try audioWriter.start(at: sourceStart)
        try videoWriter.start(at: sourceStart)
        try additionalAudioWriter?.start(at: sourceStart)

        var videoIndex = 0
        var accumulatedAudioEpoch: AACEncodedEpoch?
        var accumulatedAdditionalAudioEpoch: AACEncodedEpoch?
        if let additionalAudioWriter, let additionalAudioSeed,
           let additionalRetimedInput {
            func makeCompleteEpoch(
                _ buffers: [CMSampleBuffer],
                outputTimings: [WriterInputOutputTiming],
                seed: Task21RealAACSeed
            ) throws -> AACEncodedEpoch {
                let counts = try aacEpochCounts(buffers)
                let bytes = buffers.reduce(0) { partial, buffer in
                    partial + (CMSampleBufferGetDataBuffer(buffer)
                        .map(CMBlockBufferGetDataLength) ?? 0)
                }
                let workspace = AACCalibrationWorkspace()
                return AACEncodedEpoch(
                    identity: seed.streamSummary.identity,
                    buffers: buffers, realSampleCount: counts.real,
                    totalDecodedFrames: counts.total,
                    leadingFrames: counts.leading,
                    trailingFrames: counts.trailing,
                    actualLeadingPrimeFrames: UInt32(counts.leading),
                    actualTrailingPrimeFrames: UInt32(counts.trailing),
                    bandwidth: seed.streamSummary.bandwidth,
                    packetLease: try workspace.acquire(.aacPackets, bytes: bytes),
                    formatLease: try workspace.acquire(.nonPayload, bytes: 1_024),
                    outputTimings: outputTimings)
            }
            func appendAccessUnit(
                at index: Int,
                from completeEpoch: AACEncodedEpoch,
                to writer: SegmentedFMP4Writer
            ) async throws {
                let buffer = completeEpoch.buffers[index]
                let counts = try aacEpochCounts([buffer])
                let chunk = AACEncodedEpoch(
                    identity: completeEpoch.identity,
                    buffers: [buffer], realSampleCount: counts.real,
                    totalDecodedFrames: counts.total,
                    leadingFrames: counts.leading,
                    trailingFrames: counts.trailing,
                    actualLeadingPrimeFrames: UInt32(counts.leading),
                    actualTrailingPrimeFrames: UInt32(counts.trailing),
                    bandwidth: completeEpoch.bandwidth,
                    packetLease: completeEpoch.packetLease,
                    formatLease: completeEpoch.formatLease,
                    outputTimings: completeEpoch.outputTimings.isEmpty
                        ? [] : [completeEpoch.outputTimings[index]])
                try await writer.appendAACEncodedEpochAwaitingReadiness(chunk, coordinator: boundary)
            }
            let audioEpoch = try makeCompleteEpoch(retimedAudio,
                outputTimings: retimedInput.outputTimings, seed: audio)
            let additionalEpoch = try makeCompleteEpoch(
                additionalRetimedInput.buffers,
                outputTimings: additionalRetimedInput.outputTimings,
                seed: additionalAudioSeed)
            accumulatedAudioEpoch = audioEpoch
            accumulatedAdditionalAudioEpoch = additionalEpoch
            var audioIndex = 0
            var additionalAudioIndex = 0
            // 视频以 PTS、音频以 AU 结束时刻排序：这样越过共同边界的首个
            // AAC AU 前，video IDR 已先把该边界放进固定四槽；p2/p4 同时刻
            // 固定按 p2→p4，任一路都不会跑到另一条 rendition 前面。
            while videoIndex < videoOutputs.count
                    || audioIndex < audioEpoch.buffers.count
                    || additionalAudioIndex < additionalEpoch.buffers.count {
                let audioEnd = audioIndex < audioEpoch.buffers.count
                    ? CMTimeAdd(
                        CMSampleBufferGetOutputPresentationTimeStamp(
                            audioEpoch.buffers[audioIndex]),
                        CMSampleBufferGetDuration(audioEpoch.buffers[audioIndex]))
                    : .positiveInfinity
                let additionalEnd = additionalAudioIndex < additionalEpoch.buffers.count
                    ? CMTimeAdd(
                        CMSampleBufferGetOutputPresentationTimeStamp(
                            additionalEpoch.buffers[additionalAudioIndex]),
                        CMSampleBufferGetDuration(
                            additionalEpoch.buffers[additionalAudioIndex]))
                    : .positiveInfinity
                let videoStart = videoIndex < videoOutputs.count
                    ? CMSampleBufferGetPresentationTimeStamp(
                        videoOutputs[videoIndex].sampleBuffer)
                    : .positiveInfinity
                if videoIndex < videoOutputs.count,
                   CMTimeCompare(videoStart, audioEnd) <= 0,
                   CMTimeCompare(videoStart, additionalEnd) <= 0 {
                    let output = videoOutputs[videoIndex]
                    try await videoWriter.appendVideoAwaitingReadiness(output,
                        ticket: boundary.issueVideoAppend(for: output,
                            writerBinding: videoBinding))
                    videoIndex += 1
                } else if audioIndex < audioEpoch.buffers.count,
                          CMTimeCompare(audioEnd, additionalEnd) <= 0 {
                    try await appendAccessUnit(at: audioIndex,
                        from: audioEpoch, to: audioWriter)
                    audioIndex += 1
                } else {
                    try await appendAccessUnit(at: additionalAudioIndex,
                        from: additionalEpoch, to: additionalAudioWriter)
                    additionalAudioIndex += 1
                }
            }
        } else {
            let workspace = AACCalibrationWorkspace()
            for (index, buffer) in retimedAudio.enumerated() {
                let bufferEnd = CMTimeAdd(
                    CMSampleBufferGetOutputPresentationTimeStamp(buffer),
                    CMSampleBufferGetDuration(buffer)
                )
                while videoIndex < videoOutputs.count,
                      CMTimeCompare(
                        CMSampleBufferGetPresentationTimeStamp(
                            videoOutputs[videoIndex].sampleBuffer
                        ),
                        bufferEnd
                      ) < 0 {
                    let output = videoOutputs[videoIndex]
                    try await videoWriter.appendVideoAwaitingReadiness(output,
                        ticket: boundary.issueVideoAppend(for: output,
                            writerBinding: videoBinding))
                    videoIndex += 1
                }
                let decoded = CMSampleBufferGetNumSamples(buffer) * 1_024
                let bytes = CMSampleBufferGetDataBuffer(buffer)
                    .map(CMBlockBufferGetDataLength) ?? 0
                let epoch = AACEncodedEpoch(identity: audio.streamSummary.identity,
                    buffers: [buffer], realSampleCount: decoded,
                    totalDecodedFrames: decoded, leadingFrames: 0, trailingFrames: 0,
                    actualLeadingPrimeFrames: 0, actualTrailingPrimeFrames: 0,
                    bandwidth: audio.streamSummary.bandwidth,
                    packetLease: try workspace.acquire(.aacPackets, bytes: bytes),
                    formatLease: try workspace.acquire(.nonPayload, bytes: 1_024),
                    outputTimings: [retimedInput.outputTimings[index]])
                try await audioWriter.appendAACEncodedEpochAwaitingReadiness(epoch, coordinator: boundary)
            }
            while videoIndex < videoOutputs.count {
                let output = videoOutputs[videoIndex]
                try await videoWriter.appendVideoAwaitingReadiness(output,
                    ticket: boundary.issueVideoAppend(for: output,
                        writerBinding: videoBinding))
                videoIndex += 1
            }
        }
        task21FixturePhase("av.append.complete", enabled: diagnosticPhases)
        task21FixturePhase("av.audio.finish.begin", enabled: diagnosticPhases)
        _ = try await audioWriter.finish()
        task21FixturePhase("av.audio.finish.returned", enabled: diagnosticPhases)
        task21FixturePhase("av.video.finish.begin", enabled: diagnosticPhases)
        _ = try await videoWriter.finish()
        task21FixturePhase("av.video.finish.returned", enabled: diagnosticPhases)
        if let additionalAudioWriter {
            task21FixturePhase("av.additionalAudio.finish.begin", enabled: diagnosticPhases)
            _ = try await additionalAudioWriter.finish()
            task21FixturePhase("av.additionalAudio.finish.returned", enabled: diagnosticPhases)
        }

        let audioInitialization = try XCTUnwrap(audioSink.take(.initialization))
        let videoInitialization = try XCTUnwrap(videoSink.take(.initialization))
        let additionalAudioInitialization = try additionalAudioSink.map {
            try XCTUnwrap($0.take(.initialization))
        }
        let audioObjects = drainMedia(audioSink)
        let videoObjects = drainMedia(videoSink)
        let additionalAudioObjects = additionalAudioSink.map(drainMedia) ?? []
        let requiredObjectCount = additionalAudioSeed == nil ? 7 : 6
        guard audioObjects.count >= requiredObjectCount,
              videoObjects.count >= requiredObjectCount else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        if additionalAudioWriter != nil,
           additionalAudioObjects.count < requiredObjectCount {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let audioProof = try FinalFMP4Validator(binding: audioBinding, mediaType: .audio)
            .validateInitialization(audioInitialization)
        let videoProof = try FinalFMP4Validator(binding: videoBinding, mediaType: .video)
            .validateInitialization(videoInitialization)
        let additionalAudioProof = try additionalAudioBinding.map { binding in
            try FinalFMP4Validator(binding: binding, mediaType: .audio)
                .validateInitialization(try XCTUnwrap(additionalAudioInitialization))
        }
        let audioTimeline = SegmentTimelineValidator(proof: audioProof)
        let videoTimeline = SegmentTimelineValidator(proof: videoProof)
        let selectedAudioObjects = additionalAudioSeed == nil && !includeTerminalTail
            ? Array(audioObjects.prefix(7)) : audioObjects
        let selectedVideoObjects = additionalAudioSeed == nil && !includeTerminalTail
            ? Array(videoObjects.prefix(7)) : videoObjects
        if additionalAudioSeed != nil {
            guard audioObjects.count <= 7, videoObjects.count <= 7,
                  additionalAudioObjects.count <= 7 else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
        }
        let audioPackets = try selectedAudioObjects.map {
            Task19Packet(object: $0,
                receipt: try audioTimeline.validate($0, using: audioProof),
                relay: audioRelay)
        }
        let videoPackets = try selectedVideoObjects.map {
            Task19Packet(object: $0,
                receipt: try videoTimeline.validate($0, using: videoProof),
                relay: videoRelay)
        }
        let additionalAudioPackets = try additionalAudioProof.map { proof in
            let timeline = SegmentTimelineValidator(proof: proof)
            return try additionalAudioObjects.map {
                Task19Packet(object: $0,
                    receipt: try timeline.validate($0, using: proof),
                    relay: additionalAudioRelay!)
            }
        }
        let commonBoundaries = videoPackets.map(\.receipt.presentationRange.start)
        guard commonBoundaries.count >= 6,
              let videoStart = videoPackets.first?.receipt.presentationRange.start,
              let audioEnd = audioPackets.last?.receipt.presentationRange.end,
              let videoEnd = videoPackets.last?.receipt.presentationRange.end,
              try HLSChecked.compare(
                videoEnd.subtracting(videoStart),
                ExactMediaTime(value: 3, timescale: 1)) >= 0 else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let liveEdge = CMTimeCompare(audioEnd.cmTime, videoEnd.cmTime) <= 0
            ? audioEnd : videoEnd
        let dimensions = CMVideoFormatDescriptionGetDimensions(videoFormat)
        let codec = try XCTUnwrap(
            videoInitialization.publicationEvidence?.format.codec
        )
        let endpointEpoch: AACEncodedEpoch
        if let accumulatedAudioEpoch {
            endpointEpoch = accumulatedAudioEpoch
        } else {
            let endpointWorkspace = AACCalibrationWorkspace()
            let endpointByteCount = retimedAudio.reduce(0) { partial, buffer in
                partial + (CMSampleBufferGetDataBuffer(buffer)
                    .map(CMBlockBufferGetDataLength) ?? 0)
            }
            let counts = try aacEpochCounts(retimedAudio)
            endpointEpoch = AACEncodedEpoch(identity: audio.streamSummary.identity,
                buffers: retimedAudio, realSampleCount: counts.real,
                totalDecodedFrames: counts.total,
                leadingFrames: counts.leading, trailingFrames: counts.trailing,
                actualLeadingPrimeFrames: UInt32(counts.leading),
                actualTrailingPrimeFrames: UInt32(counts.trailing),
                bandwidth: audio.streamSummary.bandwidth,
                packetLease: try endpointWorkspace.acquire(.aacPackets,
                                                            bytes: endpointByteCount),
                formatLease: try endpointWorkspace.acquire(.nonPayload, bytes: 1_024),
                outputTimings: retimedInput.outputTimings)
        }
        let endpointAuthority = try audioWriter.makeAACEffectiveEndpointAuthority(
            epoch: endpointEpoch, initializationObject: audioInitialization,
            mediaObjects: audioObjects)
        let additionalAudio: AdditionalAudio?
        if let additionalAudioWriter, let additionalAudioRelay,
           let additionalAudioInitialization, let additionalAudioProof,
           let additionalAudioPackets {
            let additionalEndpointEpoch = try XCTUnwrap(
                accumulatedAdditionalAudioEpoch)
            let additionalEndpointAuthority = try additionalAudioWriter
                .makeAACEffectiveEndpointAuthority(
                    epoch: additionalEndpointEpoch,
                    initializationObject: additionalAudioInitialization,
                    mediaObjects: additionalAudioObjects)
            additionalAudio = AdditionalAudio(
                relay: additionalAudioRelay,
                initialization: additionalAudioInitialization,
                proof: additionalAudioProof,
                packets: additionalAudioPackets,
                endpointAuthority: additionalEndpointAuthority)
        } else {
            additionalAudio = nil
        }
        return Task21RealAVSeed(audioRelay: audioRelay,
            audioInitialization: audioInitialization, audioProof: audioProof,
            audioPackets: audioPackets, endpointAuthority: endpointAuthority,
            audioRenditionBinding: try XCTUnwrap(audioWriter.aacRenditionTerminalBinding),
            videoRelay: videoRelay,
            videoInitialization: videoInitialization, videoProof: videoProof,
            videoPackets: videoPackets, sourceOrigin: sourceOrigin,
            commonBoundaries: commonBoundaries, liveEdge: liveEdge,
            videoDimensions: dimensions, videoCodec: codec,
            additionalAudio: additionalAudio)
    }

    static func finiteSeedOwnershipLimits(submissionCounts: [Int]) throws
        -> SegmentedFMP4WriterOwnershipLimits {
        let hardCapacity = 384
        guard let maximum = submissionCounts.max(), maximum > 0,
              submissionCounts.allSatisfy({ $0 > 0 }), maximum < hardCapacity - 1 else {
            throw AVPlayerItemCoordinatorFailure.capacityExceeded
        }
        // This finite seed supports lifecycle assertions and never rolls over.
        // Splitting real AAC buckets retains one ownership per AU, so reserve
        // one soft-threshold slot beyond the exact largest track, while keeping
        // the fixture's existing hard cap. Production defaults are unchanged.
        return .init(rolloverThreshold: maximum + 1, hardCapacity: hardCapacity)
    }

    static func retimedAudioAccessUnits(
        _ buffers: [CMSampleBuffer], startingAt requestedStart: CMTime? = nil
    ) throws -> [CMSampleBuffer] {
        try retimedAudioInput(buffers, startingAt: requestedStart).buffers
    }

    private static func retimedAudioInput(
        _ buffers: [CMSampleBuffer], startingAt requestedStart: CMTime? = nil
    ) throws -> (buffers: [CMSampleBuffer], outputTimings: [WriterInputOutputTiming]) {
        // Removing the leading trim keeps its packets: the original first second
        // can become 49 * 1024 / 48000 = 1.045333 seconds. Submit individual AUs so
        // the next common cut is encountered within the strict 1024/48000 window.
        try splitAACAccessUnits(retimedUntrimmedAudio(buffers, startingAt: requestedStart))
    }

    private static func retimedUntrimmedAudio(
        _ buffers: [CMSampleBuffer],
        startingAt requestedStart: CMTime? = nil
    ) throws
        -> [CMSampleBuffer] {
        guard let first = buffers.first else { return [] }
        var next = requestedStart
            ?? CMSampleBufferGetOutputPresentationTimeStamp(first)
        return try buffers.map { original in
            guard let format = CMSampleBufferGetFormatDescription(original),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  asbd.mFramesPerPacket > 0,
                  asbd.mSampleRate.rounded(.towardZero) == asbd.mSampleRate,
                  let sampleRate = Int32(exactly: asbd.mSampleRate),
                  let framesPerPacket = Int64(exactly: asbd.mFramesPerPacket) else {
                throw AACRenditionFailure.invalidInput
            }
            let packetCount = CMSampleBufferGetNumSamples(original)
            let frameCount = framesPerPacket.multipliedReportingOverflow(
                by: Int64(packetCount))
            guard !frameCount.overflow else {
                throw AACRenditionFailure.invalidInput
            }
            let packetDuration = CMTime(value: framesPerPacket,
                                        timescale: sampleRate)
            let bufferDuration = CMTime(value: frameCount.partialValue,
                                        timescale: sampleRate)
            var copied: CMSampleBuffer?
            var timing = CMSampleTimingInfo(
                duration: packetDuration,
                presentationTimeStamp: next,
                decodeTimeStamp: .invalid)
            try AACRenditionEncoder.check(CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: original,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleBufferOut: &copied
            ))
            let buffer = try XCTUnwrap(copied)
            CMRemoveAttachment(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtStart)
            CMRemoveAttachment(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
            try AACRenditionEncoder.check(CMSampleBufferSetOutputPresentationTimeStamp(
                        buffer,
                        newValue: next
            ))
            next = CMTimeAdd(next, bufferDuration)
            return buffer
        }
    }

    /// 先固定真实秒桶，再把每个压缩 packet 拆回一个 AAC AU。
    /// boundary 因而逐 AU 看到 1024/48k cadence；payload、format 与双 PTS
    /// 均来自系统编码结果，trim 只允许留在完整 epoch 的首尾。
    private static func splitAACAccessUnits(
        _ buffers: [CMSampleBuffer]
    ) throws -> (buffers: [CMSampleBuffer], outputTimings: [WriterInputOutputTiming]) {
        guard let first = buffers.first, let last = buffers.last else { return ([], []) }
        let leadingTrim = Task21RealAACSeed.trimTime(first,
            key: kCMSampleBufferAttachmentKey_TrimDurationAtStart)
        let trailingTrim = Task21RealAACSeed.trimTime(last,
            key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
        let expectedPayloadBytes = buffers.reduce(0) { partial, buffer in
            partial + (CMSampleBufferGetDataBuffer(buffer)
                .map(CMBlockBufferGetDataLength) ?? 0)
        }
        var accessUnits: [CMSampleBuffer] = []
        var outputTimings: [WriterInputOutputTiming] = []
        accessUnits.reserveCapacity(buffers.reduce(0) {
            $0 + CMSampleBufferGetNumSamples($1)
        })
        for buffer in buffers {
            guard let format = CMSampleBufferGetFormatDescription(buffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  asbd.mFramesPerPacket > 0,
                  asbd.mSampleRate.rounded(.towardZero) == asbd.mSampleRate,
                  let sampleRate = Int32(exactly: asbd.mSampleRate),
                  let framesPerPacket = Int64(exactly: asbd.mFramesPerPacket),
                  CMSampleBufferGetNumSamples(buffer) > 0 else {
                throw AACRenditionFailure.invalidInput
            }
            let physicalBase = CMSampleBufferGetPresentationTimeStamp(buffer)
            let outputBase = CMSampleBufferGetOutputPresentationTimeStamp(buffer)
            guard physicalBase.isNumeric, outputBase.isNumeric else {
                throw AACRenditionFailure.invalidInput
            }
            let packetDuration = CMTime(value: framesPerPacket,
                                        timescale: sampleRate)
            for sampleIndex in 0..<CMSampleBufferGetNumSamples(buffer) {
                var ranged: CMSampleBuffer?
                try AACRenditionEncoder.check(CMSampleBufferCopySampleBufferForRange(
                    allocator: kCFAllocatorDefault,
                    sampleBuffer: buffer,
                    sampleRange: CFRange(location: sampleIndex, length: 1),
                    sampleBufferOut: &ranged
                ))
                let offset = CMTime(value: Int64(sampleIndex) * framesPerPacket,
                                    timescale: sampleRate)
                let physicalStart = CMTimeAdd(physicalBase, offset)
                let outputStart = CMTimeAdd(outputBase, offset)
                var timing = CMSampleTimingInfo(
                    duration: packetDuration,
                    presentationTimeStamp: physicalStart,
                    decodeTimeStamp: .invalid)
                var retimed: CMSampleBuffer?
                try AACRenditionEncoder.check(CMSampleBufferCreateCopyWithNewTiming(
                    allocator: kCFAllocatorDefault,
                    sampleBuffer: try XCTUnwrap(ranged),
                    sampleTimingEntryCount: 1,
                    sampleTimingArray: &timing,
                    sampleBufferOut: &retimed
                ))
                let accessUnit = try XCTUnwrap(retimed)
                let outputTiming = try WriterInputOutputTiming.settingExplicit(
                    outputStart, on: accessUnit)
                CMRemoveAttachment(accessUnit,
                    key: kCMSampleBufferAttachmentKey_TrimDurationAtStart)
                CMRemoveAttachment(accessUnit,
                    key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
                guard CMSampleBufferGetNumSamples(accessUnit) == 1,
                      CMFormatDescriptionEqual(
                        try XCTUnwrap(CMSampleBufferGetFormatDescription(accessUnit)),
                        otherFormatDescription: format),
                      CMTimeCompare(
                        CMSampleBufferGetPresentationTimeStamp(accessUnit),
                        physicalStart) == 0,
                      CMTimeCompare(
                        CMSampleBufferGetOutputPresentationTimeStamp(accessUnit),
                        outputStart) == 0,
                      CMTimeCompare(CMSampleBufferGetDuration(accessUnit),
                                    packetDuration) == 0 else {
                    throw AACRenditionFailure.invalidInput
                }
                accessUnits.append(accessUnit)
                outputTimings.append(outputTiming)
            }
        }
        if let leadingTrim, let firstAccessUnit = accessUnits.first {
            CMSetAttachment(firstAccessUnit,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                value: CMTimeCopyAsDictionary(leadingTrim,
                    allocator: kCFAllocatorDefault)!,
                attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        if let trailingTrim, let lastAccessUnit = accessUnits.last {
            CMSetAttachment(lastAccessUnit,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd,
                value: CMTimeCopyAsDictionary(trailingTrim,
                    allocator: kCFAllocatorDefault)!,
                attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        let actualPayloadBytes = accessUnits.reduce(0) { partial, buffer in
            partial + (CMSampleBufferGetDataBuffer(buffer)
                .map(CMBlockBufferGetDataLength) ?? 0)
        }
        guard !accessUnits.isEmpty,
              accessUnits.count <= 384,
              actualPayloadBytes == expectedPayloadBytes else {
            throw AACRenditionFailure.capacityExceeded
        }
        return (accessUnits, outputTimings)
    }

    private static func aacEpochCounts(
        _ buffers: [CMSampleBuffer]
    ) throws -> (real: Int, total: Int, leading: Int, trailing: Int) {
        guard !buffers.isEmpty else { throw AACRenditionFailure.invalidInput }
        var total = 0
        var leading = 0
        var trailing = 0
        for (index, buffer) in buffers.enumerated() {
            guard let format = CMSampleBufferGetFormatDescription(buffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  asbd.mFramesPerPacket > 0,
                  asbd.mSampleRate.rounded(.towardZero) == asbd.mSampleRate,
                  let sampleRate = Int32(exactly: asbd.mSampleRate),
                  let framesPerPacket = Int(exactly: asbd.mFramesPerPacket) else {
                throw AACRenditionFailure.invalidInput
            }
            let decoded = CMSampleBufferGetNumSamples(buffer)
                .multipliedReportingOverflow(by: framesPerPacket)
            let nextTotal = total.addingReportingOverflow(decoded.partialValue)
            guard !decoded.overflow, !nextTotal.overflow else {
                throw AACRenditionFailure.capacityExceeded
            }
            let startTrim = try trimFrames(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                sampleRate: sampleRate)
            let endTrim = try trimFrames(buffer,
                key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd,
                sampleRate: sampleRate)
            guard (index == 0 || startTrim == 0),
                  (index == buffers.count - 1 || endTrim == 0),
                  startTrim + endTrim <= decoded.partialValue else {
                throw AACRenditionFailure.invalidInput
            }
            if index == 0 { leading = startTrim }
            if index == buffers.count - 1 { trailing = endTrim }
            total = nextTotal.partialValue
        }
        let trims = leading.addingReportingOverflow(trailing)
        let real = total.subtractingReportingOverflow(trims.partialValue)
        guard !trims.overflow, !real.overflow, real.partialValue >= 0 else {
            throw AACRenditionFailure.capacityExceeded
        }
        return (real.partialValue, total, leading, trailing)
    }

    private static func trimFrames(
        _ buffer: CMSampleBuffer,
        key: CFString,
        sampleRate: Int32
    ) throws -> Int {
        guard let time = Task21RealAACSeed.trimTime(buffer, key: key) else {
            return 0
        }
        let scaled = CMTimeConvertScale(time, timescale: sampleRate,
                                        method: .default)
        guard time.isNumeric, scaled.isNumeric,
              CMTimeCompare(time, scaled) == 0,
              scaled.value >= 0,
              let result = Int(exactly: scaled.value) else {
            throw AACRenditionFailure.invalidInput
        }
        return result
    }

    private static func encodeVideo(frameCount: Int, start: CMTime,
                                    duration: CMTime) async throws
        -> [HLSVideoEncodedOutput] {
        let format = VideoEncodingInputFormatSignature(
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: 320, height: 180, bitDepth: 8, range: .video,
            primaries: .bt709, transfer: .bt709, matrix: .bt709,
            cleanAperture: nil, sampleAspectRatio: nil,
            chromaLocation: .init(topField: "Left", bottomField: "Left"),
            masteringDisplayColorVolume: nil, contentLightLevelInfo: nil
        )
        var optionalSession: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
            width: format.width, height: format.height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: format.pixelFormat,
                kCVPixelBufferWidthKey as String: format.width,
                kCVPixelBufferHeightKey as String: format.height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ] as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &optionalSession) == noErr,
              let session = optionalSession else {
            throw VTVideoEncoderFailure.hardwareEncoderNotActive
        }
        defer { VTCompressionSessionInvalidate(session) }
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: 24)),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: 24)),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 1)),
            (kVTCompressionPropertyKey_ProfileLevel,
             kVTProfileLevel_H264_High_AutoLevel),
            (kVTCompressionPropertyKey_ColorPrimaries,
             kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction,
             kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix,
             kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
        for (key, value) in properties {
            let status = VTSessionSetProperty(session, key: key, value: value)
            guard status == noErr else {
                throw VTVideoEncoderFailure.propertySet(key as String, status)
            }
        }
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            throw VTVideoEncoderFailure.hardwareEncoderNotActive
        }
        let generation = MediaGeneration(rawValue: 21)
        let firstIdentity = VideoEncodingFrameIdentity(generation: generation,
            accessUnitID: 1, sequenceNumber: 1)
        let hardwareProof = VTHardwareEncoderProof(
            sessionID: .init(rawValue: try PlaybackIdentityAllocator.shared.next(in: .nonce)),
            generation: generation,
            firstOutputIdentity: firstIdentity,
            profile: .h264High
        )
        let collector = Task21VideoOutputCollector(capacity: frameCount)
        for index in 0..<frameCount {
            let pixelBuffer = try makePixelBuffer(format: format, frame: index)
            let identity = VideoEncodingFrameIdentity(generation: generation,
                accessUnitID: UInt64(index + 1),
                sequenceNumber: UInt64(index + 1))
            let pts = CMTimeAdd(start,
                CMTimeMultiply(duration, multiplier: Int32(index)))
            let forceKeyFrame: CFDictionary? = index % 24 == 0
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
                : nil
            var flags = VTEncodeInfoFlags()
            let status = VTCompressionSessionEncodeFrame(session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: forceKeyFrame,
                infoFlagsOut: &flags) { status, infoFlags, sampleBuffer in
                    collector.receive(status: status, infoFlags: infoFlags,
                        sampleBuffer: sampleBuffer, identity: identity,
                        format: format, hardwareProof: hardwareProof)
            }
            guard status == noErr else {
                throw VTVideoEncoderFailure.encode(status)
            }
        }
        guard VTCompressionSessionCompleteFrames(session,
            untilPresentationTimeStamp: .invalid) == noErr else {
            throw VTVideoEncoderFailure.noEncodedOutput
        }
        return try collector.finish(expectedCount: frameCount)
    }

    private static func makePixelBuffer(
        format: VideoEncodingInputFormatSignature,
        frame: Int
    ) throws -> CVPixelBuffer {
        var raw: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, Int(format.width),
            Int(format.height), format.pixelFormat, attributes as CFDictionary,
            &raw) == kCVReturnSuccess, let buffer = raw else {
            throw VTVideoEncoderFailure.invalidPixelBuffer
        }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw VTVideoEncoderFailure.invalidPixelBuffer
        }
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                throw VTVideoEncoderFailure.invalidPixelBuffer
            }
            let value: UInt8 = plane == 0 ? UInt8(32 + frame % 160) : 128
            memset(base, Int32(value),
                   CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                    * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        func set(_ key: CFString, _ value: CFTypeRef) {
            CVBufferSetAttachment(buffer, key, value, .shouldPropagate)
        }
        set(kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        set(kCVImageBufferChromaLocationTopFieldKey, "Left" as CFString)
        set(kCVImageBufferChromaLocationBottomFieldKey, "Left" as CFString)
        return buffer
    }

    private static func drainMedia(_ sink: Task19SystemSink) -> [SealedMediaObject] {
        var result: [SealedMediaObject] = []
        while let object = sink.take(.media) { result.append(object) }
        return result
    }
}

/// VideoToolbox 可以在收到后续帧或 flush 前暂存输出，因此测试夹具必须先批量提交，
/// 再一次性完成编码。collector 固定容量并在同一锁域内记录首个终态，避免逐帧
/// continuation 与编码器内部缓冲形成互等，也避免 teardown 遗留未恢复 waiter。
final class Task21VideoOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var outputs: [HLSVideoEncodedOutput] = []
    private var failure: Error?

    init(capacity: Int) {
        self.capacity = capacity
        outputs.reserveCapacity(capacity)
    }

    func receive(status: OSStatus, infoFlags: VTEncodeInfoFlags,
                 sampleBuffer: CMSampleBuffer?,
                 identity: VideoEncodingFrameIdentity,
                 format: VideoEncodingInputFormatSignature,
                 hardwareProof: VTHardwareEncoderProof) {
        lock.withLock {
            guard failure == nil else { return }
            guard status == noErr,
                  !infoFlags.contains(.frameDropped),
                  let sampleBuffer else {
                failure = VTVideoEncoderFailure.callback(status)
                return
            }
            guard outputs.count < capacity else {
                failure = AVPlayerItemCoordinatorFailure.capacityExceeded
                return
            }
            outputs.append(HLSVideoEncodedOutput(
                sourceIdentity: identity,
                sampleBuffer: sampleBuffer,
                presentationOrigin: .raw,
                inputFormatSignature: format,
                hardwareProof: hardwareProof
            ))
        }
    }

    func finish(expectedCount: Int) throws -> [HLSVideoEncodedOutput] {
        try lock.withLock {
            if let failure { throw failure }
            guard expectedCount == capacity, outputs.count == expectedCount else {
                throw VTVideoEncoderFailure.noEncodedOutput
            }
            let ordered = outputs.sorted {
                $0.sourceIdentity.sequenceNumber < $1.sourceIdentity.sequenceNumber
            }
            guard ordered.enumerated().allSatisfy({ index, output in
                output.sourceIdentity.sequenceNumber == UInt64(index + 1)
            }) else {
                throw VTVideoEncoderFailure.noEncodedOutput
            }
            return ordered
        }
    }
}

enum Task21Fixtures {
    static let proofIdentity = UUID(uuidString: "00000000-0000-0000-0000-000000002101")!
    static let segmentReceiptIdentity = UUID(uuidString: "00000000-0000-0000-0000-000000002102")!
    static let writerReceiptIdentity = UUID(uuidString: "00000000-0000-0000-0000-000000002103")!
    static let mappingReportIdentity = UUID(uuidString: "00000000-0000-0000-0000-000000002104")!
    static let playlistSnapshotIdentity = UUID(uuidString: "00000000-0000-0000-0000-000000002105")!
    static let initializationBacking = SealedMediaBackingIdentity(
        rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000002106")!)
    static let mediaBacking = SealedMediaBackingIdentity(
        rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000002107")!)
    static let oneSample = 1.0 / 48_000.0
    static let uninformativeURIs = [
        URL(string: "http://127.0.0.1/master.m3u8")!,
        URL(string: "http://127.0.0.1/video/index.m3u8")!,
        URL(string: "https://example.invalid/external.m4s")!,
    ]

    static func time(_ seconds: Double) -> ExactMediaTime {
        ExactMediaTime(value: Int64((seconds * 48_000).rounded()), timescale: 48_000)
    }

    static func binding(seed: UInt64) -> FMP4WriterBinding {
        FMP4WriterBinding(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: seed),
            itemGeneration: .init(rawValue: seed + 1),
            mediaEpoch: .init(rawValue: seed + 2),
            publicationParticipantID: .init(rawValue: seed + 3),
            renditionIdentity: .init(rawValue: seed + 4),
            writerIdentity: .init(rawValue: seed + 5)
        )
    }

    static func request(item: AVPlayerItemInstanceIdentity, liveEdge: ExactMediaTime,
                        boundaries: [ExactMediaTime],
                        directAudioOnlyRendition: AudioRenditionIdentity?,
                        requiresAACEndpointAuthority: Bool = false)
        -> AVPlayerItemPreparationRequest {
        let rendition = directAudioOnlyRendition ?? .init(rawValue: 2)
        return AVPlayerItemPreparationRequest(
            itemURL: URL(string: "http://127.0.0.1:49152/v1/token/91/master.m3u8")!,
            item: item,
            publicationSequence: 7,
            audioParticipants: [.init(renditionIdentity: rendition,
                codec: requiresAACEndpointAuthority ? .aac : .explicitlyNonAAC,
                terminalBinding: nil)],
            directAudioOnlyRendition: directAudioOnlyRendition
        )
    }

    static func staleLifecycleItem(from item: AVPlayerItemInstanceIdentity) -> AVPlayerItemInstanceIdentity {
        .init(outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 88_001),
              itemGeneration: item.itemGeneration)
    }

    static func staleGenerationItem(from item: AVPlayerItemInstanceIdentity) -> AVPlayerItemInstanceIdentity {
        .init(outputLifecycleEpoch: item.outputLifecycleEpoch,
              itemGeneration: item.itemGeneration + 1)
    }

    static func suspendTicket(lifecycle: OutputLifecycleEpoch, activation: ActivationEpoch?,
                              nonce: UInt64) -> OutputSuspendTicket {
        let resource = ControlResourceIdentity.outputLifecycle(lifecycle)
        let owner = ControlTaskOwnerTicket(resourceIdentity: resource, nonce: nonce)
        let group = ControlTaskGroupTicket(resourceIdentity: resource, ownerTicket: owner,
                                           nonce: nonce + 1)
        return OutputSuspendTicket(task: .init(group: group, nonce: nonce + 2),
                                   lifecycle: lifecycle, priorActivation: activation,
                                   anchorInstant: nonce + 3)
    }

    static func closeClaim(item: AVPlayerItemInstanceIdentity, activation: ActivationEpoch,
                           suspend: OutputSuspendTicket, nonce: UInt64)
        -> PotentiallyAudibleOutputCloseClaim {
        .init(intervalKey: .init(backendObjectNonce: nonce,
            backendIdentity: item.outputLifecycleEpoch.backendIdentity,
            outputLifecycle: item.outputLifecycleEpoch,
            itemGeneration: item.itemGeneration,
            activation: activation), suspendTicket: suspend, stopNonce: nonce + 1)
    }

    static func endpointDependency() -> AVPlayerCoverageDependencyEvidence {
        .init(mediaEpoch: 41_002, epochProofIdentity: proofIdentity,
              segmentReceiptIdentity: segmentReceiptIdentity,
              initializationBackingIdentity: initializationBacking,
              mediaBackingIdentity: mediaBacking,
              initializationBodyCompleted: true, mediaBodyCompleted: true)
    }

    static func replacing(_ value: AACEffectiveEndpointReceipt, trailing: Int64,
                          real: Int64, end: ExactMediaTime) -> AACEffectiveEndpointReceipt {
        .init(writerReceiptIdentity: value.writerReceiptIdentity, binding: value.binding,
              encoderIdentity: value.encoderIdentity, sampleRate: value.sampleRate,
              inputPhysicalBase: value.inputPhysicalBase,
              inputEffectiveBase: value.inputEffectiveBase,
              writtenPhysicalBase: value.writtenPhysicalBase,
              writtenEffectiveBase: value.writtenEffectiveBase,
              timelineOffset: value.timelineOffset, realSampleCount: real,
              totalDecodedFrames: value.totalDecodedFrames, leadingFrames: value.leadingFrames,
              trailingFrames: trailing, inputEvidenceCount: value.inputEvidenceCount,
              inputEvidenceDigest: value.inputEvidenceDigest,
              callbackEvidenceCount: value.callbackEvidenceCount,
              callbackEvidenceDigest: value.callbackEvidenceDigest,
              mappingReportIdentity: value.mappingReportIdentity,
              initializationBackingIdentity: value.initializationBackingIdentity,
              firstMedia: value.firstMedia, terminalMedia: value.terminalMedia,
              terminalLogicalSequence: value.terminalLogicalSequence,
              lastEffectiveEnd: end,
              terminalPhysicalEnd: value.terminalPhysicalEnd)
    }
}

@MainActor
struct Task21RetiredPreparationLogAttempt {
    let builder: Task21LogFailureBundleBuilder
    let item: AVPlayerItemInstanceIdentity
    let ticket: PrepareTicket
}

@MainActor
final class Task21LogTransportOwner {
    private var fixture: Task21HarnessAuthorityFixture?
    init(fixture: Task21HarnessAuthorityFixture) { self.fixture = fixture }
    func retire() async throws {
        guard let fixture else { return }
        try await fixture.retireTransportAwaitingCompletion()
        self.fixture = nil
    }
}

/// The real backend binds this genuine attempt relay. Only its event delivery is
/// held in a scalar so the test can inspect the scope before owned terminal cleanup.
final class Task21LogFailureBundleBuilder: HLSOutputItemBundleBuilding, @unchecked Sendable {
    private final class Events: @unchecked Sendable {
        let lock = NSLock()
        var event: PlaybackPipelineEvent?
        var eventCount = 0
        var retireCount = 0
    }
    private let replacement: AVPlayerItemReplacementBundle
    private let replacementFailure: (first: ErrorDiagnosticSnapshot?, thrown: ErrorDiagnosticSnapshot)?
    private let retireProducer: HLSOutputItemBundle.ProducerRetirement
    private let events = Events()
    private let lock = NSLock()
    private var storedRelay: HLSRuntimeFailureRelay?
    private var storedPrepareTicket: PrepareTicket?
    private var builds = 0
    // A dedicated paired ledger makes the exact charge/last-alias assertion atomic
    // with respect to this test; unrelated shared resource releases cannot affect it.
    private let metadataLedger = PlaybackResourceContextLedger(
        applicationLedger: HLSDeliveryApplicationChargeLedger())
    var relay: HLSRuntimeFailureRelay? { lock.withLock { storedRelay } }
    var prepareTicket: PrepareTicket? { lock.withLock { storedPrepareTicket } }
    var buildCount: Int { lock.withLock { builds } }
    var metadataChargedBytes: Int { metadataLedger.chargedBytes }
    var event: PlaybackPipelineEvent? { events.lock.withLock { events.event } }
    var eventCount: Int { events.lock.withLock { events.eventCount } }
    var retireCount: Int { events.lock.withLock { events.retireCount } }

    init(replacement: AVPlayerItemReplacementBundle,
         replacementFailure: (first: ErrorDiagnosticSnapshot?, thrown: ErrorDiagnosticSnapshot)? = nil,
         retireProducer: @escaping HLSOutputItemBundle.ProducerRetirement) {
        self.replacement = replacement
        self.replacementFailure = replacementFailure
        self.retireProducer = retireProducer
    }

    func releaseObservedFailure() {
        lock.withLock { storedRelay = nil }
        events.lock.withLock { events.event = nil }
    }

    func makeBundle(invocation: ControlTaskRegistry.BackendPrepareInvocation)
        async throws -> HLSOutputItemBundle {
        let metadata = try HLSRuntimeFailureMetadataOwner.reserve(in: metadataLedger)
        let events = events
        let scope = PlaybackBackendPrepareFailureScope(ticket: invocation.ticket)
        let relay = try HLSRuntimeFailureRelay(metadataOwner: metadata) { diagnostic, owner in
            events.lock.withLock {
                events.eventCount += 1
                if events.event == nil {
                    events.event = .backendFailed(diagnostic, prepareScope: scope, metadataOwner: owner)
                }
            }
        }
        let build = lock.withLock { () -> Int in
            storedRelay = relay
            storedPrepareTicket = invocation.ticket
            builds += 1
            return builds
        }
        if build == 2, let replacementFailure {
            // No replacement graph is installed or started in this producer-error
            // fixture. The original graph already retired through its real callback.
            return HLSOutputItemBundle(startProducer: {
                if let first = replacementFailure.first { relay.record(first) }
                throw replacementFailure.thrown
            }, retireProducer: {
                events.lock.withLock { events.retireCount += 1 }
                return true
            }, runtimeFailure: relay)
        }
        let replacement = replacement
        let retireProducer = retireProducer
        return HLSOutputItemBundle(replacement: replacement, startProducer: { replacement },
            retireProducer: {
                events.lock.withLock { events.retireCount += 1 }
                return await retireProducer()
            },
            runtimeFailure: relay)
    }
}

struct Task21HeldPrefixBundleBuilder: HLSOutputItemBundleBuilding {
    let replacement: AVPlayerItemReplacementBundle
    let gate: Task21RetirementCompletionGate
    let retireProducer: HLSOutputItemBundle.ProducerRetirement

    func makeBundle(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws -> HLSOutputItemBundle {
        HLSOutputItemBundle(replacement: replacement, startProducer: {
            await gate.wait()
            return replacement
        }, retireProducer: retireProducer)
    }
}

struct Task27FixedHLSBundleBuilder: HLSOutputItemBundleBuilding {
    let replacement: AVPlayerItemReplacementBundle
    func makeBundle(invocation: ControlTaskRegistry.BackendPrepareInvocation)
        async throws -> HLSOutputItemBundle {
        HLSOutputItemBundle(replacement: replacement,
            startProducer: { replacement }, retireProducer: { true })
    }
}

final class Task27HLSBackendForwarder: PlaybackBackend,
    BackendPublicationReplacementAuthorityInstalling, @unchecked Sendable {
    let backendPublicationReplacementAuthoritySlot =
        ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot()
    private let lock = NSLock()
    private var target: HLSAVPlayerPlaybackBackend?
    func attach(_ target: HLSAVPlayerPlaybackBackend) { lock.withLock { self.target = target } }
    private var backend: HLSAVPlayerPlaybackBackend { lock.withLock { target! } }
    var identity: PlaybackBackendIdentity {
        lock.withLock { target?.identity } ?? .init(
            sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0)
    }
    var presentation: PlaybackPresentation? { nil }
    var outputItemGeneration: UInt64? { lock.withLock { target?.outputItemGeneration } }
    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        try await backend.prepare(invocation: invocation)
    }
    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        try await backend.reprepare(invocation: invocation)
    }
    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        try await backend.activateOutput(invocation: invocation)
    }
    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async
        -> BackendSuspendResult {
        await backend.suspendOutput(invocation: invocation)
    }
    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        await backend.retireOutput(epoch: epoch)
    }
    func metricsSnapshot(window: Duration) -> PlaybackMetricsSnapshot? { nil }
}

/// Real two-audio publication for classifier integration. Only the selected audio
/// and video bodies are served; the alternative remains genuinely advertised.
@MainActor
final class Task21AdvertisedAudioFixture {
    let publication: Task19Harness
    let server: LoopbackHTTPServer
    let source: LoopbackAVPlayerPreparationEvidenceSource
    let request: AVPlayerItemPreparationRequest
    let driver: Task21FakeDriver
    let coordinator: AVPlayerItemCoordinator
    let selectedURL: URL
    let alternativeURL: URL
    var item: AVPlayerItemInstanceIdentity { request.item }
    private var retired = false

    private init(publication: Task19Harness, server: LoopbackHTTPServer,
                 source: LoopbackAVPlayerPreparationEvidenceSource,
                 request: AVPlayerItemPreparationRequest,
                 driver: Task21FakeDriver, coordinator: AVPlayerItemCoordinator,
                 selectedURL: URL, alternativeURL: URL) {
        self.publication = publication
        self.server = server
        self.source = source
        self.request = request
        self.driver = driver
        self.coordinator = coordinator
        self.selectedURL = selectedURL
        self.alternativeURL = alternativeURL
    }

    static func make() async throws -> Task21AdvertisedAudioFixture {
        let box = FinalLockedValue<Task19Harness>()
        let prepare: @Sendable (LoopbackSessionToken) async throws -> LoopbackPreparedPublication = { token in
            let clock = try HLSNaturalEndPublicationClock.make()
            let publication = try await Task19Harness(loopbackSession: token, audioCount: 2,
                terminalLogicalSequence: 5, publicationClock: clock)
            try await publication.initial()
            let terminal = try await publication.publisher.drainNaturalEnd()
            XCTAssertEqual(terminal, .endListPublished)
            box.value = publication
            let snapshot = try XCTUnwrap(publication.publisher.visible)
            let declaration = try XCTUnwrap(snapshot.participantVector.first).declaration
            return LoopbackPreparedPublication(store: publication.store,
                declaration: declaration, snapshot: snapshot)
        }
        let server = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
            itemGeneration: 19, now: { 0 }, logger: { _ in }, responseFailure: { _, _ in },
            prepare: prepare)
        var reservedSource: LoopbackAVPlayerPreparationEvidenceSource?
        do {
            let publication = try XCTUnwrap(box.value)
            let snapshot = try XCTUnwrap(publication.publisher.visible)
            let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
            reservedSource = source
            let item = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: try XCTUnwrap(snapshot.participantVector.first).binding.outputLifecycleEpoch,
                itemGeneration: 19)
            let bundle = try LoopbackAVPlayerPreparationBundle(evidenceSource: source, item: item)
            func playlist(_ id: UInt64) throws -> URL {
                let entry = try XCTUnwrap(snapshot.participantVector.first { $0.participantID == id })
                return try XCTUnwrap(URL(string: entry.declaration.playlistURI(participantID: id),
                                         relativeTo: server.baseURL)?.absoluteURL)
            }
            let selectedURL = try playlist(2)
            let alternativeURL = try playlist(3)
            var urls = [bundle.request.itemURL, try playlist(1), selectedURL, alternativeURL]
            for id: UInt64 in [1, 2] {
                let media = try XCTUnwrap(snapshot.media[id])
                urls += try (media.initializationResources + media.resources).map {
                    try XCTUnwrap(URL(string: server.path(for: $0), relativeTo: server.baseURL)?.absoluteURL)
                }
            }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            for url in urls {
                let (body, response) = try await session.data(from: url)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                XCTAssertFalse(body.isEmpty)
            }
            _ = try await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
                server.currentAudioSelectionCapability(itemGeneration: 19,
                    publicationSequence: snapshot.publicationSequence) != nil
            }
            let selection = try XCTUnwrap(server.currentAudioSelectionCapability(itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence))
            XCTAssertEqual(selection.renditionIdentity, .init(rawValue: 2))
            let driver = Task21FakeDriver()
            let coordinator = try AVPlayerItemCoordinator(driver: driver, evidenceSource: source)
            try coordinator.install(bundle.request)
            return .init(publication: publication, server: server, source: source,
                request: bundle.request, driver: driver, coordinator: coordinator,
                selectedURL: selectedURL, alternativeURL: alternativeURL)
        } catch {
            let original = error
            do { try await retireTransport(server: server, source: reservedSource) }
            catch { XCTFail("Advertised-audio fixture creation cleanup also failed: \(error)") }
            throw original
        }
    }

    func classify(_ uri: URL) -> AccessLogURIClassification {
        source.classifyAccessLogURI(uri, itemURL: request.itemURL, item: item,
            publicationSequence: request.publicationSequence,
            selected: coordinator.selectedRenditions.first)
    }

    func shutdown() async throws {
        guard !retired else { return }
        if driver.currentItemIdentity == item {
            driver.pause(item: item)
            try await driver.setDisconnectedFromSystemAudio(true, item: item)
            driver.replaceCurrentItemWithNil(item: item)
            driver.removeObservers(item: item)
        }
        guard driver.currentItemIdentity == nil, driver.rate == 0,
              driver.disconnectedFromSystemAudio else {
            throw AVPlayerItemCoordinatorFailure.directPauseNotConfirmed
        }
        try await Self.retireTransport(server: server, source: source)
        retired = true
    }

    private static func retireTransport(server: LoopbackHTTPServer,
                                        source: LoopbackAVPlayerPreparationEvidenceSource?) async throws {
        source?.retirePreparation()
        let ticket = server.closeAdmission()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (server.usage.connections != 0 || server.usage.activeResponses != 0
                || FrozenPreparationOwner.activeHistoryServer === server),
              ContinuousClock.now < deadline {
            // Cleanup must still join physical tails when the creating task was cancelled.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        guard server.usage.connections == 0, server.usage.activeResponses == 0,
              FrozenPreparationOwner.activeHistoryServer !== server else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        try server.drain(cleanupTicket: ticket)
        try server.retire(cleanupTicket: ticket)
        XCTAssertEqual(server.usage.distinctBackingBytes, 0)
        XCTAssertEqual(server.usage.parserAndStagingBytes, 0)
    }
}

/// Only preparation is mocked. Activation is installed, claimed and signed by
/// the real Registry, and the target is the original native driver side effect.
final class Task21QueuedLogGateBackend: PlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let driver: SystemAVPlayerDriver
    private let staleFault: Bool
    private var storedIdentity = PlaybackBackendIdentity(
        sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0)
    private var item: AVPlayerItemInstanceIdentity?
    private weak var registry: ControlTaskRegistry?
    private var activationTask: ControlTaskTicket?
    private var deliveries = 0
    private var currentInvocation = false
    private var beforePlay = -1
    private var atPlayExit = -1
    private var classification: AccessLogURIClassification?
    private var returned = false
    private var failure: AVPlayerItemCoordinatorFailure?

    init(driver: SystemAVPlayerDriver, staleFault: Bool) {
        self.driver = driver
        self.staleFault = staleFault
    }
    var identity: PlaybackBackendIdentity { lock.withLock { storedIdentity } }
    var presentation: PlaybackPresentation? { nil }
    var outputItemGeneration: UInt64? { 1 }
    var hadCurrentInvocation: Bool { lock.withLock { currentInvocation } }
    var deliveriesBeforePlay: Int { lock.withLock { beforePlay } }
    var deliveriesAtPlayExit: Int { lock.withLock { atPlayExit } }
    var classifiedFault: AccessLogURIClassification? { lock.withLock { classification } }
    var playReturned: Bool { lock.withLock { returned } }
    var playFailure: AVPlayerItemCoordinatorFailure? { lock.withLock { failure } }

    func configure(identity: PlaybackBackendIdentity, item: AVPlayerItemInstanceIdentity,
                   registry: ControlTaskRegistry) {
        lock.withLock { storedIdentity = identity; self.item = item; self.registry = registry }
    }
    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        let item = try XCTUnwrap(lock.withLock { self.item })
        guard invocation.outputLifecycleEpoch == item.outputLifecycleEpoch else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        try await install(item)
    }
    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        try await prepare(invocation: invocation)
    }
    @MainActor private func install(_ item: AVPlayerItemInstanceIdentity) async throws {
        try driver.install(url: URL(fileURLWithPath: "/dev/null"), identity: item)
        try await driver.setDisconnectedFromSystemAudio(false, item: item)
        driver.eventHub.installAccessLog(classify: { _ in .invalidLocalResource }) { [weak self] _, _ in
            guard let self else { return }
            let cancellation = self.lock.withLock { () -> (ControlTaskRegistry, ControlTaskTicket)? in
                self.deliveries += 1
                guard let registry = self.registry, let ticket = self.activationTask else { return nil }
                return (registry, ticket)
            }
            if let (registry, ticket) = cancellation { _ = registry.requestCancel(ticket) }
        }
    }
    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        try await playBeforeQueuedDelivery(invocation)
    }
    @MainActor private func playBeforeQueuedDelivery(
        _ invocation: ControlTaskRegistry.BackendPositiveRateInvocation
    ) async throws {
        let item = try XCTUnwrap(lock.withLock { self.item })
        let snapshot = try XCTUnwrap(invocation.currentSnapshot)
        XCTAssertEqual(snapshot.interval.outputLifecycle, item.outputLifecycleEpoch)
        XCTAssertEqual(snapshot.interval.itemGeneration, item.itemGeneration)
        lock.withLock { currentInvocation = true; activationTask = snapshot.sourceTask }
        let observed = staleFault
            ? AVPlayerItemInstanceIdentity(outputLifecycleEpoch: item.outputLifecycleEpoch,
                                           itemGeneration: item.itemGeneration + 1) : item
        let observedClassification = driver.eventHub.classify(
            URL(string: "http://127.0.0.1/current-resource-fault")!, item: observed)
        if let observedClassification { driver.eventHub.receive(observedClassification, item: observed) }
        lock.withLock { beforePlay = deliveries; classification = observedClassification }
        defer { lock.withLock { atPlayExit = deliveries } }
        do {
            // Both methods run on this actor, and native play has no suspension
            // before its signed SDK side effect. The queued hub block is pending.
            try await driver.play(invocation: invocation, item: item)
            lock.withLock { returned = true }
        } catch {
            lock.withLock { failure = error as? AVPlayerItemCoordinatorFailure }
            throw error
        }
    }
    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async -> BackendSuspendResult {
        // This adapter has no AVPlayer coordinator receipt issuer. It must request
        // real physical retirement instead of fabricating a quiescence proof.
        .requiresRetirement
    }
    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        guard let item = lock.withLock({ self.item }), item.outputLifecycleEpoch == epoch else {
            return .unconfirmed
        }
        do {
            await MainActor.run { driver.pause(item: item) }
            try await driver.setDisconnectedFromSystemAudio(true, item: item)
            let retired = await MainActor.run {
                driver.replaceCurrentItemWithNil(item: item)
                return driver.currentItemIdentity == nil && driver.rate == 0
                    && driver.disconnectedFromSystemAudio
            }
            return retired ? .confirmedLocalOutputStopped : .unconfirmed
        } catch { return .unconfirmed }
    }
}

/// Delay one real SDK read's return while retaining its original driver callback lease.
/// The gate never manufactures logs, callbacks, accounting credit, or a retirement receipt.
@MainActor
final class Task21HeldNativeLogReader: AVPlayerLogReading {
    private let native = SystemAVPlayerLogReader()
    private var continuation: CheckedContinuation<Void, Never>?
    private var releaseRequested = false
    private var heldFirstReturn = false
    private(set) var isHoldingReturn = false

    func readAccessLog(item: AVPlayerItem, visitURI: @MainActor (String) -> Void) async -> Int {
        let count = await native.readAccessLog(item: item, visitURI: visitURI)
        if !heldFirstReturn {
            heldFirstReturn = true
            isHoldingReturn = true
            if !releaseRequested {
                await withCheckedContinuation { continuation = $0 }
            }
            isHoldingReturn = false
        }
        return count
    }
    func readErrorLogCount(item: AVPlayerItem) async -> Int {
        await native.readErrorLogCount(item: item)
    }
    func release() {
        releaseRequested = true
        let pending = continuation
        continuation = nil
        pending?.resume()
    }
}
