// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

@MainActor
final class NativeHLSAdapterLifecycleTests: XCTestCase {
    func testPendingNativeTracksBlockInspectionUntilOriginalPreparationContinues() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            let gate = fixture.hold(.tracks)
            fixture.play(observingMediaInformation: true)
            try await fixture.until { gate.entered && fixture.metadata.last??.plannedTransport == .native }
            XCTAssertEqual(fixture.driver.prerolls, 1)
            XCTAssertEqual(fixture.driver.trackWaits, 1)
            XCTAssertEqual(fixture.inspector.reads, 0)
            XCTAssertEqual(fixture.driver.plays, 0)
            XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.prepared ?? true)
            XCTAssertNil(fixture.metadata.last??.airPlayOutputMode)
            let item = fixture.driver.currentItemIdentity
            gate.release()
            try await fixture.until { fixture.isPlaying && fixture.metadata.last??.airPlayOutputMode == .passthrough }
            XCTAssertEqual(fixture.driver.currentItemIdentity, item)
            XCTAssertGreaterThan(fixture.inspector.reads, 0)
            XCTAssertEqual(fixture.driver.trackWaits, 1)
        }
    }

    func testPausedNativeTrackWaitKeepsPreparationAndFrozenOriginalBudget() async throws {
        let clock = ManualPlaybackClock(100)
        try await NativeAdapterFixture.withFixture(clock: clock) { fixture in
            let gate = fixture.hold(.tracks, respondsToCancellation: true)
            fixture.play(); try await fixture.until { gate.entered }
            let item = fixture.driver.currentItemIdentity
            let task = fixture.registry.outputResourceContextSnapshot()?.sourceTask
            await fixture.controller.setPaused(true)
            let paused = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.parentDeadline)
            let budget: PlaybackProgressBudgetTicket
            switch paused { case .coldStart(let value), .outputRecovery(let value): budget = value }
            XCTAssertNil(budget.runningSince)
            clock.advance(nanoseconds: 61_000_000_000)
            fixture.registry.executor.sync {}
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.sourceTask, task)
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.parentDeadline, paused)
            XCTAssertEqual(fixture.driver.currentItemIdentity, item)
            XCTAssertEqual(fixture.inspector.reads, 0)
            XCTAssertEqual(fixture.driver.plays, 0)
            XCTAssertFalse(gate.cancellationObserved)
            gate.release()
            try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.prepared == true }
            XCTAssertEqual(fixture.driver.plays, 0)
            await fixture.controller.setPaused(false)
            try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.currentItemIdentity, item)
            XCTAssertEqual(fixture.driver.trackWaits, 1)
        }
    }

    func testLiveStreamPauseResumeSkipsExactSeekAndSucceedsWithoutPausedCursor() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.inspector.duration = nil
            fixture.driver.omitPausedTime = true
            fixture.play()
            try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.plays, 1)

            await fixture.controller.setPaused(true)
            try await fixture.until { fixture.driver.rate == 0 && fixture.driver.disconnectedFromSystemAudio }

            await fixture.controller.setPaused(false)
            try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.plays, 2)
            XCTAssertEqual(fixture.driver.seekNativeCalls, 0)
        }
    }

    func testPendingNativeTracksExpireUnderOriginalStartupDeadline() async throws {
        let clock = ManualPlaybackClock(100)
        try await NativeAdapterFixture.withFixture(clock: clock) { fixture in
            let gate = fixture.hold(.tracks, respondsToCancellation: true)
            fixture.play(); try await fixture.until { gate.entered }
            let original = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.parentDeadline)
            let budget: PlaybackProgressBudgetTicket
            switch original { case .coldStart(let value), .outputRecovery(let value): budget = value }
            let remaining = try budget.remainingNanoseconds(at: clock.nowNanoseconds)
            XCTAssertGreaterThan(remaining, 0)
            clock.advance(nanoseconds: remaining - 1)
            fixture.registry.executor.sync {}
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.parentDeadline, original)
            XCTAssertEqual(fixture.inspector.reads, 0)
            clock.advance(nanoseconds: 1)
            try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
            await fixture.registry.joinOwnedTerminalCleanup()
            XCTAssertTrue(gate.cancellationObserved)
            XCTAssertEqual(fixture.driver.plays, 0)
            XCTAssertEqual(fixture.inspector.reads, 0)
            XCTAssertGreaterThan(fixture.driver.joins, 0)
            XCTAssertNil(fixture.driver.currentItemIdentity)
        }
    }

    func testNativeTrackAvailabilityCannotReplaceSelectedFormatProof() async throws {
        for missingAudio in [false, true] {
            try await NativeAdapterFixture.withFixture { fixture in
                let gate = fixture.hold(.tracks)
                fixture.inspector.rejectFormat = !missingAudio
                fixture.inspector.missingExpectedAudio = missingAudio
                fixture.play(); try await fixture.until { gate.entered }
                XCTAssertEqual(fixture.inspector.reads, 0)
                gate.release()
                try await fixture.until { fixture.failure != nil }
                XCTAssertEqual(fixture.driver.trackWaits, 1)
                XCTAssertEqual(fixture.inspector.reads, 1)
                XCTAssertEqual(fixture.driver.plays, 0)
                XCTAssertEqual(fixture.failure?.code, "playback.backend.prepare")
            }
        }
    }

    func testNativeAndProxyPublishConfirmedPassthroughForVideoAndAudioOnly() async throws {
        for managed in [false, true] {
            for audioOnly in [false, true] {
                try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
                    fixture.probe.audioOnly = audioOnly
                    fixture.inspector.audioOnly = audioOnly
                    fixture.play(observingMediaInformation: true, managed: managed)
                    try await fixture.until { fixture.isPlaying && fixture.metadata.last??.airPlayOutputMode == .passthrough }
                    let information = try XCTUnwrap(fixture.metadata.last ?? nil)
                    XCTAssertEqual(information.plannedTransport, managed ? .proxy : .native)
                    XCTAssertEqual(information.isAudioOnly, audioOnly)
                    XCTAssertFalse(information.isSourceProbe)
                    if audioOnly {
                        XCTAssertEqual(information.width, 0)
                        XCTAssertEqual(information.height, 0)
                        XCTAssertNil(information.scanMode)
                        XCTAssertNil(information.sourceFrameRate)
                        XCTAssertNil(information.outputFrameRate)
                    }
                    let backend = try XCTUnwrap(fixture.factory.backend)
                    let lifecycle = try XCTUnwrap(fixture.driver.currentItemIdentity?.outputLifecycleEpoch)
                    await fixture.controller.stop()
                    try await fixture.until { fixture.metadata.last != nil && fixture.metadata.last! == nil }
                    XCTAssertNil(backend.preparedMediaInformation(for: lifecycle))
                    await fixture.controller.refreshPreparedMediaInformation(for: lifecycle)
                    XCTAssertNil(fixture.metadata.last ?? nil)
                }
            }
        }
    }

    func testNativeOutputProjectionRejectsRetiredSourceGeneration() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
            fixture.play(observingMediaInformation: true)
            try await fixture.until { fixture.isPlaying && fixture.metadata.last??.airPlayOutputMode == .passthrough }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let lifecycle = try XCTUnwrap(fixture.driver.currentItemIdentity?.outputLifecycleEpoch)
            let owned = try XCTUnwrap(backend.ownedSourceForTesting)
            XCTAssertNotNil(backend.preparedMediaInformation(for: lifecycle))
            await owned.resolver.invalidate()
            XCTAssertNil(backend.preparedMediaInformation(for: lifecycle),
                "A selected item snapshot must not outlive its source resolution")
        }
    }

    func testSourceMetadataArrivesBeforeCapabilitiesAndIsReplacedByPreparedMetadata() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
            let gate = fixture.hold(.capabilities)
            fixture.play(observingMediaInformation: true)
            try await fixture.until { gate.entered && fixture.metadata.last??.isSourceProbe == true }
            let information = try XCTUnwrap(fixture.metadata.last ?? nil)
            XCTAssertEqual(information.width, 1_920)
            XCTAssertEqual(information.sourceFrameRate, MediaRational(num: 25, den: 1))
            XCTAssertNil(information.outputFrameRate)
            XCTAssertEqual(information.sourceCategory, .hlsMedia)
            XCTAssertNil(information.plannedTransport, "Capabilities and planning are still held")
            XCTAssertNil(information.airPlayOutputMode)
            XCTAssertFalse(information.isSmoothMotionEnhanced)
            XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.prepared == true)
            XCTAssertNil(fixture.registry.outputResourceContextSnapshot()?.interval)
            XCTAssertEqual(fixture.driver.installs, 0)
            XCTAssertEqual(fixture.driver.plays, 0)
            gate.release()
            try await fixture.until { fixture.isPlaying && fixture.metadata.last??.isSourceProbe == false }
            XCTAssertEqual(fixture.metadata.last??.width, 1_920)
            XCTAssertEqual(fixture.metadata.last??.outputFrameRate, 25)
            XCTAssertEqual(fixture.metadata.last??.sourceCategory, .hlsMedia)
            XCTAssertEqual(fixture.metadata.last??.plannedTransport, .native)
            XCTAssertEqual(fixture.metadata.last??.airPlayOutputMode, .passthrough)
        }
    }

    func testGeneratedSourceMetadataArrivesBeforeGraphConstructionAndClearsOnFailure() async throws {
        try await NativeAdapterFixture.withFixture(generated: true) { fixture in
            await fixture.observeMetadata()
            let graphRetirement = NativeFixtureGate()
            fixture.gates.append(graphRetirement)
            fixture.factory.retry.retirementGate = graphRetirement
            let gate = fixture.hold(.capabilities)
            fixture.play()
            try await fixture.until { gate.entered && fixture.metadata.last??.isSourceProbe == true }
            XCTAssertTrue(fixture.factory.retry.decisions.isEmpty)
            XCTAssertEqual(fixture.driver.installs, 0)
            XCTAssertNil(fixture.metadata.last??.outputFrameRate)
            XCTAssertNil(fixture.metadata.last??.airPlayOutputMode)
            gate.release()
            try await fixture.until { graphRetirement.entered && fixture.metadata.last??.plannedTransport == .generated }
            XCTAssertEqual(fixture.metadata.last??.sourceCategory, .hlsMedia)
            XCTAssertTrue(fixture.metadata.last??.isSourceProbe == true)
            XCTAssertNil(fixture.metadata.last??.outputFrameRate)
            XCTAssertNil(fixture.metadata.last??.airPlayOutputMode)
            XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.prepared == true)
            graphRetirement.release()
            try await fixture.until { fixture.failure != nil && fixture.metadata.last != nil && fixture.metadata.last! == nil }
        }
    }

    func testMasterProbeDoesNotPublishAnArbitraryVariantBeforeSelection() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            await fixture.observeMetadata()
            let gate = fixture.hold(.capabilities)
            fixture.play(); try await fixture.until { gate.entered }
            try await fixture.until { fixture.metadata.last??.sourceCategory == .hlsMaster }
            XCTAssertEqual(fixture.metadata.last??.width, 0)
            XCTAssertNil(fixture.metadata.last??.sourceFrameRate)
            XCTAssertNil(fixture.metadata.last??.plannedTransport)
            gate.release()
            try await fixture.until { fixture.isPlaying && fixture.metadata.last??.width == 1_920 }
            XCTAssertFalse(fixture.metadata.last??.isSourceProbe == true)
            XCTAssertEqual(fixture.metadata.last??.sourceCategory, .hlsMaster)
            XCTAssertEqual(fixture.metadata.last??.plannedTransport, .native)
            XCTAssertEqual(fixture.metadata.last??.airPlayOutputMode, .passthrough)
        }
    }

    func testPlannedPathArrivesBeforeReadyAndIsPresentInExistingMetricsExport() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true, metrics: PlaybackMetrics(channelID: "route-fixture")) { fixture in
            await fixture.observeMetadata()
            let ready = fixture.hold(.ready)
            fixture.play()
            try await fixture.until { ready.entered && fixture.metadata.last??.plannedTransport == .native }
            XCTAssertEqual(fixture.metadata.last??.sourceCategory, .hlsMedia)
            XCTAssertTrue(fixture.metadata.last??.isSourceProbe == true)
            XCTAssertNil(fixture.metadata.last??.outputFrameRate)
            XCTAssertNil(fixture.metadata.last??.airPlayOutputMode)
            XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.prepared == true)
            XCTAssertEqual(fixture.driver.plays, 0)
            ready.release()
            try await fixture.until { fixture.isPlaying }
            let snapshot = try XCTUnwrap(fixture.factory.backend?.metricsSnapshot(window: .seconds(1)))
            let data = try JSONEncoder().encode(snapshot)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let summary = try XCTUnwrap(object["decoderSessionSummary"] as? String)
            XCTAssertTrue(summary.contains("source=hls-media,transport=native"))
            XCTAssertFalse(summary.contains("native-fixture.invalid"))
        }
    }

    func testLateSourceProbeCannotRepublishAfterStop() async throws {
        for phase in [NativeAdapterFixture.Phase.probe, .capabilities] {
            try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
                await fixture.observeMetadata()
                let gate = fixture.hold(phase)
                fixture.play(); try await fixture.until { gate.entered }
                if phase == .capabilities {
                    try await fixture.until { fixture.metadata.last??.isSourceProbe == true }
                }
                fixture.spawn { await fixture.controller.stop() }
                try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.teardownRequested == true }
                gate.release()
                try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
                var current = await fixture.controller.playbackMediaInformation().makeAsyncIterator()
                let latest = await current.next()
                XCTAssertNil(try XCTUnwrap(latest))
                XCTAssertEqual(fixture.driver.plays, 0)
                if phase == .probe { XCTAssertFalse(fixture.metadata.contains { $0 != nil }) }
            }
        }
    }

    func testQueuedProbeNotificationCannotOverwriteReplacementMetadata() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
            let gate = fixture.hold(.capabilities)
            fixture.play(); try await fixture.until { gate.entered }
            let invocation = try fixture.prepareInvocation()
            let source = try XCTUnwrap(fixture.probe.lastSource)
            fixture.play()
            try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.teardownRequested == true }
            gate.release()
            try await fixture.until { fixture.isPlaying }
            let late = PlaybackMediaInformation(sourceWidth: 640, sourceHeight: 360,
                scanMode: .progressive, sourceFrameRate: MediaRational(num: 24, den: 1))
            // Invoke the receiver directly to cover the check after its actor hop.
            await fixture.controller.updateProbedSourceMediaInformation(late, source: source, invocation: invocation)
            var stream = await fixture.controller.playbackMediaInformation().makeAsyncIterator()
            let value = await stream.next()
            let current = try XCTUnwrap(try XCTUnwrap(value))
            XCTAssertEqual(current.width, 1_920)
            XCTAssertFalse(current.isSourceProbe)
        }
    }

    func testQueuedProbeNotificationRevalidatesSourceAfterActorHop() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
            let gate = fixture.hold(.capabilities)
            fixture.play(); try await fixture.until { gate.entered }
            let invocation = try fixture.prepareInvocation()
            let source = try XCTUnwrap(fixture.probe.lastSource)
            let resolver = try XCTUnwrap(fixture.factory.resolver)
            await resolver.invalidate()
            XCTAssertTrue(invocation.revalidateCurrentPreparation(), "Keep the Registry scope current to isolate source retirement")
            let late = PlaybackMediaInformation(sourceWidth: 640, sourceHeight: 360,
                scanMode: .progressive, sourceFrameRate: MediaRational(num: 24, den: 1))
            await fixture.controller.updateProbedSourceMediaInformation(late, source: source, invocation: invocation)
            var stream = await fixture.controller.playbackMediaInformation().makeAsyncIterator()
            let value = await stream.next()
            XCTAssertEqual(try XCTUnwrap(try XCTUnwrap(value)).width, 1_920)
            gate.release()
            try await fixture.until { fixture.failure != nil }
        }
    }

    func testRealNativeReadyCancellationReopensDriverAdmissionForDifferentChannel() async throws {
        let playlist = Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nsegment.ts\n".utf8)
        let origin = try NativeHLSHTTPFixture(resources: ["/blocked.m3u8": .init(
            data: playlist, contentType: "application/vnd.apple.mpegurl", withholdResponse: true)])
        let url = origin.url("blocked.m3u8")
        // Preflight facts are controlled so the test reaches native readiness.
        // Player creation, KVO cancellation, disconnect, removal and SDK joins
        // are all real; the origin never provides synthetic ready media.
        let probe = NativeFixtureProbe()
        let factory = NativeSystemCancellationFactory(factory: SystemPlaybackBackendFactory(
            sourceDependencies: { context in
                var dependencies = HLSNativeSourceDependencies(context: context)
                dependencies.makeResolver = {
                    URLSessionPlaybackSourceResolver(transport: SourceTestTransport(responses: [
                        url: .init(responseURL: url, data: playlist)]))
                }
                dependencies.probe = probe
                dependencies.capabilities = { _, _ in NativeFixtureProbe.capabilities }
                return dependencies
            }))
        let clock = ManualPlaybackClock(1_000_000_000)
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator(), clock: clock)
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress,
            notificationCenter: NotificationCenter())
        let owner = try PlaybackAudioSessionOwner(registry: registry,
            sdk: FakeAudioSessionSDK(initialPorts: .airPlay), monitor: monitor)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: PlaybackAudioRouteService(registry: registry, owner: owner), backendFactory: factory)
        func wait(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !predicate(), ContinuousClock.now < deadline {
                if case .pending(let pending) = registry.outputRouteObservationSnapshot(),
                   let observation = pending.ticket, let stability = try registry.armOutputRouteStability(observation: observation) {
                    clock.set(max(clock.nowNanoseconds, stability.deadlineInstant))
                }
                await Task.yield()
            }
            guard predicate() else { throw HLSSourceError.deadline }
        }
        var previousBackend: PlaybackBackendIdentity?
        var failure: (any Error)?
        for channel in ["first-held-native-channel", "different-held-native-channel"] {
            let requestsBeforePlay = origin.requestCount
            let request = PlaybackRequest(sourceProfileID: UUID(), channelID: channel, streamURL: url, title: channel)
            let play = Task { await controller.play(request) }
            do {
                try await wait {
                    guard let driver = factory.backend?.nativeSystemDriverForTesting,
                          let item = driver.currentItemIdentity else { return false }
                    return origin.requestCount > requestsBeforePlay && driver.activeWaiterCount == 1
                        && driver.nativeCurrentItem(item)?.status == .unknown
                }
                let identity = try XCTUnwrap(factory.backend?.identity)
                XCTAssertNotEqual(identity, previousBackend)
                previousBackend = identity
                let originalDriver = NativeSystemDriverWeakObservation(factory.backend?.nativeSystemDriverForTesting)
                let stopped = NativeTimingWakeCounter()
                let stop = Task { await controller.stop(); stopped.record() }
                do { try await wait { stopped.count == 1 } }
                catch {
                    XCTFail("Actual controller Stop did not cancel the real AVPlayer readiness wait: \(error)")
                    // Bound failed RED cleanup only after the Stop assertion.
                    if let prepare = registry.outputResourceContextSnapshot()?.sourceTask {
                        _ = registry.requestCancel(prepare)
                    }
                    failure = error
                }
                await play.value
                await stop.value
                await registry.joinOwnedTerminalCleanup()
                XCTAssertNil(registry.outputResourceContextSnapshot())
                XCTAssertNil(factory.backend)
                XCTAssertNil(originalDriver.value, "The original physical driver and SDK aliases must release")
                if failure != nil { break }
            } catch {
                failure = error
                if let prepare = registry.outputResourceContextSnapshot()?.sourceTask { _ = registry.requestCancel(prepare) }
                await controller.stop()
                await play.value
                break
            }
        }
        await controller.stop()
        await registry.joinOwnedTerminalCleanup()
        await origin.close()
        if let failure { throw failure }
        XCTAssertGreaterThanOrEqual(origin.requestCount, 2,
            "Both different-channel backends must admit a real player request")
    }

    func testUnsupportedProbeRetainsSourceStageAndOriginalFailureFamily() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.probe.failUnsupported = true
            fixture.play(); try await fixture.until { fixture.failure != nil }
            let failure = try XCTUnwrap(fixture.failure)
            XCTAssertEqual(failure.code, "playback.backend.prepare")
            XCTAssertEqual(failure.diagnosticCode, "playback.backend.prepare.VPlayerPlayback.HLSSourceError")
            XCTAssertEqual(failure.retryDisposition, .retrySameRequest)
            XCTAssertTrue(failure.userMessage.contains("phase=probe reason=none source=hls-master"))
            XCTAssertFalse(failure.userMessage.contains("native-fixture"))
            XCTAssertEqual(fixture.driver.installs, 0)
            XCTAssertTrue(fixture.probe.observedDiagnostic)
            try await fixture.until { !fixture.probe.diagnosticAlive }
        }
    }

    func testSingleMediaUnknownScanFailsAtPlannerWithoutBorrowingNativeOrGeneratedEvidence() async throws {
        try await NativeAdapterFixture.withFixture(generated: true) { fixture in
            fixture.probe.unknownScan = true
            fixture.play(); try await fixture.until { fixture.failure != nil }
            let failure = try XCTUnwrap(fixture.failure)
            XCTAssertTrue(failure.userMessage.contains("phase=planner reason=none source=hls-media"))
            XCTAssertTrue(failure.userMessage.contains("scan=unknown"))
            XCTAssertEqual(fixture.driver.installs, 0)
            XCTAssertTrue(fixture.factory.retry.decisions.isEmpty)
        }
    }

    func testMasterPlannerRejectionStillRequiresExplicitServiceSelection() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.probe.unknownScan = true
            fixture.play(); try await fixture.until { fixture.failure != nil }
            let failure = try XCTUnwrap(fixture.failure)
            XCTAssertEqual(failure.diagnosticCode, "playback.backend.prepare.VPlayerPlayback.HLSSelectedServiceRequired")
            XCTAssertFalse(failure.userMessage.contains("phase="))
            XCTAssertEqual(fixture.driver.installs, 0)
        }
    }

    func testNativeRejectionUsesCoarseStageWithoutInheritingPreflightScope() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.inspector.failUnsupported = true
            fixture.play(); try await fixture.until { fixture.failure != nil }
            XCTAssertTrue(try XCTUnwrap(fixture.failure).userMessage.contains("phase=native-prepare"))
            XCTAssertEqual(fixture.driver.installs, 1)
            XCTAssertFalse(fixture.inspector.observedPreparationDiagnostic)
            XCTAssertFalse(fixture.inspector.retainedPreflightDiagnosticAtEntry)
            try await fixture.until { !fixture.probe.diagnosticAlive }
        }
    }

    func testSuccessfulNativePreparationReleasesScalarRecordBeforePlaybackObservers() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            XCTAssertTrue(fixture.probe.observedDiagnostic)
            XCTAssertFalse(fixture.inspector.observedPreparationDiagnostic)
            XCTAssertFalse(fixture.inspector.retainedPreflightDiagnosticAtEntry)
            try await fixture.until { !fixture.probe.diagnosticAlive }
            XCTAssertNil(fixture.failure)
        }
    }

    func testQuantumBindingMaskRequiresBothPresenceAndEveryOriginalField() {
        XCTAssertTrue(NativeHLSFinalPresentationQuantum.compareBindings(prior: nil, current: nil).matches)
        for presence in [UInt8(1), UInt8(2)] {
            XCTAssertFalse(NativeHLSQuantumBindingComparison(presence: presence, equalFields: 0).matches)
        }
        XCTAssertTrue(NativeHLSQuantumBindingComparison(presence: 3, equalFields: 0x1FF).matches)
        for bit in 0..<9 {
            let fields = NativeHLSQuantumBindingComparison.allFields ^ (UInt16(1) << bit)
            XCTAssertFalse(NativeHLSQuantumBindingComparison(presence: 3, equalFields: fields).matches,
                "Every original identity/source/format/timing comparison must remain mandatory")
        }
    }

    func testPrivateEOSIngressRevokesBeforeRefreshAndRejectsStaleEndpointTokens() throws {
        let fence = NativeHLSSelectionRevision(), counter = NativeTimingWakeCounter()
        let owner = NSObject(), replacement = NSObject(), first = UUID(), second = UUID()
        fence.installEndRefresh(owner: ObjectIdentifier(owner)) { counter.record() }
        fence.installEndpoint(token: first)
        let initial = try XCTUnwrap(fence.current)
        fence.receiveNativeEnd(token: second)
        XCTAssertTrue(fence.matches(initial)); XCTAssertEqual(counter.count, 0)
        fence.receiveNativeEnd(token: first)
        XCTAssertFalse(fence.matches(initial)); XCTAssertEqual(counter.count, 1)
        fence.installEndpoint(token: second)
        let successor = try XCTUnwrap(fence.current)
        fence.receiveNativeEnd(token: first)
        XCTAssertTrue(fence.matches(successor)); XCTAssertEqual(counter.count, 1)
        fence.installEndRefresh(owner: ObjectIdentifier(replacement)) { counter.record() }
        fence.clearEndRefresh(owner: ObjectIdentifier(owner))
        fence.receiveNativeEnd(token: second)
        XCTAssertEqual(counter.count, 2, "Retiring an old observer cannot clear the successor wake")
        fence.clearEndRefresh(owner: ObjectIdentifier(replacement))
        let beforeMissingRefresh = try XCTUnwrap(fence.current)
        fence.receiveNativeEnd(token: second)
        XCTAssertFalse(fence.matches(beforeMissingRefresh), "Missing refresh never keeps a pre-EOS receipt current")
        XCTAssertEqual(counter.count, 2)
        fence.clearEndpoint(token: second)
        let retired = try XCTUnwrap(fence.current)
        fence.receiveNativeEnd(token: second)
        XCTAssertTrue(fence.matches(retired))
    }

    func testSelectionRevisionInvalidatesSameObjectTimingBeforeAsyncRefresh() throws {
        let fence = NativeHLSSelectionRevision()
        let original = try XCTUnwrap(fence.current)
        XCTAssertTrue(fence.matches(original))
        fence.invalidate(reason: .accessLog)
        XCTAssertFalse(fence.matches(original), "Object identity alone cannot keep old timing evidence current")
        let renewed = try XCTUnwrap(fence.current)
        XCTAssertNotEqual(renewed, original)
        XCTAssertTrue(fence.matches(renewed))
        let captured = try XCTUnwrap(fence.mismatch(original))
        XCTAssertEqual(captured.expected, original)
        XCTAssertEqual(captured.current, renewed)
        XCTAssertEqual(captured.reason, .accessLog)
        XCTAssertFalse(captured.exhausted)
        fence.invalidate(reason: .tracks)
        XCTAssertFalse(fence.matches(renewed))
        XCTAssertEqual(try XCTUnwrap(fence.mismatch(renewed)).reason, .tracks)
        XCTAssertEqual(captured.reason, .accessLog, "A later event cannot rewrite the failed read's scalar snapshot")
    }

    func testQuantumRequiresSDKMinimumAndAllAdmittedVideoPeriodsToAgree() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let source = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting?.owned)
            let video = try XCTUnwrap(source.facts.media.first?.video)
            let minimum = CMTime(value: 1, timescale: 25)
            XCTAssertEqual(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: minimum,
                video: video, expected: source.facts), ExactMediaTime(value: 1, timescale: 25))
            for value in [CMTime.invalid, .indefinite, .zero, CMTime(value: 1, timescale: 30),
                          CMTime(value: 1, timescale: 25, flags: .valid, epoch: 1)] {
                XCTAssertNil(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: value,
                    video: video, expected: source.facts))
            }
            for rate in [MediaRational(num: 30, den: 1), nil] {
                let alternate = HLSMediaFacts(url: source.facts.media[0].url, container: .mpegTS,
                    video: NativeFixtureProbe.video(rate: rate), audio: [], hasUnsupportedTracks: false)
                let mixed = HLSCompatibilityFacts(source: source.source, media: source.facts.media + [alternate], complete: true, inspectedBytes: 188)
                XCTAssertNil(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: minimum,
                    video: video, expected: mixed))
            }
        }
    }

    func testUnknownSDKMinimumRequiresSelectedFixedTimingAcrossDistinctVariants() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let source = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting?.owned)
            let video = try XCTUnwrap(source.facts.media.first?.video)
            let fixed = try XCTUnwrap(video.frameRate)
            for unknown in [nil, CMTime.invalid] as [CMTime?] {
                XCTAssertEqual(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: unknown,
                    selectedFixedFrameRate: fixed, video: video, expected: source.facts), ExactMediaTime(value: 1, timescale: 25))
                XCTAssertNil(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: unknown,
                    video: video, expected: source.facts), "Nominal/source average alone cannot grant a quantum")
            }
            for contradictory in [CMTime.zero, .indefinite, CMTime(value: -1, timescale: 25), CMTime(value: 0, timescale: 0, flags: [], epoch: 1),
                                  CMTime(value: 1, timescale: 30), CMTime(value: 1, timescale: 25, flags: .valid, epoch: 1)] {
                XCTAssertNil(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: contradictory,
                    selectedFixedFrameRate: fixed, video: video, expected: source.facts))
            }
            XCTAssertNil(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: .invalid,
                selectedFixedFrameRate: MediaRational(num: 30, den: 1), video: video, expected: source.facts))
            let differentConfiguration = HLSMediaFacts(url: source.facts.media[0].url, container: .mpegTS,
                video: NativeFixtureProbe.video(width: 1_280, rate: fixed), audio: [], hasUnsupportedTracks: false)
            let mixed = HLSCompatibilityFacts(source: source.source, media: source.facts.media + [differentConfiguration],
                complete: true, inspectedBytes: 188)
            XCTAssertEqual(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: .invalid,
                selectedFixedFrameRate: fixed, video: video, expected: mixed), ExactMediaTime(value: 1, timescale: 25),
                "Ordinary different-resolution ABR may share explicit fixed timing")
            for sequenceRate in [nil, MediaRational(num: 30, den: 1)] as [MediaRational?] {
                let missingOrContradictory = HLSMediaFacts(url: source.facts.media[0].url, container: .mpegTS,
                    video: NativeFixtureProbe.video(width: 1_280, rate: fixed, sequenceRate: sequenceRate),
                    audio: [], hasUnsupportedTracks: false)
                let unsupported = HLSCompatibilityFacts(source: source.source, media: source.facts.media + [missingOrContradictory],
                    complete: true, inspectedBytes: 188)
                XCTAssertNil(SystemNativeHLSAssetInspector.validatedPresentationQuantum(minimumFrameDuration: .invalid,
                    selectedFixedFrameRate: fixed, video: video, expected: unsupported))
                XCTAssertNotEqual(unsupported.formatFingerprint, mixed.formatFingerprint,
                    "Timing provenance participates in source authority identity")
            }
        }
    }

    func testNativeFinalQuantumAcceptsObservedClocksAndRejectsPrematureOrMissingEvidence() throws {
        let end = ExactMediaTime(value: 80, timescale: 1)
        let quantum = ExactMediaTime(value: 1, timescale: 30)
        let first = try end.subtracting(quantum)
        // One real source timebase tick keeps the 1/30 boundary exact within
        // CMTime's Int32 timescale; a nanosecond offset needs scale3,000,000,000.
        let tick = ExactMediaTime(value: 1, timescale: 90_000)
        for time in [end, try first.adding(tick), ExactMediaTime(value: 79_996_292_617, timescale: 1_000_000_000),
                     ExactMediaTime(value: 79_991_747_177, timescale: 1_000_000_000)] {
            XCTAssertTrue(AVPlayerPlaybackEndBoundary.natural.containsFinalClock(time, expected: end, quantum: quantum))
        }
        for time in [first, try first.subtracting(tick), ExactMediaTime(value: 1, timescale: 1)] {
            XCTAssertFalse(AVPlayerPlaybackEndBoundary.natural.containsFinalClock(time, expected: end, quantum: quantum))
        }
        XCTAssertFalse(AVPlayerPlaybackEndBoundary.natural.containsFinalClock(try end.subtracting(tick), expected: end, quantum: nil))
        XCTAssertFalse(AVPlayerPlaybackEndBoundary.natural.containsFinalClock(end, expected: end, quantum: .init(value: 0, timescale: 1)))
        XCTAssertFalse(AVPlayerPlaybackEndBoundary.constrained.containsFinalClock(try end.subtracting(tick), expected: end, quantum: quantum))
        XCTAssertTrue(AVPlayerPlaybackEndBoundary.constrained.containsFinalClock(end, expected: end, quantum: nil))
    }

    func testNativeFinalQuantumPreservesAtOrAfterEndpointClocks() throws {
        let end = ExactMediaTime(value: 80, timescale: 1)
        let quantum = ExactMediaTime(value: 1, timescale: 30)
        // The second value is the exact stable clock from the native tvOS
        // managed-route failure. It is an observation, not a new tolerance.
        for time in [end, ExactMediaTime(value: 20_000_395_041, timescale: 250_000_000),
                     try end.adding(.init(value: 1, timescale: 90_000)), try end.adding(quantum)] {
            XCTAssertTrue(AVPlayerPlaybackEndBoundary.natural.containsFinalClock(time, expected: end, quantum: nil))
            XCTAssertTrue(AVPlayerPlaybackEndBoundary.natural.containsFinalClock(time, expected: end, quantum: quantum),
                "Validated final-frame evidence must preserve the existing at-or-after-end clock rule")
            XCTAssertTrue(AVPlayerPlaybackEndBoundary.constrained.containsFinalClock(time, expected: end, quantum: quantum))
        }
    }

    func testNativeFinalQuantumRejectsMalformedPeriodsAtAndAfterEndpoint() throws {
        let end = ExactMediaTime(value: 80, timescale: 1)
        let invalid = [ExactMediaTime(value: 0, timescale: 1), .init(value: -1, timescale: 30),
                       end, try end.adding(.init(value: 1, timescale: 30))]
        for time in [end, ExactMediaTime(value: 20_000_395_041, timescale: 250_000_000),
                     try end.adding(.init(value: 1, timescale: 30))] {
            for quantum in invalid {
                XCTAssertFalse(AVPlayerPlaybackEndBoundary.natural.containsFinalClock(time, expected: end, quantum: quantum),
                    "Reaching the endpoint cannot bypass validation of present timing evidence")
            }
        }
    }

    func testLiveSourceAcquiresNaturalEndpointAfterLaterEndList() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.naturalEndObservations, 0)
            let coordinator = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting)
            fixture.inspector.duration = ExactMediaTime(value: 80, timescale: 1)
            await coordinator.observeSelectedFormatChangeForTesting()
            XCTAssertEqual(fixture.driver.naturalEndObservations, 1)
            XCTAssertEqual(fixture.driver.explicitEndMutations, 0)
            await coordinator.observeSelectedFormatChangeForTesting()
            XCTAssertEqual(fixture.driver.naturalEndObservations, 1, "后续元数据读取只更新同一终点观察")
            XCTAssertNil(fixture.failure)
        }
    }

    func testNormalSourceBoundariesDoNotConsumeStallRecoveryBudget() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            for index in 0..<4 {
                let coordinator = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting)
                let invocation = try XCTUnwrap(fixture.driver.lastPositiveInvocation)
                XCTAssertTrue(invocation.completeObservedMediaProgress())
                XCTAssertTrue(coordinator.owned.requestNewGeneration())
                try await fixture.until { fixture.isPlaying && fixture.driver.plays == index + 2 }
            }
            XCTAssertNil(fixture.failure)
        }
    }

    func testSourceBoundaryWhilePausedWaitsForResumeWithoutFailure() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
            fixture.play(managed: true); try await fixture.until { fixture.isPlaying }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let owned = try XCTUnwrap(backend.ownedSourceForTesting)
            let invocation = try fixture.prepareInvocation()
            await fixture.controller.setPaused(true)
            for _ in 0..<4 {
                await backend.sourceTransportFailedForTesting(.sourceGenerationChanged, source: owned, invocation: invocation)
            }
            XCTAssertNil(fixture.failure, "暂停时的节目分界不能被升级为播放失败")
            XCTAssertEqual(fixture.driver.rate, 0)
            let installs = fixture.driver.installs
            let plays = fixture.driver.plays
            await fixture.controller.setPaused(false)
            try await fixture.until { fixture.isPlaying && fixture.driver.installs > installs }
            XCTAssertEqual(fixture.driver.installs, installs + 1, "重复分界只触发一次换代")
            XCTAssertEqual(fixture.driver.plays, plays + 1, "恢复不得先播放旧 item")
            await fixture.controller.setPaused(true)
            await backend.sourceTransportFailedForTesting(.sourceGenerationChanged, source: owned, invocation: invocation)
            await fixture.controller.setPaused(false)
            try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.installs, installs + 1, "旧生命周期的通知不得污染后继暂停")
            XCTAssertNil(fixture.failure)
        }
    }

    func testSourceBoundaryDuringPreparationReplacesBeforeFirstPlay() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
            let gate = fixture.hold(.format)
            fixture.play(managed: true)
            try await fixture.until { gate.entered }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let owned = try XCTUnwrap(backend.ownedSourceForTesting)
            await backend.sourceTransportFailedForTesting(.sourceGenerationChanged, source: owned,
                                                          invocation: try fixture.prepareInvocation())
            XCTAssertEqual(fixture.driver.plays, 0)
            gate.release()
            try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.installs, 2)
            XCTAssertEqual(fixture.driver.plays, 1)
            XCTAssertNil(fixture.failure)
        }
    }

    func testPendingPausedSourceBoundaryDoesNotRestartAfterStop() async throws {
        try await NativeAdapterFixture.withFixture(singleMedia: true) { fixture in
            fixture.play(managed: true); try await fixture.until { fixture.isPlaying }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let owned = try XCTUnwrap(backend.ownedSourceForTesting)
            let invocation = try fixture.prepareInvocation()
            await fixture.controller.setPaused(true)
            await backend.sourceTransportFailedForTesting(.sourceGenerationChanged, source: owned, invocation: invocation)
            await fixture.controller.stop()
            await backend.sourceTransportFailedForTesting(.sourceGenerationChanged, source: owned, invocation: invocation)
            XCTAssertEqual(fixture.driver.installs, 1)
            XCTAssertEqual(fixture.driver.plays, 1)
            XCTAssertNil(fixture.driver.currentItemIdentity)
            XCTAssertNil(fixture.registry.outputResourceContextSnapshot())
        }
    }

    func testForwardDiscontinuityRequestsFreshProbeButCannotRewriteOldSegments() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let owned = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting?.owned)
            guard case let .hls(graph) = owned.source.topology else { return XCTFail("缺少 HLS 图") }
            let original = try XCTUnwrap(graph.documents.values.first { $0.kind == .media })
            let suffix = "#EXT-X-DISCONTINUITY\n#EXTINF:2,\nnext.ts\n"
            let forwardGraph = try HLSManifestGraph.parse(data: original.rawData + Data(suffix.utf8), responseURL: original.responseURL)
            let forward = try XCTUnwrap(forwardGraph.document(for: original.responseURL))
            XCTAssertThrowsError(try owned.validateManifest(forward, original: original)) {
                XCTAssertEqual($0 as? HLSSourceError, .sourceGenerationChanged)
            }
            let rewritten = String(decoding: original.rawData, as: UTF8.self)
                .replacingOccurrences(of: "#EXTINF:2,", with: "#EXT-X-DISCONTINUITY\n#EXTINF:2,") + suffix
            let invalidGraph = try HLSManifestGraph.parse(data: Data(rewritten.utf8), responseURL: original.responseURL)
            let invalid = try XCTUnwrap(invalidGraph.document(for: original.responseURL))
            XCTAssertThrowsError(try owned.validateManifest(invalid, original: original)) {
                XCTAssertEqual($0 as? HLSSourceError, .unsupportedMedia)
            }
        }
    }

    func testNaturalEndEventRejectsOldPreparationAndStopsCurrentPreparation() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            await fixture.observeMetadata()
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let old = try fixture.prepareInvocation().ticket
            let source = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting?.owned)
            XCTAssertTrue(source.requestNewGeneration())
            try await fixture.until { fixture.isPlaying && fixture.driver.plays == 2 }
            let current = try fixture.prepareInvocation().ticket
            let emit = try XCTUnwrap(fixture.factory.eventSink)
            let count = fixture.metadata.count
            emit(.backendStopped(prepareScope: .init(ticket: old)))
            // 同一 relay 的后继消息作为处理栅栏，避免靠固定睡眠断言迟到事件。
            emit(.mediaInformation(.init(width: 987, height: 654, scanMode: .progressive,
                sourceFrameRate: nil, outputFrameRate: nil, isSmoothMotionEnhanced: false)))
            try await fixture.until { fixture.metadata.count > count && fixture.metadata.last??.width == 987 }
            XCTAssertTrue(fixture.isPlaying)
            emit(.backendStopped(prepareScope: .init(ticket: current)))
            // 资源清空先于公开终态发布；两者都完成才代表自然结束已处理完毕。
            try await fixture.until {
                fixture.registry.outputResourceContextSnapshot() == nil &&
                    fixture.registry.playbackStateSnapshot() == .stopped
            }
            XCTAssertEqual(fixture.registry.playbackStateSnapshot(), .stopped)
        }
    }

    func testSourceGenerationWithoutProgressRemainsBounded() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            for index in 0..<2 {
                let source = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting?.owned)
                XCTAssertTrue(source.requestNewGeneration())
                try await fixture.until { fixture.isPlaying && fixture.driver.plays == index + 2 }
            }
            let source = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting?.owned)
            _ = source.requestNewGeneration()
            try await fixture.until { fixture.failure != nil }
            XCTAssertEqual(fixture.driver.plays, 3)
        }
    }

    func testNativeFullSourceUsesObservationWithoutExplicitTrimMutation() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.inspector.duration = ExactMediaTime(value: 80, timescale: 1)
            fixture.play(); try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.naturalEndObservations, 1)
            XCTAssertEqual(fixture.driver.explicitEndMutations, 0)
            XCTAssertEqual(fixture.driver.plays, 1)
            XCTAssertEqual(fixture.factory.backend?.generatedBundleCallsForTesting, 0)
        }
    }

    func testAlreadyArmedRefreshPublishesOnlyAfterBoundedQuantumInstall() async throws {
        for terminal in [false, true] {
            try await NativeAdapterFixture.withFixture { fixture in
                fixture.inspector.duration = ExactMediaTime(value: 80, timescale: 1)
                fixture.play(); try await fixture.until { fixture.isPlaying }
                let backend = try XCTUnwrap(fixture.factory.backend)
                let coordinator = try XCTUnwrap(backend.nativeCoordinatorForTesting)
                let invocation = try XCTUnwrap(fixture.driver.lastPositiveInvocation)
                let reads = fixture.inspector.reads
                fixture.inspector.useAlternate = true
                fixture.driver.quantumUpdateRejections = 1
                fixture.driver.terminalQuantumUpdateRejection = terminal
                fixture.driver.beforeQuantumUpdate = {
                    XCTAssertEqual(backend.preparedMediaInformation(for: coordinator.item.outputLifecycleEpoch)?.information?.width, 1_920,
                        "A failed install cannot publish the newly inspected selection")
                }
                defer { fixture.driver.beforeQuantumUpdate = nil }
                do {
                    try await coordinator.activate(invocation)
                    XCTAssertFalse(terminal)
                } catch {
                    XCTAssertTrue(terminal)
                    XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .selectionChanged)
                }
                XCTAssertEqual(fixture.inspector.reads - reads, terminal ? 1 : 2)
                XCTAssertEqual(fixture.driver.quantumUpdates, terminal ? 1 : 2)
                XCTAssertEqual(fixture.driver.plays, 1)
                XCTAssertEqual(coordinator.currentActivation, invocation.activation)
                XCTAssertEqual(backend.preparedMediaInformation(for: coordinator.item.outputLifecycleEpoch)?.information?.width,
                    terminal ? 1_920 : 1_280)
            }
        }
    }

    func testSelectionChangedNSErrorBridgeMatchesCapturedRuntimeCode() {
        XCTAssertEqual((AVPlayerItemCoordinatorFailure.selectionChanged as NSError).code, 4)
        XCTAssertEqual((AVPlayerItemCoordinatorFailure.staleIdentity as NSError).code, 3)
    }

    func testNaturalEndpointPolicyRequiresUntrimmedFiniteSameItemDuration() throws {
        let end = CMTime(value: 80, timescale: 1)
        XCTAssertEqual(AVPlayerPlaybackEndBoundary.natural.observedEndpoint(forwardEnd: .invalid, duration: end),
            ExactMediaTime(value: 80, timescale: 1))
        for explicit in [end, CMTime.zero, CMTime.indefinite] {
            XCTAssertNil(AVPlayerPlaybackEndBoundary.natural.observedEndpoint(forwardEnd: explicit, duration: end),
                "An explicit boundary must never borrow native full-source EOF proof")
        }
        for invalid in [CMTime.invalid, CMTime.indefinite, CMTime.zero,
                        CMTime(value: 80, timescale: 1, flags: .valid, epoch: 1)] {
            XCTAssertNil(AVPlayerPlaybackEndBoundary.natural.observedEndpoint(forwardEnd: .invalid, duration: invalid))
        }
        XCTAssertEqual(AVPlayerPlaybackEndBoundary.constrained.observedEndpoint(forwardEnd: end,
            duration: CMTime(value: 90, timescale: 1)), ExactMediaTime(value: 80, timescale: 1))
        XCTAssertNil(AVPlayerPlaybackEndBoundary.constrained.observedEndpoint(forwardEnd: .invalid, duration: end),
            "Generated/source-AAC boundaries cannot fall back to the item's natural duration")
    }

    func testNativeFixturePublishesPresentationBeforePositiveRateAdmission() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play()
            try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.prepared == true }
            let backend = try XCTUnwrap(fixture.factory.backend)
            XCTAssertNotNil(backend.presentation,
                "A prepared native fixture must satisfy the real presentation commit before activation")
            try await fixture.until { fixture.isPlaying }
            XCTAssertEqual(fixture.driver.plays, 1)
        }
    }

    func testExactNativeFirstClockAdvanceSettlesDeadlineAndOldActivationCannotSettleSuccessor() async throws {
        let clock = ManualPlaybackClock(100)
        try await NativeAdapterFixture.withFixture(clock: clock) { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let original = try XCTUnwrap(fixture.driver.lastPositiveInvocation)
            let originalItem = try XCTUnwrap(fixture.driver.currentItemIdentity)
            XCTAssertNotNil(fixture.registry.outputResourceContextSnapshot()?.parentDeadline)
            fixture.driver.advanceMedia(to: ExactMediaTime(value: 1, timescale: 1))
            clock.advance(nanoseconds: 250_000_000)
            try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.parentDeadline == nil }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let accepted = await backend.requestWatchdogRecovery(activation: original.activation)
            XCTAssertTrue(accepted)
            try await fixture.until { fixture.isPlaying && fixture.driver.currentItemIdentity != originalItem }
            let successor = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.parentDeadline)
            let arm = try XCTUnwrap(fixture.registry.playbackOperationDeadlineArmSnapshot())
            XCTAssertFalse(original.completeObservedMediaProgress())
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.parentDeadline, successor)
            XCTAssertEqual(fixture.registry.playbackOperationDeadlineArmSnapshot(), arm)
            fixture.driver.advanceMedia(to: ExactMediaTime(value: 2, timescale: 1))
            clock.advance(nanoseconds: 250_000_000)
            try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.parentDeadline == nil }
        }
    }

    func testNativeRateWithoutClockAdvanceDoesNotSettleOriginalStartupDeadline() async throws {
        let clock = ManualPlaybackClock(100)
        try await NativeAdapterFixture.withFixture(clock: clock) { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let parent = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.parentDeadline)
            let budget: PlaybackProgressBudgetTicket
            switch parent { case .coldStart(let value), .outputRecovery(let value): budget = value }
            XCTAssertNotNil(fixture.registry.playbackOperationDeadlineArmSnapshot())
            let remaining = try budget.remainingNanoseconds(at: clock.nowNanoseconds)
            XCTAssertGreaterThan(remaining, 0)
            clock.advance(nanoseconds: remaining - 1)
            fixture.registry.executor.sync {}
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.parentDeadline, parent)
            clock.advance(nanoseconds: 1)
            try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
            XCTAssertEqual(fixture.driver.plays, 1)
            XCTAssertEqual(fixture.driver.installs, 1)
        }
    }

    func testActualAdapterPreparesActivatesPausesResumesAndRetiresWithoutGeneratedWork() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play()
            try await fixture.until { fixture.isPlaying }
            let backend = try XCTUnwrap(fixture.factory.backend)
            XCTAssertEqual(backend.routedTransportForTesting, .native)
            XCTAssertEqual(backend.generatedBundleCallsForTesting, 0)
            XCTAssertEqual(fixture.driver.installs, 1)
            XCTAssertGreaterThanOrEqual(fixture.driver.prerolls, 2)
            let physical = try XCTUnwrap(fixture.driver.physical)
            await fixture.controller.setPaused(true)
            try await fixture.until { fixture.driver.disconnectedFromSystemAudio }
            let reads = fixture.inspector.reads
            await fixture.controller.setPaused(false)
            try await fixture.until { fixture.isPlaying && fixture.driver.plays == 2 }
            XCTAssertTrue(fixture.driver.physical === physical)
            XCTAssertGreaterThan(fixture.inspector.reads, reads, "Resume must reload selected format before positive rate")
            XCTAssertEqual(backend.generatedBundleCallsForTesting, 0)
            XCTAssertEqual(fixture.driver.trackWaits, 1, "Resume must not repeat the initial availability wait")
        }
    }

    func testStopCancelsPreparationAndAdmitsDifferentChannelWithoutManualRelease() async throws {
        for phase in NativeAdapterFixture.Phase.allCases {
            try await NativeAdapterFixture.withFixture(clock: ManualPlaybackClock(1_000_000_000)) { fixture in
                let gate = fixture.hold(phase, respondsToCancellation: true)
                fixture.play()
                try await fixture.until { gate.entered }
                let oldBackend = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.candidateBackendIdentity)
                fixture.spawn { await fixture.controller.stop() }
                try await fixture.until { gate.cancellationObserved }
                try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
                await fixture.registry.joinOwnedTerminalCleanup()
                XCTAssertNil(fixture.driver.currentItemIdentity)
                XCTAssertTrue(fixture.driver.disconnectedFromSystemAudio)
                XCTAssertEqual(fixture.driver.plays, 0)
                XCTAssertNil(fixture.failure)
                if phase == .ready || phase == .preroll || phase == .tracks || phase == .format {
                    XCTAssertGreaterThan(fixture.driver.joins, 0)
                }

                fixture.play(channelID: "different-channel-after-canceled-prepare")
                try await fixture.until { fixture.isPlaying }
                XCTAssertNotEqual(fixture.driver.currentItemIdentity?.outputLifecycleEpoch.backendIdentity, oldBackend)
                XCTAssertEqual(fixture.driver.plays, 1)
                XCTAssertNil(fixture.failure)
            }
        }
    }

    func testCancellationInsensitiveReadyPrerollProbeAndFormatWaitsCannotInstallOrActivateLate() async throws {
        for phase in NativeAdapterFixture.Phase.allCases {
            try await NativeAdapterFixture.withFixture { fixture in
                let gate = fixture.hold(phase)
                fixture.play()
                try await fixture.until { gate.entered }
                fixture.spawn { await fixture.controller.stop() }
                try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.teardownRequested == true }
                gate.release()
                try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
                XCTAssertEqual(fixture.driver.plays, 0, "Late \(phase) continuation consumed revoked authority")
                XCTAssertNil(fixture.driver.currentItemIdentity)
                XCTAssertNil(fixture.failure, "Canceled preflight must not become a diagnostic preparation failure")
                try await fixture.until { !fixture.probe.diagnosticAlive }
                if phase == .probe { XCTAssertEqual(fixture.driver.installs, 0) }
            }
        }
    }

    func testInstalledPreparationAfterSuspendDeadlineStillPhysicallyStopsBeforeChannelReuse() async throws {
        let clock = ManualPlaybackClock(1_000_000_000)
        try await NativeAdapterFixture.withFixture(clock: clock) { fixture in
            let gate = fixture.hold(.ready)
            fixture.play()
            try await fixture.until { gate.entered }
            let oldItem = try XCTUnwrap(fixture.driver.currentItemIdentity)
            fixture.spawn { await fixture.controller.stop() }
            try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.suspend != nil }
            let stop = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
            clock.set(stop.anchorInstant + 1_000_000_000)
            try await fixture.until { fixture.registry.outputResourceContextSnapshot()?.suspendTimedOut == true }
            XCTAssertEqual(fixture.registry.phase(of: stop.task), .terminal(.canceled))
            XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.suspendConfirmed ?? true)
            XCTAssertFalse(fixture.registry.outputResourceContextSnapshot()?.retirementConfirmed ?? true)
            XCTAssertEqual(fixture.driver.currentItemIdentity, oldItem,
                "The held physical prepare still owns its installed item after the deadline")
            gate.release()
            try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
            await fixture.registry.joinOwnedTerminalCleanup()
            XCTAssertNil(fixture.driver.currentItemIdentity)
            XCTAssertTrue(fixture.driver.disconnectedFromSystemAudio)
            XCTAssertGreaterThan(fixture.driver.joins, 0)
            XCTAssertEqual(fixture.driver.plays, 0)

            fixture.play(channelID: "different-after-delayed-physical-prepare")
            try await fixture.until { fixture.isPlaying }
            XCTAssertNotEqual(fixture.driver.currentItemIdentity, oldItem)
            XCTAssertEqual(fixture.driver.plays, 1)
        }
    }

    func testFixtureTimeoutReleasesAndJoinsHeldPreparationBeforeRethrowing() async throws {
        enum Expected: Error { case fixtureFailure }
        var fixtureForVerification: NativeAdapterFixture?
        do {
            try await NativeAdapterFixture.withFixture { fixture in
                fixtureForVerification = fixture
                let gate = fixture.hold(.ready)
                fixture.play()
                try await fixture.until { gate.entered }
                throw Expected.fixtureFailure
            }
            XCTFail("The body failure must survive physical teardown")
        } catch Expected.fixtureFailure {}
        let fixture = try XCTUnwrap(fixtureForVerification)
        XCTAssertTrue(fixture.cleanupCompleted)
        XCTAssertNil(fixture.driver.currentItemIdentity)
        XCTAssertEqual(fixture.driver.rate, 0)
        XCTAssertNil(fixture.registry.outputResourceContextSnapshot())
    }

    func testSameBackendRecoveryRequiresFreshPhysicalItemAndRejectsLateOldOwner() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(observingMediaInformation: true)
            try await fixture.until { fixture.isPlaying && fixture.metadata.last??.airPlayOutputMode == .passthrough }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let oldCoordinator = try XCTUnwrap(backend.nativeCoordinatorForTesting)
            let oldItem = try XCTUnwrap(fixture.driver.physical)
            let oldIdentity = try XCTUnwrap(fixture.driver.currentItemIdentity)
            let oldActivation = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.activation)
            let successorReady = fixture.hold(.ready)
            let recoveryAccepted = await backend.requestWatchdogRecovery(activation: oldActivation)
            XCTAssertTrue(recoveryAccepted)
            try await fixture.until { successorReady.entered && fixture.metadata.last??.airPlayOutputMode == nil }
            XCTAssertNil(backend.preparedMediaInformation(for: oldIdentity.outputLifecycleEpoch))
            successorReady.release()
            try await fixture.until {
                fixture.isPlaying && fixture.driver.currentItemIdentity != oldIdentity && fixture.driver.plays == 2
                    && fixture.metadata.last??.airPlayOutputMode == .passthrough
            }
            let freshIdentity = try XCTUnwrap(fixture.driver.currentItemIdentity)
            XCTAssertNotEqual(freshIdentity.outputLifecycleEpoch, oldIdentity.outputLifecycleEpoch)
            XCTAssertFalse(fixture.driver.physical === oldItem)
            XCTAssertTrue(fixture.factory.backend === backend)
            XCTAssertFalse(oldCoordinator.owned.requestNewGeneration())
            XCTAssertFalse(oldCoordinator.owned.requestCompatibleAudioGeneration())
            await oldCoordinator.observeSelectedFormatChangeForTesting()
            XCTAssertEqual(fixture.driver.currentItemIdentity, freshIdentity)
            XCTAssertTrue(fixture.isPlaying)
            XCTAssertEqual(backend.generatedBundleCallsForTesting, 0)
        }
    }

    func testFirstFailureDiagnosticSurvivesRecoveryAndLateOldEvents() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let original = try XCTUnwrap(backend.nativeCoordinatorForTesting)
            XCTAssertNil(original.firstFailureDiagnosticForTesting)
            fixture.inspector.rejectFormat = true
            await original.observeSelectedFormatChangeForTesting()
            let first = try XCTUnwrap(original.firstFailureDiagnosticForTesting)
            let expectedError = HLSSourceError.incompleteEvidence
            XCTAssertEqual(first, "stage=selection.refresh reason=unsupportedMedia " +
                "detail={step=snapshot attempts=1 error=incompleteEvidence error-type=\(String(reflecting: type(of: expectedError))) error-code=\((expectedError as NSError).code)}")
            XCTAssertLessThanOrEqual(first.utf8.count, 384)
            XCTAssertTrue(first.utf8.allSatisfy { (32...126).contains($0) })
            fixture.inspector.rejectFormat = false
            try await fixture.until {
                fixture.isPlaying && backend.nativeCoordinatorForTesting !== original && fixture.driver.plays == 2
            }
            XCTAssertNil(backend.nativeCoordinatorForTesting?.firstFailureDiagnosticForTesting)
            XCTAssertEqual(original.firstFailureDiagnosticForTesting, first, "Replacement cannot erase the retired original's cause")
            await original.observeSelectedFormatChangeForTesting()
            XCTAssertEqual(original.firstFailureDiagnosticForTesting, first, "A late old event cannot replace the first cause")
        }
    }

    func testRecoveryReadyFailureHasNoSuccessorActivationAndTeardownJoins() async throws {
        // Keep the startup budget frozen: only the actual reprepare failure may
        // own terminal cleanup, not the original sixty-second deadline.
        let clock = ManualPlaybackClock(100)
        try await NativeAdapterFixture.withFixture(clock: clock) { fixture in
            fixture.play(); try await fixture.until { fixture.isPlaying }
            let backend = try XCTUnwrap(fixture.factory.backend)
            let activation = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.activation)
            let gate = fixture.hold(.ready)
            fixture.driver.failReady = true
            let recoveryAccepted = await backend.requestWatchdogRecovery(activation: activation)
            XCTAssertTrue(recoveryAccepted)
            try await fixture.until { gate.entered }
            let successor = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
            XCTAssertFalse(successor.prepared)
            XCTAssertNil(successor.activation)
            XCTAssertNotEqual(fixture.driver.currentItemIdentity?.outputLifecycleEpoch, activation.outputLifecycleEpoch)
            gate.release()
            try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
            await fixture.registry.joinOwnedTerminalCleanup()
            guard case .failed(let failure) = fixture.registry.playbackStateSnapshot() else {
                return XCTFail("The failed successor must publish its preparation failure")
            }
            XCTAssertEqual(failure.code, "playback.backend.reprepare")
            XCTAssertEqual(fixture.driver.installs, 2)
            XCTAssertEqual(fixture.driver.plays, 1)
            XCTAssertNil(fixture.driver.currentItemIdentity)
            XCTAssertEqual(fixture.driver.rate, 0)
            XCTAssertEqual(fixture.registry.occupancy.groups, 0)
        }
    }

    func testPausedFormatContradictionAndHeldReconnectCannotResumeWithOldSnapshot() async throws {
        for holdReconnect in [false, true] {
            try await NativeAdapterFixture.withFixture { fixture in
                fixture.play(); try await fixture.until { fixture.isPlaying }
                await fixture.controller.setPaused(true)
                try await fixture.until { fixture.driver.disconnectedFromSystemAudio }
                if holdReconnect {
                    let gate = NativeFixtureGate(); fixture.gates.append(gate); fixture.driver.connectionGate = gate
                    fixture.spawn { await fixture.controller.setPaused(false) }
                    try await fixture.until { gate.entered }
                    fixture.inspector.rejectFormat = true
                    gate.release()
                } else {
                    fixture.inspector.rejectFormat = true
                    fixture.spawn { await fixture.controller.setPaused(false) }
                }
                try await fixture.until { fixture.registry.outputResourceContextSnapshot() == nil }
                XCTAssertEqual(fixture.driver.plays, 1, "Same-size format contradiction must be checked before resumed play")
            }
        }
    }

    func testKnownVariantAndAlternateSelectionDuringHeldLoadGetOneFreshStableSnapshot() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            let preparing = fixture.hold(.format)
            fixture.play(); try await fixture.until { preparing.entered }
            fixture.driver.selectionRevision += 1
            fixture.inspector.useAlternate = true
            preparing.release()
            try await fixture.until { fixture.isPlaying }
            let original = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
            let backend = try XCTUnwrap(fixture.factory.backend)
            XCTAssertGreaterThanOrEqual(fixture.inspector.reads, 2)
            XCTAssertEqual(fixture.driver.installs, 1)
            let runtime = NativeFixtureGate(); fixture.gates.append(runtime); fixture.inspector.gate = runtime
            let coordinator = try XCTUnwrap(backend.nativeCoordinatorForTesting)
            let oldReads = fixture.inspector.reads
            fixture.spawn { await coordinator.observeSelectedFormatChangeForTesting() }
            try await fixture.until { runtime.entered }
            fixture.driver.selectionRevision += 1
            fixture.driver.selectedAudio = NSObject()
            fixture.inspector.useAlternate = false
            runtime.release()
            try await fixture.until {
                fixture.inspector.reads >= oldReads + 2 &&
                    backend.preparedMediaInformation(for: coordinator.item.outputLifecycleEpoch)?.information?.width == 1_920
            }
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.prepareTicket, original.prepareTicket)
            XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.activation, original.activation)
            XCTAssertEqual(fixture.driver.installs, 1)
            XCTAssertEqual(fixture.driver.plays, 1)
            XCTAssertEqual(backend.preparedMediaInformation(for: coordinator.item.outputLifecycleEpoch)?.information?.width, 1_920)
        }
    }

    func testMissingExpectedAudioStillFailsBeforePlayWithoutSelectionRetry() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            fixture.inspector.missingExpectedAudio = true
            fixture.play()
            try await fixture.until { fixture.factory.backend != nil && fixture.registry.outputResourceContextSnapshot() == nil }
            XCTAssertEqual(fixture.driver.plays, 0)
            XCTAssertEqual(fixture.inspector.reads, 1)
        }
    }

    func testOwnedCompressedInitRejectionJoinsBeforeOneAACAttemptAndSecondFailureIsTerminal() async throws {
        try await NativeAdapterFixture.withFixture(generated: true) { fixture in
            let retirement = NativeFixtureGate(); fixture.gates.append(retirement)
            fixture.factory.retry.retirementGate = retirement
            fixture.play()
            try await fixture.until { retirement.entered }
            XCTAssertEqual(fixture.factory.retry.decisions, [.passthrough(.ac3)])
            XCTAssertEqual(fixture.factory.retry.accepted, [true])
            XCTAssertEqual(fixture.driver.installs, 0)
            let original = try XCTUnwrap(fixture.factory.retry.firstOwner)
            let rejection = try XCTUnwrap(original.audioRejectionRecord())
            XCTAssertTrue(rejection.matches(try compatibleCandidate(from: original, newSignature: true)))
            XCTAssertFalse(rejection.matches(try compatibleCandidate(from: original, differentLayout: true)))
            XCTAssertFalse(rejection.matches(try compatibleCandidate(from: original, differentRequest: true)))
            retirement.release()
            try await fixture.until { fixture.factory.retry.decisions.count == 2 && fixture.registry.outputResourceContextSnapshot() == nil }
            XCTAssertEqual(fixture.factory.retry.decisions, [.passthrough(.ac3), .compatibleAAC])
            XCTAssertEqual(fixture.factory.retry.accepted, [true, false], "Second fallback failure cannot claim another compatible retry")
            XCTAssertEqual(fixture.factory.retry.retired, 2)
            XCTAssertEqual(fixture.driver.installs, 0)
            XCTAssertFalse(original.requestCompatibleAudioGeneration(), "A retired failed attempt cannot poison its successor")
            XCTAssertEqual(fixture.factory.backend?.generatedBundleCallsForTesting, 2)
        }
    }

    func testNativeMetadataChangesReachControllerStreamAndPauseInvalidatesSameLifecycle() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            let stream = await fixture.controller.playbackMediaInformation()
            fixture.spawn {
                for await information in stream {
                    fixture.metadata.append(information)
                    if Task.isCancelled { break }
                }
            }
            fixture.play(); try await fixture.until { fixture.isPlaying && fixture.metadata.contains { $0?.width == 1_920 } }
            let coordinator = try XCTUnwrap(fixture.factory.backend?.nativeCoordinatorForTesting)
            fixture.inspector.useAlternate = true
            await coordinator.observeSelectedFormatChangeForTesting()
            try await fixture.until { fixture.metadata.last??.width == 1_280 }
            XCTAssertEqual(fixture.metadata.last??.airPlayOutputMode, .passthrough)
            await fixture.controller.setPaused(true)
            try await fixture.until { fixture.metadata.last != nil && fixture.metadata.last! == nil }
            let count = fixture.metadata.count
            await coordinator.observeSelectedFormatChangeForTesting()
            XCTAssertEqual(fixture.metadata.count, count, "Paused stale events cannot republish the prior activation")
        }
    }
    private func compatibleCandidate(from original: HLSOwnedSourcePlan, newSignature: Bool = false,
                                     differentLayout: Bool = false, differentRequest: Bool = false) throws -> HLSOwnedSourcePlan {
        let previous = try original.selectedMediaFacts()
        let request = differentRequest ? UUID() : original.source.context.requestID
        let session = PlaybackSessionIdentity(sessionID: differentRequest ? 999 : original.plan.owner.backendIdentity.sessionIdentity.sessionID, requestID: request)
        let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: original.plan.owner.backendIdentity.backendGeneration)
        let owner = PlaybackSourceOwner(backendIdentity: backend, prepareNonce: 2, outputLifecycleNonce: 2)
        let url = newSignature ? URL(string: "https://native-fixture.invalid/master?signature=refreshed")! : original.source.responseURL
        let context = try PlaybackSourceContext(requestID: request, sourceProfileID: original.source.context.sourceProfileID,
            channelID: original.source.context.channelID, entryURL: url).bound(to: owner)
        let source = ResolvedPlaybackSource(context: context, responseURL: url, generation: 2, topology: .media(Data([0x47])))
        let audio = HLSSourceAudioFacts(codec: .ac3, profile: 8, sampleRate: 48_000,
            channelCount: differentLayout ? 2 : 6, channelMask: differentLayout ? 3 : 0x3F,
            priming: .notSignaledPreserveTimestamps, service: .independentMain, formatValidated: true)
        let facts = HLSCompatibilityFacts(source: source, media: [.init(url: url, container: .mpegTS,
            video: previous.video, audio: [audio], hasUnsupportedTracks: false)], complete: true, inspectedBytes: 188)
        let candidate = HLSCompressedAudioAdmissionCandidate(codec: .ac3, profile: 8, sampleRate: audio.sampleRate,
            channelCount: audio.channelCount, channelMask: audio.channelMask, decoderConfiguration: Data(),
            outputRouteIdentifier: "fresh-preparation-scope", requiresAACCompatibilityRendition: false)
        let plan = HLSPlaybackPlan(owner: owner, resolutionGeneration: 2, transport: .generated, video: .remux,
            audio: .passthrough(.ac3), selectedServiceURL: url, formatFingerprint: facts.formatFingerprint,
            compressedAudioAdmissionCandidate: candidate)
        return try .init(source: source, facts: facts, plan: plan, resolver: original.resolver,
            sourceCharge: original.sourceCharge, factsCharge: HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
    }

    func testHomePodAVPlayerSessionClaimDeniesCrossSessionAndDuplicateClaims() throws {
        let sessionA = PlaybackSessionIdentity(sessionID: 101, requestID: UUID())
        let sessionB = PlaybackSessionIdentity(sessionID: 102, requestID: UUID())
        let driver = NativeFixtureDriver()
        let session = try HomePodAVPlayerSession(identity: sessionA, driver: driver)

        // Cross-session claim is denied and does not consume the claim slot.
        let foreignBackend = PlaybackBackendIdentity(sessionIdentity: sessionB, backendGeneration: 1)
        XCTAssertThrowsError(try session.claim(backend: foreignBackend)) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .staleIdentity)
        }

        // Valid same-session claim succeeds and exposes the canonical driver.
        let backendA1 = PlaybackBackendIdentity(sessionIdentity: sessionA, backendGeneration: 1)
        let lease = try session.claim(backend: backendA1)
        XCTAssertEqual(lease.backend, backendA1)
        XCTAssertTrue((lease.driver as AnyObject) === driver)

        // Duplicate claim (same or successor backend generation) is denied.
        XCTAssertThrowsError(try session.claim(backend: backendA1)) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .staleIdentity)
        }
        let backendA2 = PlaybackBackendIdentity(sessionIdentity: sessionA, backendGeneration: 2)
        XCTAssertThrowsError(try session.claim(backend: backendA2)) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .staleIdentity)
        }
    }

    func testNativeHLSPlaybackBackendPrepareDeniesGeneratedAndMissingProxyRoutes() async throws {
        try await NativeAdapterFixture.withFixture { fixture in
            let gate = fixture.hold(.probe)
            fixture.play(channelID: "route-denial")
            try await fixture.until { gate.entered }
            let invocation = try fixture.prepareInvocation()

            let url = URL(string: "https://native-route-denial.invalid/master.m3u8")!
            let owner = try PlaybackSourceOwner(ticket: invocation.ticket, lifecycle: invocation.outputLifecycleEpoch)
            let context = try PlaybackSourceContext(requestID: owner.backendIdentity.sessionIdentity.requestID,
                sourceProfileID: UUID(), channelID: "route-denial", entryURL: url).bound(to: owner)
            let source = ResolvedPlaybackSource(context: context, responseURL: url, generation: 1, topology: .media(Data([0x47])))
            let facts = HLSCompatibilityFacts(source: source, media: [
                HLSMediaFacts(url: url, container: .mpegTS, video: nil, audio: [], hasUnsupportedTracks: false)
            ], complete: true, inspectedBytes: 1)
            let resolver = URLSessionPlaybackSourceResolver(transport: SourceTestTransport(responses: [:]))

            // 1. .generated transport is denied with .unsupportedMedia without installing into driver.
            let generatedPlan = HLSPlaybackPlan(owner: owner, resolutionGeneration: 1, transport: .generated,
                video: .remux, audio: .compatibleAAC, selectedServiceURL: url, formatFingerprint: facts.formatFingerprint)
            let generatedOwned = HLSOwnedSourcePlan(source: source, facts: facts, plan: generatedPlan, resolver: resolver,
                sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
                factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
            let generatedCoordinator = try NativeHLSItemCoordinator(driver: fixture.driver, inspector: fixture.inspector,
                owned: generatedOwned, invocation: invocation, metadataChanged: { _ in }, failure: { _, _ in })
            let generatedBackend = NativeHLSPlaybackBackend(owned: generatedOwned, coordinator: generatedCoordinator,
                proxy: nil, lifecycle: invocation.outputLifecycleEpoch)
            do {
                try await generatedBackend.prepare()
                XCTFail("Generated transport must be denied by NativeHLSPlaybackBackend.prepare()")
            } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }
            XCTAssertEqual(fixture.driver.installs, 0)
            _ = await generatedBackend.retire()

            // 2. .proxy transport with nil proxy is denied with .invalidURL without installing into driver.
            let proxyPlan = HLSPlaybackPlan(owner: owner, resolutionGeneration: 1, transport: .proxy,
                video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: facts.formatFingerprint)
            let proxyOwned = HLSOwnedSourcePlan(source: source, facts: facts, plan: proxyPlan, resolver: resolver,
                sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
                factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
            let proxyCoordinator = try NativeHLSItemCoordinator(driver: fixture.driver, inspector: fixture.inspector,
                owned: proxyOwned, invocation: invocation, metadataChanged: { _ in }, failure: { _, _ in })
            let proxyBackend = NativeHLSPlaybackBackend(owned: proxyOwned, coordinator: proxyCoordinator,
                proxy: nil, lifecycle: invocation.outputLifecycleEpoch)
            do {
                try await proxyBackend.prepare()
                XCTFail("Proxy transport without a live proxy session must be denied with .invalidURL")
            } catch { XCTAssertEqual(error as? HLSSourceError, .invalidURL) }
            XCTAssertEqual(fixture.driver.installs, 0)
            _ = await proxyBackend.retire()
        }
    }

}
