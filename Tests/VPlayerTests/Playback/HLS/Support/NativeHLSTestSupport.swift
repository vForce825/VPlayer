// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CoreMedia
import Foundation
import XCTest
#if os(iOS)
import UIKit
#endif
@testable import VPlayerPlayback

// MARK: - Native HLS Adapter Lifecycle Fixtures

/// Every exit, including assertion helper timeout and a throwing test body,
/// releases gates and joins tasks before Registry/controller teardown finishes.
@MainActor
final class NativeAdapterFixture {
    enum Phase: CaseIterable { case probe, capabilities, ready, preroll, tracks, format }
    let registry: ControlTaskRegistry
    let controller: PlaybackController
    let driver = NativeFixtureDriver()
    let inspector: NativeFixtureInspector
    let factory: NativeFixtureFactory
    let probe = NativeFixtureProbe()
    var gates: [NativeFixtureGate] = []
    var tasks: [Task<Void, Never>] = []
    var metadata: [PlaybackMediaInformation?] = []
    var cleanupCompleted = false
    private let manualClock: ManualPlaybackClock?

    private init(generated: Bool, singleMedia: Bool, metrics: PlaybackMetrics?, clock: ManualPlaybackClock?) throws {
        manualClock = clock
        registry = clock.map { ControlTaskRegistry(allocator: PlaybackIdentityAllocator(), clock: $0) }
            ?? ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        inspector = NativeFixtureInspector(driver: driver)
        probe.generated = generated
        factory = NativeFixtureFactory(
            driver: driver,
            inspector: inspector,
            probe: probe,
            generated: generated,
            singleMedia: singleMedia,
            metrics: metrics
        )
        let sdk = FakeAudioSessionSDK(initialPorts: .airPlay)
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress, notificationCenter: NotificationCenter())
        let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk, monitor: monitor)
        controller = PlaybackController(
            registry: registry,
            audioSessionOwner: owner,
            routeService: PlaybackAudioRouteService(registry: registry, owner: owner),
            backendFactory: factory
        )
        inspector.preflightDiagnosticAlive = { [weak probe] in probe?.diagnosticAlive == true }
    }

    static func withFixture(
        generated: Bool = false,
        singleMedia: Bool = false,
        metrics: PlaybackMetrics? = nil,
        clock: ManualPlaybackClock? = nil,
        _ body: (NativeAdapterFixture) async throws -> Void
    ) async throws {
        let fixture = try NativeAdapterFixture(generated: generated, singleMedia: singleMedia, metrics: metrics, clock: clock)
        var failure: (any Error)?
        do { try await body(fixture) } catch { failure = error }
        fixture.gates.forEach { $0.release() }
        fixture.tasks.forEach { $0.cancel() }
        for task in fixture.tasks { await task.value }
        await fixture.controller.stop()
        await fixture.registry.joinOwnedTerminalCleanup()
        fixture.factory.backend = nil
        fixture.tasks.removeAll(); fixture.metadata.removeAll()
        fixture.cleanupCompleted = true
        XCTAssertNil(fixture.driver.currentItemIdentity)
        XCTAssertEqual(fixture.driver.rate, 0)
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot())
        if let failure { throw failure }
    }

    var isPlaying: Bool {
        let context = registry.outputResourceContextSnapshot()
        guard let context, let task = context.sourceTask else { return false }
        return context.prepared && context.interval != nil && registry.phase(of: task) == .terminal(.completed)
            && driver.rate > 0 && driver.currentItemIdentity != nil
    }

    var failure: PlaybackFailure? {
        if case let .failed(failure) = registry.playbackStateSnapshot() { return failure }
        return nil
    }

    func spawn(_ body: @escaping @MainActor () async -> Void) { tasks.append(Task { await body() }) }

    func prepareInvocation() throws -> ControlTaskRegistry.BackendPrepareInvocation {
        let ticket = try XCTUnwrap(registry.outputResourceContextSnapshot()?.prepareTicket)
        let authority = try XCTUnwrap(factory.backend?.backendPublicationReplacementAuthoritySlot.currentAuthority())
        return .init(ticket: ticket, replacementAuthority: authority)
    }

    func observeMetadata() async {
        let stream = await controller.playbackMediaInformation()
        spawn {
            for await information in stream {
                self.metadata.append(information)
                if Task.isCancelled { break }
            }
        }
    }

    func play(channelID: String = "native-fixture", observingMediaInformation: Bool = false, managed: Bool = false) {
        spawn {
            let request = PlaybackRequest(
                sourceProfileID: UUID(),
                channelID: channelID,
                streamURL: NativeFixtureFactory.rootURL,
                title: "Native fixture",
                explicitExpiry: managed ? Date().addingTimeInterval(3_600) : nil
            )
            if observingMediaInformation {
                await self.controller.play(request) { await self.observeMetadata() }
            } else {
                await self.controller.play(request)
            }
        }
    }

    func hold(_ phase: Phase, respondsToCancellation: Bool = false) -> NativeFixtureGate {
        let gate = NativeFixtureGate(respondsToCancellation: respondsToCancellation); gates.append(gate)
        switch phase {
        case .probe: probe.gate = gate
        case .capabilities: probe.capabilitiesGate = gate
        case .ready: driver.readyGate = gate
        case .preroll: driver.prerollGate = gate
        case .tracks: driver.tracksGate = gate
        case .format: inspector.gate = gate
        }
        return gate
    }

    func until(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline {
            if let manualClock, case .pending(let pending) = registry.outputRouteObservationSnapshot(),
               let observation = pending.ticket, let stability = try registry.armOutputRouteStability(observation: observation) {
                manualClock.set(max(manualClock.nowNanoseconds, stability.deadlineInstant))
            }
            await Task.yield()
        }
        guard predicate() else {
            XCTFail("Native fixture timed out at \(PlaybackDiagnosticTracker.shared.current): \(String(describing: registry.outputResourceContextSnapshot()))")
            throw HLSSourceError.deadline
        }
    }
}

@MainActor
final class NativeSystemDriverWeakObservation {
    weak var value: SystemAVPlayerDriver?
    init(_ value: SystemAVPlayerDriver?) { self.value = value }
}

final class NativeTimingWakeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func record() { lock.withLock { value += 1 } }
}

final class NativeSystemCancellationFactory: PlaybackBackendFactory, @unchecked Sendable {
    private let factory: SystemPlaybackBackendFactory
    private let lock = NSLock()
    private weak var storedBackend: HLSAVPlayerPlaybackBackend?
    var backend: HLSAVPlayerPlaybackBackend? { lock.withLock { storedBackend } }
    init(factory: SystemPlaybackBackendFactory) { self.factory = factory }
    func makeBackend(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity, tuning: PlaybackTuning,
                     channelID: String, url: URL,
                     eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws -> any PlaybackBackend {
        try await makeBackend(kind: kind, identity: identity, tuning: tuning, channelID: channelID,
            url: url, sourceContext: nil, eventSink: eventSink)
    }
    func makeBackend(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity, tuning: PlaybackTuning,
                     channelID: String, url: URL, sourceContext: PlaybackSourceContext?,
                     eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws -> any PlaybackBackend {
        let backend = try await factory.makeBackend(kind: kind, identity: identity, tuning: tuning,
            channelID: channelID, url: url, sourceContext: sourceContext, eventSink: eventSink)
        lock.withLock { storedBackend = backend as? HLSAVPlayerPlaybackBackend }
        return backend
    }
}

final class NativeFixtureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false, enteredValue = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let respondsToCancellation: Bool
    private var cancellationObservedValue = false
    init(respondsToCancellation: Bool = false) { self.respondsToCancellation = respondsToCancellation }
    var entered: Bool { lock.withLock { enteredValue } }
    var cancellationObserved: Bool { lock.withLock { cancellationObservedValue } }
    func wait() async {
        await withTaskCancellationHandler {
            await waitForRelease()
        } onCancel: {
            guard respondsToCancellation else { return }
            lock.withLock { cancellationObservedValue = true }
            release()
        }
    }
    private func waitForRelease() async {
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock { () -> Bool in
                enteredValue = true
                if open { return true }
                precondition(waiters.count < 4)
                waiters.append(continuation); return false
            }
            if immediate { continuation.resume() }
        }
    }
    func release() {
        let values = lock.withLock { let values = waiters; waiters.removeAll(); open = true; return values }
        values.forEach { $0.resume() }
    }
}

@MainActor
final class NativeFixtureFactory: PlaybackBackendFactory, @unchecked Sendable {
    nonisolated static let rootURL = URL(string: "https://native-fixture.invalid/master")!
    var backend: HLSAVPlayerPlaybackBackend?
    var eventSink: (@Sendable (PlaybackPipelineEvent) -> Void)?
    let resolverCapture = NativeFixtureResolverCapture()
    var resolver: URLSessionPlaybackSourceResolver? { resolverCapture.current }
    private let driver: NativeFixtureDriver
    private let inspector: NativeFixtureInspector
    private let probe: NativeFixtureProbe
    private let generated: Bool
    private let singleMedia: Bool
    private let metrics: PlaybackMetrics?
    let retry = NativeRetryRecorder()
    init(driver: NativeFixtureDriver, inspector: NativeFixtureInspector, probe: NativeFixtureProbe, generated: Bool, singleMedia: Bool, metrics: PlaybackMetrics?) {
        self.driver = driver; self.inspector = inspector; self.probe = probe; self.generated = generated; self.singleMedia = singleMedia; self.metrics = metrics
    }
    nonisolated func makeBackend(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity, tuning: PlaybackTuning,
        channelID: String, url: URL, eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws -> any PlaybackBackend {
        throw HLSSourceError.unboundOwner
    }
    func makeBackend(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity, tuning: PlaybackTuning,
        channelID: String, url: URL, sourceContext: PlaybackSourceContext?,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws -> any PlaybackBackend {
        let context = try XCTUnwrap(sourceContext)
        self.eventSink = eventSink
        let media = URL(string: "https://native-fixture.invalid/media")!
        let alternate = URL(string: "https://native-fixture.invalid/alternate")!
        let root = generated || singleMedia ? "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nsegment.ts\n" :
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nmedia\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nalternate\n"
        let transport = SourceTestTransport(responses: [url: .init(responseURL: url, data: Data(root.utf8)),
            media: .init(responseURL: media, data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nsegment.ts\n".utf8)),
            alternate: .init(responseURL: alternate, data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nsegment.ts\n".utf8))])
        var dependencies = HLSNativeSourceDependencies(context: context)
        dependencies.makeResolver = { [resolverCapture] in
            let resolver = URLSessionPlaybackSourceResolver(transport: transport)
            resolverCapture.record(resolver)
            return resolver
        }
        dependencies.probe = probe
        dependencies.makeInspector = { [inspector] _ in inspector }
        if generated {
            dependencies.capabilities = { [probe] _, _ in
                await probe.capabilitiesGate?.wait()
                return .init(videoProfiles: [.h264: [100]], compressedAudioCodecs: [.ac3],
                    compressedAudioAdmissionCandidates: [.init(codec: .ac3, profile: 8, sampleRate: 48_000,
                        channelCount: 6, channelMask: 0x3F, decoderConfiguration: Data(),
                        outputRouteIdentifier: "bounded-fixture-candidate", requiresAACCompatibilityRendition: false)], supportsGenerated: true)
            }
        } else {
            dependencies.capabilities = { [probe] _, _ in
                await probe.capabilitiesGate?.wait()
                return NativeFixtureProbe.capabilities
            }
        }
        let lease = try HomePodAVPlayerSession(identity: identity.sessionIdentity, driver: driver).claim(backend: identity)
        let slot = ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot()
        let backend = HLSAVPlayerPlaybackBackend(identity: identity,
            bundleBuilder: try SystemHLSOutputItemBundleBuilder(validating: url),
            presentationContext: AVPlayerPresentationContext(player: AVPlayer()), metrics: metrics,
            coordinatorFactory: { _ in throw HLSSourceError.unsupportedMedia }, replacementSlot: slot)
        backend.configureSourceRouting(dependencies: dependencies, sessionLease: lease,
            builderFactory: { [retry] _, owned in
                guard let owned else { throw HLSSourceError.unboundOwner }
                return NativeRetryBuilder(owned: owned, recorder: retry)
            }, eventSink: eventSink)
        self.backend = backend
        return backend
    }
}

final class NativeFixtureResolverCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: URLSessionPlaybackSourceResolver?
    var current: URLSessionPlaybackSourceResolver? { lock.withLock { value } }
    func record(_ resolver: URLSessionPlaybackSourceResolver) { lock.withLock { value = resolver } }
}

final class NativeFixtureProbe: HLSCompatibilityProbing, @unchecked Sendable {
    var audioOnly = false
    private let lock = NSLock()
    private var gateValue: NativeFixtureGate?
    private var capabilitiesGateValue: NativeFixtureGate?
    private var lastSourceValue: ResolvedPlaybackSource?
    var lastSource: ResolvedPlaybackSource? { lock.withLock { lastSourceValue } }
    private var generatedValue = false
    private var failUnsupportedValue = false, unknownScanValue = false, observedDiagnosticValue = false
    private weak var lastDiagnostic: HLSPreparationDiagnostics?
    var failUnsupported: Bool { get { lock.withLock { failUnsupportedValue } } set { lock.withLock { failUnsupportedValue = newValue } } }
    var unknownScan: Bool { get { lock.withLock { unknownScanValue } } set { lock.withLock { unknownScanValue = newValue } } }
    var observedDiagnostic: Bool { lock.withLock { observedDiagnosticValue } }
    var diagnosticAlive: Bool { lock.withLock { lastDiagnostic != nil } }
    var generated: Bool { get { lock.withLock { generatedValue } } set { lock.withLock { generatedValue = newValue } } }
    var gate: NativeFixtureGate? { get { lock.withLock { gateValue } } set { lock.withLock { gateValue = newValue } } }
    var capabilitiesGate: NativeFixtureGate? { get { lock.withLock { capabilitiesGateValue } } set { lock.withLock { capabilitiesGateValue = newValue } } }
    static func video(width: Int32 = 1_920, rate: MediaRational? = MediaRational(num: 25, den: 1),
        sequenceRate: MediaRational? = MediaRational(num: 25, den: 1), scan: HLSScanEvidence = .progressive) -> HLSVideoFacts {
        .init(codec: .h264, profile: 100, scan: scan, parameterSetsValidated: true,
            configurationFingerprint: Data([UInt8(width == 1_920 ? 1 : 2)]), width: width, height: width == 1_920 ? 1_080 : 720,
            chromaFormat: 1, bitDepth: 8, level: 40, parserProgressiveFrames: 2, compatibilityFlags: 0,
            tier: .main, frameRate: rate, explicitSequenceFrameRate: sequenceRate, videoRange: .sdr,
            colorPrimaries: .bt709, colorTransfer: .bt709, colorMatrix: .bt709, sampleEntry: "avc1")
    }
    static let audio = HLSSourceAudioFacts(codec: .aac, profile: 1, sampleRate: 48_000, channelCount: 2,
        channelMask: 3, decoderConfiguration: Data([0x11, 0x90]), priming: .notSignaledPreserveTimestamps,
        service: .independentMain, formatValidated: true)
    static var capabilities: HLSOutputCapabilities {
        .init(videoProfiles: [.h264: [100]], videoFormats: [.init(codec: .h264, profiles: [100], maximumLevel: 52,
            maximumWidth: 1_920, maximumHeight: 1_080, maximumFrameRate: MediaRational(num: 60, den: 1)!,
            bitDepths: [8], chromaFormats: [1], tiers: [.main], videoRanges: [.sdr])], nativeAudioCodecs: [.aac], supportsGenerated: true)
    }
    func inspect(_ source: ResolvedPlaybackSource) async throws -> HLSCompatibilityFacts {
        let diagnostic = HLSPreparationDiagnostics.current
        lock.withLock { lastSourceValue = source; lastDiagnostic = diagnostic; observedDiagnosticValue = observedDiagnosticValue || diagnostic != nil }
        await gate?.wait()
        if failUnsupported { throw HLSSourceError.unsupportedMedia }
        guard case let .hls(graph) = source.topology else { throw HLSSourceError.unsupportedMedia }
        let audio = generated ? HLSSourceAudioFacts(codec: .ac3, profile: 8, sampleRate: 48_000, channelCount: 6,
            channelMask: 0x3F, priming: .notSignaledPreserveTimestamps, service: .independentMain, formatValidated: true) : Self.audio
        let media = graph.orderedDocuments.filter { $0.kind == .media }.map {
            HLSMediaFacts(url: $0.responseURL, container: .mpegTS, video: audioOnly ? nil : Self.video(width: $0.responseURL.path == "/alternate" ? 1_280 : 1_920,
                scan: unknownScan ? .unknown : .progressive), audio: [audio], hasUnsupportedTracks: false)
        }
        return .init(source: source, media: media, complete: true, inspectedBytes: 188)
    }
}

@MainActor
final class NativeFixtureInspector: NativeHLSAssetInspecting {
    private let driver: NativeFixtureDriver
    var gate: NativeFixtureGate?
    var reads = 0, useAlternate = false, rejectFormat = false, missingExpectedAudio = false
    var audioOnly = false
    var failUnsupported = false, observedPreparationDiagnostic = false
    var preflightDiagnosticAlive: (() -> Bool)?
    var retainedPreflightDiagnosticAtEntry = false
    var duration: ExactMediaTime?
    init(driver: NativeFixtureDriver) { self.driver = driver }
    func snapshot(item: AVPlayerItemInstanceIdentity, source: HLSOwnedSourcePlan) async throws -> NativeHLSSelectionSnapshot {
        reads += 1
        observedPreparationDiagnostic = observedPreparationDiagnostic || HLSPreparationDiagnostics.current != nil
        retainedPreflightDiagnosticAtEntry = retainedPreflightDiagnosticAtEntry || preflightDiagnosticAlive?() == true
        if failUnsupported { throw HLSSourceError.unsupportedMedia }
        let physical = try XCTUnwrap(driver.physical), selection = driver.selectionRevision
        await gate?.wait()
        guard source.isCurrent, driver.currentItemIdentity == item, driver.physical === physical,
              driver.selectionRevision == selection else { throw AVPlayerItemCoordinatorFailure.selectionChanged }
        guard !rejectFormat, !missingExpectedAudio else { throw HLSSourceError.incompleteEvidence }
        return try .init(item: item, physicalItem: ObjectIdentifier(physical), audioSelection: ObjectIdentifier(driver.selectedAudio),
            video: audioOnly ? nil : NativeFixtureProbe.video(width: useAlternate ? 1_280 : 1_920), audio: NativeFixtureProbe.audio,
            audioConfigurationDigest: Data([1]), observedFrameRate: 25, sourceOwner: source,
            retention: HLSApplicationLifetimeCharge(bytes: 8 * 1_024), duration: duration)
    }
}

@MainActor
final class NativeFixtureDriver: AVPlayerDriving {
    var disconnectedFromSystemAudio = true
    var rate: Float = 0
    var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    var currentItemIdentity: AVPlayerItemInstanceIdentity?
    var physical: NSObject?
    var selectedAudio = NSObject()
    var readyGate: NativeFixtureGate?, prerollGate: NativeFixtureGate?, tracksGate: NativeFixtureGate?, connectionGate: NativeFixtureGate?
    var installs = 0, prerolls = 0, plays = 0, joins = 0, selectionRevision = 0
    var trackWaits = 0, seekNativeCalls = 0
    var omitPausedTime = false
    var naturalEndObservations = 0, explicitEndMutations = 0
    var failReady = false
    var lastPositiveInvocation: ControlTaskRegistry.BackendPositiveRateInvocation?
    var quantumUpdateRejections = 0, quantumUpdates = 0
    var terminalQuantumUpdateRejection = false
    var beforeQuantumUpdate: (() -> Void)?
    private var clock = ExactMediaTime(value: 0, timescale: 1)
    func advanceMedia(to time: ExactMediaTime) { clock = time }
    func install(url: URL, identity: AVPlayerItemInstanceIdentity) throws { throw HLSSourceError.unboundOwner }
    func install(url: URL, identity: AVPlayerItemInstanceIdentity, admission: AVPlayerInstallationMutation) throws {
        guard try admission({ currentItemIdentity = identity; physical = NSObject(); installs += 1 }) else { throw AVPlayerItemCoordinatorFailure.staleIdentity }
    }
    func setDisconnectedFromSystemAudio(_ disconnected: Bool, item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) {
        if !disconnected { await connectionGate?.wait() }
        guard item == currentItemIdentity else { throw .staleIdentity }
        disconnectedFromSystemAudio = disconnected
    }
    func waitUntilReady(item: AVPlayerItemInstanceIdentity) async throws -> AVPlayerItemInstanceIdentity {
        await readyGate?.wait()
        if failReady { throw HLSSourceError.network }
        return item
    }
    func primeMediaData(item: AVPlayerItemInstanceIdentity) async throws { prerolls += 1; await prerollGate?.wait() }
    func waitForNativeTracks(item: AVPlayerItemInstanceIdentity) async throws {
        trackWaits += 1
        await tracksGate?.wait()
        guard currentItemIdentity == item else { throw AVPlayerItemCoordinatorFailure.staleIdentity }
    }
    func joinNativeCallbackTails() async { joins += 1 }
    func seekNative(to time: ExactMediaTime, item: AVPlayerItemInstanceIdentity) async throws -> ExactMediaTime {
        seekNativeCalls += 1; clock = time; return time
    }
    func reservePausedResumeCallbacks(item: AVPlayerItemInstanceIdentity) throws {}
    func play(invocation: ControlTaskRegistry.BackendPositiveRateInvocation, item: AVPlayerItemInstanceIdentity) async throws {
        guard invocation.revalidateCurrentAuthority(), currentItemIdentity == item else { throw AVPlayerItemCoordinatorFailure.staleIdentity }
        lastPositiveInvocation = invocation
        rate = 1; timeControlStatus = .playing; plays += 1
    }
    func playbackClockObservation(item: AVPlayerItemInstanceIdentity) -> AVPlayerPlaybackClockObservation { item == currentItemIdentity ? .currentItem(clock) : .staleItem }
    func pausedTime(item: AVPlayerItemInstanceIdentity) -> ExactMediaTime? {
        omitPausedTime ? nil : (item == currentItemIdentity ? clock : nil)
    }
    func pausedItemObjectIdentity(item: AVPlayerItemInstanceIdentity) -> ObjectIdentifier? { item == currentItemIdentity ? physical.map(ObjectIdentifier.init) : nil }
    func cancelPendingPrerolls(item: AVPlayerItemInstanceIdentity) {}
    func pause(item: AVPlayerItemInstanceIdentity) { if currentItemIdentity == item { rate = 0; timeControlStatus = .paused } }
    func waitUntilPaused(item: AVPlayerItemInstanceIdentity) async throws {}
    func directState(item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) -> AVPlayerDirectState {
        guard currentItemIdentity == item else { throw .staleIdentity }
        return .init(item: item, rate: rate, timeControlStatus: timeControlStatus)
    }
    func replaceCurrentItemWithNil(item: AVPlayerItemInstanceIdentity) { if currentItemIdentity == item { currentItemIdentity = nil; physical = nil } }
    func removeObservers(item: AVPlayerItemInstanceIdentity) {}
    func constrainPlaybackEnd(to time: ExactMediaTime, item: AVPlayerItemInstanceIdentity) throws { explicitEndMutations += 1 }
    func observeNaturalPlaybackEnd(expected time: ExactMediaTime, presentationQuantum: NativeHLSFinalPresentationQuantum?, item: AVPlayerItemInstanceIdentity) throws {
        guard currentItemIdentity == item, time.value > 0 else { throw AVPlayerItemCoordinatorFailure.invalidTimeline }
        naturalEndObservations += 1
    }
    func updateNaturalPlaybackEndQuantum(_ quantum: NativeHLSFinalPresentationQuantum?, item: AVPlayerItemInstanceIdentity) throws {
        beforeQuantumUpdate?(); quantumUpdates += 1
        if quantumUpdateRejections > 0 {
            quantumUpdateRejections -= 1
            if terminalQuantumUpdateRejection { throw AVPlayerItemCoordinatorFailure.selectionChanged }
            throw NativeHLSQuantumRevisionSuperseded()
        }
    }
    func installNaturalEndTerminalHandler(item: AVPlayerItemInstanceIdentity, handler: @escaping @MainActor @Sendable (AVPlayerNaturalEndTerminalCapability, AVPlayerItemInstanceIdentity) -> Void) throws {}
    func consumeNaturalEndTerminal(_ capability: AVPlayerNaturalEndTerminalCapability, item: AVPlayerItemInstanceIdentity) -> AVPlayerNaturalEndTerminalResult? { nil }
    func installTimeControlStatusRelay(item: AVPlayerItemInstanceIdentity, activation: ActivationEpoch, handler: @escaping @MainActor @Sendable (AVPlayer.TimeControlStatus, AVPlayerItemInstanceIdentity, ActivationEpoch) -> Void) throws {}
    func installAccessLogURIObservation(item: AVPlayerItemInstanceIdentity, classify: @escaping @Sendable (URL) -> AccessLogURIClassification, handler: @escaping @MainActor @Sendable (AccessLogURIClassification, AVPlayerItemInstanceIdentity) -> Void) throws {}
    func preparationFenceReached(_ fence: AVPlayerPreparationFence, item: AVPlayerItemInstanceIdentity) {}
    func seek(to time: ExactMediaTime, item: AVPlayerItemInstanceIdentity, playhead: PreparedPlayheadIdentity) async throws -> AVPlayerSeekReceipt { throw HLSSourceError.unsupportedMedia }
    func waitForLoadedTimeRanges(item: AVPlayerItemInstanceIdentity, playhead: PreparedPlayheadIdentity, covering requested: ExactMediaInterval) async throws -> AVPlayerLoadedRangeReceipt { throw HLSSourceError.unsupportedMedia }
    func preroll(item: AVPlayerItemInstanceIdentity, playhead: PreparedPlayheadIdentity) async throws -> AVPlayerPrerollReceipt { throw HLSSourceError.unsupportedMedia }
}

final class NativeRetryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var decisionsValue: [HLSAudioDecision] = [], acceptedValue: [Bool] = []
    private var retiredValue = 0
    private var owner: HLSOwnedSourcePlan?
    private var gate: NativeFixtureGate?
    var decisions: [HLSAudioDecision] { lock.withLock { decisionsValue } }
    var accepted: [Bool] { lock.withLock { acceptedValue } }
    var retired: Int { lock.withLock { retiredValue } }
    var firstOwner: HLSOwnedSourcePlan? { lock.withLock { owner } }
    var retirementGate: NativeFixtureGate? { get { lock.withLock { gate } } set { lock.withLock { gate = newValue } } }
    func record(_ source: HLSOwnedSourcePlan) {
        lock.withLock { precondition(decisionsValue.count < 3); decisionsValue.append(source.plan.audio); if owner == nil { owner = source } }
    }
    func reject(_ source: HLSOwnedSourcePlan) {
        let accepted = source.requestCompatibleAudioGeneration()
        lock.withLock { precondition(acceptedValue.count < 3); acceptedValue.append(accepted) }
    }
    func retire() async -> Bool {
        await retirementGate?.wait()
        lock.withLock { retiredValue += 1 }
        return true
    }
}

struct NativeRetryBuilder: HLSOutputItemBundleBuilding {
    let owned: HLSOwnedSourcePlan
    let recorder: NativeRetryRecorder
    func makeBundle(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws -> HLSOutputItemBundle {
        recorder.record(owned)
        return HLSOutputItemBundle(startProducer: {
            recorder.reject(owned)
            throw HLSSourceError.unsupportedMedia
        }, retireProducer: { await recorder.retire() })
    }
}

// MARK: - Native HLS Master Smoke Support

enum NativeSmokeFailureReport {
    static func message(phase: String, managed: Bool, reason: String, context: String, detail: String, trace: String, runtime: String = "not-observed") -> String {
        "NATIVE_HLS_SMOKE_FAILURE phase=\(phase.prefix(48)) route=\(managed ? "managed" : "native") reason=\(reason.prefix(128)) " +
            "context={\(context.prefix(512))} detail={\(detail.prefix(1_024))} runtime={\(runtime.prefix(128))} trace={\(trace.suffix(1_536))}"
    }
}

@MainActor func nativeSmokeRuntimeSummary() -> String {
    // Read only after the original failure. No activation, UI mutation, route names or UIDs.
    #if os(iOS)
    let ui = "appState=\(UIApplication.shared.applicationState.rawValue) protected=\(UIApplication.shared.isProtectedDataAvailable) idleDisabled=\(UIApplication.shared.isIdleTimerDisabled)"
    #else
    let ui = "appState=not-ios"
    #endif
    let session = AVAudioSession.sharedInstance()
    return "\(ui) outputs=\(session.currentRoute.outputs.count) channels=\(session.outputNumberOfChannels) rate=\(session.sampleRate)"
}

enum NativeEOSSettlementOutcome: Equatable {
    case settled, positiveRate, playingControl, changedClock, earlyClock, fullFrameEarly, staleRevision, supersededInstall, cancelled, failedToEnd, progressPoll
}

enum NativeRefreshReturnMode: Equatable { case once, mixed, exhausted, bindingChanged, revoked }

@MainActor final class NativeQuantumReceiptHold {
    var receipt: NativeHLSFinalPresentationQuantum?
    var alias: NativeHLSFinalPresentationQuantum?
    weak var weakReceipt: NativeHLSFinalPresentationQuantum?
    weak var track: AVPlayerItemTrack?
    weak var asset: AVAssetTrack?
    var item: AVPlayerItemInstanceIdentity?
}

enum NativeRefreshReturnScope { @TaskLocal static var identity: UUID? = nil }

@MainActor final class NativeRefreshReturnControl {
    let identity = UUID()
    var calls = 0
}

func nativeEOSMainQueueTurn() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}

/// Test-only raw SDK reads; no production endpoint/authority injection.
final class NativeEOSObservationState: @unchecked Sendable {
    struct Observation: Sendable {
        let time: CMTime
        let rate: Float
        let control: AVPlayer.TimeControlStatus
    }
    private let lock = NSLock()
    private var value: Observation?
    private var reads = 0
    var readCount: Int { lock.withLock { reads } }
    func readTime() -> CMTime? { lock.withLock { reads += 1; return value?.time } }
    var observation: Observation? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

final class NativeEOSObservationPlayer: AVPlayer, @unchecked Sendable {
    nonisolated private let observations = NativeEOSObservationState()
    var observation: NativeEOSObservationState.Observation? {
        get { observations.observation }
        set { observations.observation = newValue }
    }
    var observationReadCount: Int { observations.readCount }
    override var rate: Float {
        get { observations.observation?.rate ?? super.rate }
        set { super.rate = newValue }
    }
    override var timeControlStatus: AVPlayer.TimeControlStatus {
        observations.observation?.control ?? super.timeControlStatus
    }
    nonisolated override func currentTime() -> CMTime {
        observations.readTime() ?? super.currentTime()
    }
    override func pause() { observations.observation = nil; super.pause() }
}

/// Models the existing bounded scheduler's delivery, not an additional timer.
final class NativeEOSManualDeadlineScheduler: AVPlayerWaitDeadlineScheduling, @unchecked Sendable {
    private struct Entry {
        let identity: UUID
        let delay: TimeInterval
        let callback: @Sendable () -> Void
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    var count: Int { lock.withLock { entries.count } }
    var nextIdentity: UUID? { lock.withLock { entries.first?.identity } }
    var nextDelay: TimeInterval? { lock.withLock { entries.first?.delay } }
    var nextCallback: (@Sendable () -> Void)? { lock.withLock { entries.first?.callback } }
    func schedule(after seconds: TimeInterval, handler: @escaping @Sendable () -> Void) -> UUID? {
        lock.withLock {
            guard entries.count < 4 else { return nil }
            let identity = UUID()
            entries.append(.init(identity: identity, delay: seconds, callback: handler))
            return identity
        }
    }
    func cancel(_ identity: UUID) { lock.withLock { entries.removeAll { $0.identity == identity } } }
    func fireNext() -> Bool {
        let callback = lock.withLock { entries.isEmpty ? nil : entries.removeFirst().callback }
        callback?()
        return callback != nil
    }
}

/// One bounded MainActor owner shared by the helper and its timeout Task.
/// Capturing this immutable reference avoids sharing mutable local capture boxes.
@MainActor
final class NativeEndpointControlState {
    var stage = "ready"
    private(set) var beforeCleanup: (status: Int, stage: String, interruptedBodies: Int)
    init(initialStatus: Int) { beforeCleanup = (initialStatus, "ready", 0) }
    func captureBeforeCleanup(status: Int, interruptedBodies: Int) {
        beforeCleanup = (status, stage, interruptedBodies)
    }
}

final class NativeEndpointControlSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: (String, Int)?
    private var closed = false
    private var endObserved = false
    private var failureFromSDK = false
    func didEnd() { lock.withLock { if !closed { endObserved = true } } }
    var endedNormally: Bool { lock.withLock { endObserved } }
    func fail(domain: String, code: Int, sdk: Bool = false) {
        lock.withLock { if !closed, failure == nil { failure = (String(domain.prefix(96)), code); failureFromSDK = sdk } }
    }
    var sdkFailed: Bool { lock.withLock { failureFromSDK } }
    var hasFailure: Bool { lock.withLock { failure != nil } }
    var snapshot: (String, Int)? { lock.withLock { failure } }
    func close() { lock.withLock { closed = true } }
}

extension PlaybackPresentation {
    var avPlayerForNativeSmoke: AVPlayer? {
        if case let .avPlayer(context) = self { return context.player }
        return nil
    }
}

final class NativeSmokeFactory: PlaybackBackendFactory, @unchecked Sendable {
    private let lock = NSLock()
    private weak var result: HLSAVPlayerPlaybackBackend?
    let trace: NativeSmokeTrace
    var backend: HLSAVPlayerPlaybackBackend? { lock.withLock { result } }
    private let factory: SystemPlaybackBackendFactory
    private let sourceDependencies: @Sendable (PlaybackSourceContext) -> HLSNativeSourceDependencies
    private let driver: SystemAVPlayerDriver?
    init(trace: NativeSmokeTrace, driver: SystemAVPlayerDriver? = nil, publicMIMEQueries: Bool = false) {
        self.trace = trace
        self.driver = driver
        let dependencies: @Sendable (PlaybackSourceContext) -> HLSNativeSourceDependencies = { context in
            var dependencies = HLSNativeSourceDependencies(context: context)
            dependencies.makeInspector = { driver in
                guard let system = driver as? SystemAVPlayerDriver else { throw HLSSourceError.incompleteEvidence }
                return NativeSmokeTracingInspector(driver: system, trace: trace)
            }
            dependencies.capabilities = { facts, route in
                if publicMIMEQueries {
                    return NativeHLSCapabilities.make(facts: facts, route: route,
                        evidence: .init(model: "AppleTV14,1", hardwareH264: true, hardwareHEVC: true,
                            hdrEligible: true, playable: { AVURLAsset.isPlayableExtendedMIMEType($0) }))
                }
                return .init(videoFormats: [.init(codec: .h264, profiles: [66, 77, 100], maximumLevel: 52,
                    maximumWidth: 1_920, maximumHeight: 1_080, maximumFrameRate: MediaRational(num: 60, den: 1)!,
                    bitDepths: [8], chromaFormats: [1], tiers: [.main], videoRanges: [.sdr])], nativeAudioCodecs: [.aac],
                    supportsWebVTT: true, supportsGenerated: false, supportsInBandClosedCaptions: true)
            }
            return dependencies
        }
        sourceDependencies = dependencies
        factory = SystemPlaybackBackendFactory(sourceDependencies: dependencies)
    }
    func makeBackend(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity, tuning: PlaybackTuning,
        channelID: String, url: URL, eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws -> any PlaybackBackend {
        throw HLSSourceError.unboundOwner
    }
    func makeBackend(kind: PlaybackBackendKind, identity: PlaybackBackendIdentity, tuning: PlaybackTuning,
        channelID: String, url: URL, sourceContext: PlaybackSourceContext?,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws -> any PlaybackBackend {
        let value: any PlaybackBackend
        if let driver {
            let context = try XCTUnwrap(sourceContext)
            let lease = try await MainActor.run {
                try HomePodAVPlayerSession(identity: identity.sessionIdentity, driver: driver,
                    presentation: AVPlayerPresentationContext(player: driver.player)).claim(backend: identity)
            }
            let backend = HLSAVPlayerPlaybackBackend(identity: identity,
                bundleBuilder: try SystemHLSOutputItemBundleBuilder(validating: url),
                presentationContext: await lease.presentation,
                coordinatorFactory: { _ in throw HLSSourceError.unsupportedMedia },
                replacementSlot: ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot())
            backend.configureSourceRouting(dependencies: sourceDependencies(context), sessionLease: lease,
                builderFactory: { _, _ in throw HLSSourceError.unsupportedMedia }, eventSink: eventSink)
            value = backend
        } else {
            value = try await factory.makeBackend(kind: kind, identity: identity, tuning: tuning, channelID: channelID,
                url: url, sourceContext: sourceContext, eventSink: eventSink)
        }
        lock.withLock { result = value as? HLSAVPlayerPlaybackBackend }
        return value
    }
}

/// A bounded test trace only. The forwarding inspector performs the unchanged
/// production inspection, without additional asynchronous reads or minted facts.
final class NativeSmokeTrace: @unchecked Sendable {
    typealias SnapshotReturnHook = @MainActor (NativeHLSSelectionSnapshot, HLSOwnedSourcePlan, SystemAVPlayerDriver) throws -> NativeHLSSelectionSnapshot
    private var snapshotReturnStorage: SnapshotReturnHook?
    @MainActor var snapshotReturn: SnapshotReturnHook? {
        get { snapshotReturnStorage }
        set { snapshotReturnStorage = newValue }
    }
    private let lock = NSLock()
    private var lines: [String] = []
    private var revision: UInt64?
    var selectedRevision: UInt64? { lock.withLock { revision } }
    func recordSelectedRevision(_ value: UInt64?) { lock.withLock { revision = value } }
    func record(_ value: String) {
        lock.withLock {
            if lines.count == 16 { lines.removeFirst() }
            lines.append(String(value.prefix(512)))
        }
    }
    var summary: String { lock.withLock { lines.joined(separator: "\n") } }
}

@MainActor
final class NativeSmokeTracingInspector: NativeHLSAssetInspecting {
    private let driver: SystemAVPlayerDriver
    private let base: SystemNativeHLSAssetInspector
    private let trace: NativeSmokeTrace
    init(driver: SystemAVPlayerDriver, trace: NativeSmokeTrace) {
        self.driver = driver; base = SystemNativeHLSAssetInspector(driver: driver); self.trace = trace
    }
    func snapshot(item: AVPlayerItemInstanceIdentity, source: HLSOwnedSourcePlan) async throws -> NativeHLSSelectionSnapshot {
        record("inspect-start", item: item)
        do {
            let result = try await base.snapshot(item: item, source: source)
            if let physical = driver.nativeCurrentItem(item),
               result.finalPresentationQuantum?.isCurrent(item: item, physical: physical) == true {
                trace.recordSelectedRevision(driver.nativeSelectionRevision.current)
            }
            let duration = result.duration.map { "\($0.value)/\($0.timescale)" } ?? "none"
            record("inspect-success video=\(result.video != nil) audio=\(result.audio != nil) selected-duration=\(duration)", item: item)
            return try trace.snapshotReturn?(result, source, driver) ?? result
        } catch {
            record("inspect-failure \(error)", item: item)
            throw error
        }
    }
    private func record(_ stage: String, item: AVPlayerItemInstanceIdentity) {
        guard let physical = driver.nativeCurrentItem(item) else { trace.record("\(stage) physical-item=nil"); return }
        let enabled = physical.tracks.filter(\.isEnabled)
        let error = physical.error.map { ($0 as NSError).domain + ":" + String(($0 as NSError).code) } ?? "none"
        func time(_ value: CMTime) -> String { "\(value.value)/\(value.timescale) epoch=\(value.epoch) flags=\(value.flags.rawValue)" }
        trace.record("\(stage) output=\(item.outputLifecycleEpoch.outputNonce) item=\(item.itemGeneration) status=\(physical.status.rawValue) error=\(error) " +
            "tracks=\(enabled.count) missing-assets=\(enabled.filter { $0.assetTrack == nil }.count) " +
            "size=\(physical.presentationSize) current=\(time(physical.currentTime())) " +
            "duration=\(time(physical.duration)) end=\(time(physical.forwardPlaybackEndTime))")
    }
}
