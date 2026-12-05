// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AudioToolbox
import CryptoKit
import XCTest
import Network
import VPlayerCore
@testable import VPlayer
@testable import VPlayerPlayback

/// Task22-F 的 production 装配边界。整图 fixture 由 root runner 在模拟器上执行；这里先
/// 固定系统 builder 不能接受第二条 source 或脱离同一 lifecycle 的 graph authority。

final class HLSAVPlayerBackendTests: HLSAVPlayerBackendTestCase {
    @MainActor
    func testSourcePreparationDiagnosticPreservesTerminalClassificationWithoutRawErrorText() throws {
        let application = HLSDeliveryApplicationChargeLedger()
        let ledger = PlaybackResourceContextLedger(applicationLedger: application)
        let owner = try HLSRuntimeFailureMetadataOwner.reserve(in: ledger)
        let diagnostic = HLSPreparationDiagnostics(metadataOwner: owner)
        diagnostic.begin(.resolve)
        diagnostic.reject(.httpEncoding, status: 200)
        let frozen = diagnostic.freeze()
        diagnostic.begin(.nativePrepare)
        diagnostic.reject(.manifestFeatures)
        let projected = frozen.project(HLSSourceError.unsupportedMedia)
        let snapshot = try XCTUnwrap(projected as? ErrorDiagnosticSnapshot,
            "Direct backend callers receive the bounded terminal snapshot, not a new public error family")
        let original = HLSSourceError.unsupportedMedia as NSError
        XCTAssertEqual(snapshot.typeName, String(reflecting: HLSSourceError.self))
        XCTAssertTrue(snapshot.summary.contains("\(original.domain)(\(original.code))"))
        XCTAssertTrue(snapshot.summary.contains("phase=resolve reason=http-encoding"))
        XCTAssertFalse(snapshot.summary.contains("native"))
        let mapped = PlaybackController.failure(for: .capture(projected, stage: "backend.prepare"))
        let prior = PlaybackController.failure(for: .capture(HLSSourceError.unsupportedMedia, stage: "backend.prepare"))
        XCTAssertEqual(mapped.code, prior.code)
        XCTAssertEqual(mapped.diagnosticCode, prior.diagnosticCode)
        XCTAssertEqual(mapped.retryDisposition, prior.retryDisposition)
        XCTAssertTrue(mapped.userMessage.contains("播放器准备失败"))
        XCTAssertLessThanOrEqual(diagnostic.knownAllocationUpperBoundBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
    }

    func testPreparationDiagnosticLeavesCancellationAndMasterSelectionErrorsUntouched() throws {
        let ledger = PlaybackResourceContextLedger(applicationLedger: HLSDeliveryApplicationChargeLedger())
        let diagnostic = HLSPreparationDiagnostics(metadataOwner: try HLSRuntimeFailureMetadataOwner.reserve(in: ledger))
        diagnostic.begin(.planner)
        let frozen = diagnostic.freeze()
        XCTAssertTrue(frozen.project(CancellationError()) is CancellationError)
        let selection = HLSSelectedServiceRequired(variantCount: 2, audioChoiceCount: 1, subtitleChoiceCount: 0)
        let projected = try XCTUnwrap(frozen.project(selection) as? HLSSelectedServiceRequired)
        XCTAssertEqual(projected.variantCount, 2)
        XCTAssertEqual(frozen.project(HLSSourceError.staleResolution) as? HLSSourceError, .staleResolution)
        XCTAssertEqual(frozen.project(AVPlayerItemCoordinatorFailure.selectionChanged) as? AVPlayerItemCoordinatorFailure, .selectionChanged)
    }

    func testPreparationDiagnosticNewStageClearsPriorReasonAndRetainsOnlySourceCategory() throws {
        let ledger = PlaybackResourceContextLedger(applicationLedger: HLSDeliveryApplicationChargeLedger())
        let diagnostic = HLSPreparationDiagnostics(metadataOwner: try HLSRuntimeFailureMetadataOwner.reserve(in: ledger))
        let context = try sourceContext(url: URL(string: "https://private-fixture.invalid/private-channel?secret=plain-secret")!,
            attributes: ["Authorization": "raw-credential"])
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL,
            generation: 1, topology: .media(Data("body-secret".utf8)), mediaCompleteness: .prefix)
        diagnostic.begin(.resolve)
        diagnostic.reject(.httpEncoding, status: 200)
        diagnostic.resolved(source)
        diagnostic.begin(.probe)
        let snapshot = try XCTUnwrap(diagnostic.freeze().project(HLSSourceError.unsupportedMedia) as? ErrorDiagnosticSnapshot)
        XCTAssertTrue(snapshot.summary.contains("phase=probe reason=none source=direct"))
        XCTAssertFalse(snapshot.summary.contains("http-encoding"))
        for secret in ["private-fixture", "private-channel", "plain-secret", "raw-credential", "body-secret"] {
            XCTAssertFalse(snapshot.summary.contains(secret))
        }
    }

    func testPreparationDiagnosticScopeJoinsBeforeNativeAndReleasesItsOriginalCharge() async throws {
        let application = HLSDeliveryApplicationChargeLedger()
        let ledger = PlaybackResourceContextLedger(applicationLedger: application)
        var owner: HLSRuntimeFailureMetadataOwner? = try HLSRuntimeFailureMetadataOwner.reserve(in: ledger)
        var diagnostic: HLSPreparationDiagnostics? = HLSPreparationDiagnostics(metadataOwner: try XCTUnwrap(owner))
        let weakDiagnostic = TestWeakReference(diagnostic)
        XCTAssertNotNil(weakDiagnostic.value)
        XCTAssertNil(HLSPreparationDiagnostics.current)
        let inherited = await HLSPreparationDiagnostics.$current.withValue(diagnostic) {
            await Task { HLSPreparationDiagnostics.current != nil }.value
        }
        XCTAssertTrue(inherited)
        XCTAssertNil(HLSPreparationDiagnostics.current,
            "Native/player/producer tasks created after joined preflight must not inherit the paid record")
        let nativeInherited = await Task { HLSPreparationDiagnostics.current != nil }.value
        XCTAssertFalse(nativeInherited)
        owner = nil
        XCTAssertEqual(ledger.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
        diagnostic = nil
        XCTAssertNil(weakDiagnostic.value)
        XCTAssertEqual(ledger.chargedBytes, 0)
        XCTAssertEqual(application.chargedBytes, 0)
    }

    func testContainerDiagnosticDistinguishesAdmissionFromNativeInspectionWithinFixedText() throws {
        for stage in [Int32(2), Int32(6)] {
            let ledger = PlaybackResourceContextLedger(applicationLedger: HLSDeliveryApplicationChargeLedger())
            let diagnostic = HLSPreparationDiagnostics(metadataOwner: try HLSRuntimeFailureMetadataOwner.reserve(in: ledger))
            diagnostic.begin(.probe)
            var native = VPFFSourceDiagnostic()
            native.stage = stage; native.reason = stage == 2 ? 4 : 11
            native.native_result = -22; native.container_kind = 1
            native.input_bytes = 8 * 1_024 * 1_024; native.usable_bytes = 8 * 1_024 * 1_024 - 1
            diagnostic.rejectedContainer(native)
            let snapshot = try XCTUnwrap(diagnostic.freeze().project(HLSSourceError.unsupportedMedia) as? ErrorDiagnosticSnapshot)
            XCTAssertTrue(snapshot.summary.contains("phase=probe reason=container"))
            XCTAssertTrue(snapshot.summary.contains("cstage=\(stage)"))
            XCTAssertTrue(snapshot.summary.contains("status=-22"))
            XCTAssertTrue(snapshot.summary.contains("usable=8388607"), "The final scalar must fit the original detail capacity")
            XCTAssertLessThanOrEqual(snapshot.summary.utf8.count, 384 + 3)
        }
    }

    func testManifestPreflightAnnotatesWithoutChangingTheOriginalTypedThrow() async throws {
        let context = try sourceContext()
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-PART:DURATION=0.5,URI=\"private-part\"\n#EXTINF:1,\nprivate-segment\n"
        let graph = try HLSManifestGraph.parse(data: Data(text.utf8), responseURL: context.entryURL)
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .hls(graph))
        let ledger = PlaybackResourceContextLedger(applicationLedger: HLSDeliveryApplicationChargeLedger())
        let diagnostic = HLSPreparationDiagnostics(metadataOwner: try HLSRuntimeFailureMetadataOwner.reserve(in: ledger))
        diagnostic.resolved(source); diagnostic.begin(.probe)
        let transport = SourceTestTransport(responses: [:])
        do {
            _ = try await HLSPreparationDiagnostics.$current.withValue(diagnostic) {
                try await HLSCompatibilityProbe(transport: transport).inspect(source)
            }
            XCTFail("Unsupported manifest feature must retain its original rejection")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
        let snapshot = try XCTUnwrap(diagnostic.freeze().project(HLSSourceError.unsupportedMedia) as? ErrorDiagnosticSnapshot)
        XCTAssertTrue(snapshot.summary.contains("phase=probe reason=manifest-features source=hls-media"))
        XCTAssertFalse(snapshot.summary.contains("private-"))
    }

    func testProductionAudioOnlyGraphPublishesDirectPlaylistNaturalEOFAndPreservesChannels() async throws {
        for (name, channels, minimum) in [("review-audio-only-stereo-8s.ts", 2, 3),
                                          ("review-audio-only-5point1-8s.ts", 6, 3),
                                          ("review-audio-only-stereo-5s.ts", 2, 4)] {
            let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name,
                withExtension: nil, subdirectory: "Video"))
            let server = try Task22BundledHTTPFixtureServer(fileURL: file)
            defer { server.stop() }
            let authority = try SystemHLSMediaGraphAuthority(
                lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: UInt64(23_800 + channels)),
                initialWindowMinimumSeconds: minimum)
            let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
                applicationLedger: HLSDeliveryApplicationChargeLedger(),
                graph: SystemHLSDeliveryGraph(authority: authority))
            do {
                let replacement = try await assembler.startUntilPlayablePrefix()
                let selected = try XCTUnwrap(replacement.request.directAudioOnlyRendition)
                XCTAssertEqual(replacement.request.audioParticipants.count, 1)
                let participant = try XCTUnwrap(replacement.request.audioParticipants.first)
                XCTAssertEqual(participant.renditionIdentity, selected)
                XCTAssertEqual(participant.codec, .aac)
                XCTAssertNotNil(participant.terminalBinding)
                XCTAssertNotNil(participant.renditionBinding)
                XCTAssertTrue(replacement.request.itemURL.path.contains("/audio/"))
                let finished = await authority.finishAllTracksAtNaturalEOF()
                XCTAssertTrue(finished, authority.failureDescriptionForDiagnostics ?? "EOF did not finish")
                let (playlist, response) = try await URLSession.shared.data(from: replacement.request.itemURL)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                let text = String(decoding: playlist, as: UTF8.self)
                XCTAssertTrue(text.contains("#EXT-X-ENDLIST"))
                XCTAssertEqual((response as? HTTPURLResponse)?.mimeType, "application/vnd.apple.mpegurl")
                try await assertServedAudioFragmentDecodes(playlist: text,
                    itemURL: replacement.request.itemURL, channels: channels)
                // Apple documents HLS inspection via a ready AVPlayerItem, not a
                // standalone AVURLAsset. Require the real stream to advance too.
                try await Self.assertNativeAudioPlaylistPlays(replacement.request.itemURL)
            } catch {
                print("AUDIO_ONLY_GRAPH_FAILURE channels=\(channels) error=\(error) history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
                let retired = await assembler.retireAndAwaitReceipt()
                XCTAssertTrue(retired)
                throw error
            }
            let retired = await assembler.retireAndAwaitReceipt()
            XCTAssertTrue(retired)
            XCTAssertEqual(assembler.currentPhase, .retired)
        }
    }

    func testProductionFactoryStartsAudioOnlyAirPlayAndStopRetiresRealOutput() async throws {
        let cases = [("review-audio-only-stereo-8s.ts", PlaybackTuning.videoBufferSecondsChoices),
                     ("review-audio-only-stereo-5s.ts", [4.0])]
        for (name, choices) in cases {
            let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name,
                withExtension: nil, subdirectory: "Video"))
            let server = try Task22BundledHTTPFixtureServer(fileURL: file)
            defer { server.stop() }
            for seconds in choices {
                let factory = AudioReviewProductionBackendFactory()
                let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
                let sdk = FakeAudioSessionSDK(initialPorts: .airPlay)
                let owner = try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
                let routes = PlaybackAudioRouteService(registry: registry, owner: owner)
                let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
                    routeService: routes, backendFactory: factory)
                await controller.setTuning(.init(videoBufferSeconds: seconds))
                await controller.play(.init(sourceProfileID: UUID(), channelID: "radio-regression",
                    streamURL: server.sourceURL, title: "Audio-only fixture"))
                let state = await controller.currentStateForTesting
                let context = registry.outputResourceContextSnapshot()
                XCTAssertEqual(context?.prepared, true,
                    "production factory failed with buffer=\(seconds): \(state); history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
                XCTAssertTrue(factory.backend?.isAudioOnly == true)
                XCTAssertNotNil(factory.backend?.outputItemGeneration)
                do {
                    if context?.prepared == true, let backend = factory.backend {
                        try await Self.assertActivatedAudioBackendAdvances(backend, configuredBuffer: seconds)
                    }
                } catch {
                    await controller.stop()
                    await registry.joinOwnedTerminalCleanup()
                    throw error
                }
                await controller.stop()
                await registry.joinOwnedTerminalCleanup()
                XCTAssertNil(registry.outputResourceContextSnapshot())
            }
        }
    }

    func testProductionHLSMediaInformationReplaysWhilePausedAndRejectsStoppedScope() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        try await withProductionMediaController { controller, registry, _, _ in
            let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "paused-metadata",
                streamURL: fixture.source, title: "Paused metadata")
            await controller.play(request)
            let lifecycle = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle)
            let initial = await self.currentMediaInformation(controller)
            XCTAssertEqual(initial?.width, 1_280, "A subscriber joining after prepare must receive the snapshot")

            // Model a notification that lost the pause-owner race. A successful
            // retained pause must replay even though it does not activate again.
            await controller.invalidatePreparedMediaInformation(for: lifecycle)
            let cleared = await self.currentMediaInformation(controller)
            XCTAssertNil(cleared)
            await controller.setPaused(true)
            let state = await controller.currentStateForTesting
            XCTAssertEqual(state, .paused(request))
            let paused = await self.currentMediaInformation(controller)
            XCTAssertEqual(paused, initial)
            XCTAssertNotNil(registry.preparedHLSMediaInformation(for: lifecycle))

            await controller.stop()
            await registry.joinOwnedTerminalCleanup()
            await controller.refreshPreparedMediaInformation(for: lifecycle)
            let stopped = await self.currentMediaInformation(controller)
            XCTAssertNil(stopped)
            XCTAssertNil(registry.preparedHLSMediaInformation(for: lifecycle))
        }
    }

    func testProductionHLSChannelReplacementRejectsOldRefreshAndClearThenPublishesAudioOnlyOutput() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        let audioFile = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "review-audio-only-stereo-8s.ts", withExtension: nil, subdirectory: "Video"))
        let audioServer = try Task22BundledHTTPFixtureServer(fileURL: audioFile)
        defer { audioServer.stop() }
        try await withProductionMediaController { controller, registry, factory, _ in
            await controller.play(.init(sourceProfileID: UUID(), channelID: "metadata-first",
                streamURL: fixture.source, title: "First"))
            let first = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle)
            weak var retiredBackend = try XCTUnwrap(factory.backend)
            XCTAssertNotNil(retiredBackend?.preparedMediaInformation(for: first))

            await controller.play(.init(sourceProfileID: UUID(), channelID: "metadata-second",
                streamURL: fixture.source, title: "Second"))
            let secondDiagnostic = await self.mediaControllerDiagnostic(controller, registry: registry)
            let second = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle,
                secondDiagnostic)
            XCTAssertNotEqual(first, second)
            let current = await self.currentMediaInformation(controller)
            XCTAssertEqual(current?.width, 1_280)
            await controller.refreshPreparedMediaInformation(for: first)
            await controller.invalidatePreparedMediaInformation(for: first)
            let afterStaleCallbacks = await self.currentMediaInformation(controller)
            XCTAssertEqual(afterStaleCallbacks, current,
                "Equal dimensions do not make the retired graph's callbacks current")
            XCTAssertNil(retiredBackend?.preparedMediaInformation(for: first))
            XCTAssertNil(registry.preparedHLSMediaInformation(for: first))
            retiredBackend = nil

            await controller.play(.init(sourceProfileID: UUID(), channelID: "metadata-radio",
                streamURL: audioServer.sourceURL, title: "Radio"))
            let audio = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle)
            let snapshot = try XCTUnwrap(registry.preparedHLSMediaInformation(for: audio))
            XCTAssertEqual(snapshot.lifecycle, audio)
            XCTAssertTrue(snapshot.information?.isAudioOnly == true)
            XCTAssertEqual(snapshot.information?.airPlayOutputMode, .audioTranscode)
            XCTAssertNil(snapshot.information?.sourceFrameRate)
            XCTAssertNil(snapshot.information?.outputFrameRate)
            await controller.refreshPreparedMediaInformation(for: second)
            await controller.invalidatePreparedMediaInformation(for: second)
            let audioInformation = await self.currentMediaInformation(controller)
            XCTAssertEqual(audioInformation, snapshot.information)
        }
    }

    func testHandoffMediaObservationWaitsThroughProbeAndClearForCurrentOutput() throws {
        let (request, identity, output) = handoffMediaObservationFixture()
        let values = PlaybackStreamRecorder<PlaybackMediaInformation?>()
        let probe = PlaybackMediaInformation(sourceWidth: 1_280, sourceHeight: 720,
            scanMode: .progressive, sourceFrameRate: MediaRational(num: 25, den: 1))
        values.append(nil) // Old HLS output was retired.
        values.append(probe)
        let probed = values.snapshot
        XCTAssertTrue(probed.contains(where: { $0 == nil }) && probed.last.flatMap({ $0 }) != nil,
            "The former wait condition returns at the source probe, before output exists")
        XCTAssertNil(identity.mediaInformation(in: probed, stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: identity))

        // Advance only after each observation, so stream coalescing and scheduling
        // cannot hide the probe -> nil -> output sequence this regression covers.
        values.append(nil)
        let cleared = values.snapshot
        XCTAssertNil(identity.mediaInformation(in: cleared, stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: identity))
        values.append(output)
        let rendered = values.snapshot
        let accepted = try XCTUnwrap(identity.mediaInformation(in: rendered,
            stateBefore: .playing(request), stateAfter: .playing(request),
            request: request, identityAfter: identity))
        XCTAssertEqual(accepted, output)

        values.append(nil)
        XCTAssertEqual(accepted, output, "Keep the candidate from the checked snapshot")
        let retiredAgain = values.snapshot
        XCTAssertNil(identity.mediaInformation(in: retiredAgain, stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: identity),
            "Historical output cannot satisfy a new observation after a clear")
    }

    func testHandoffMediaObservationRejectsMissingOutputFailureAndChangedIdentity() {
        let (request, identity, output) = handoffMediaObservationFixture()
        XCTAssertNil(identity.mediaInformation(in: [nil, nil], stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: identity))
        XCTAssertNil(identity.mediaInformation(in: [output], stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: identity),
            "Output without the retirement clear is insufficient")
        let failed = PlaybackState.failed(.init(code: "fixture", userMessage: "Fixture failed"))
        let failedSnapshots: [[PlaybackMediaInformation?]] = [[nil], [nil, output]]
        for snapshot in failedSnapshots {
            XCTAssertNil(identity.mediaInformation(in: snapshot, stateBefore: .playing(request),
                stateAfter: failed, request: request, identityAfter: identity))
        }
        let changed = HLSHandoffOutputIdentity(contextNonce: identity.contextNonce + 1,
            interval: identity.interval)
        XCTAssertNil(identity.mediaInformation(in: [nil, output], stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: changed))
        XCTAssertNil(identity.mediaInformation(in: [nil, output], stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: nil))
        XCTAssertNil(identity.mediaInformation(in: [nil, output.withAirPlayOutputMode(.remux)],
            stateBefore: .playing(request), stateAfter: .playing(request),
            request: request, identityAfter: identity))
        let wrongSize = PlaybackMediaInformation(width: 640, height: 360, scanMode: .progressive,
            sourceFrameRate: nil, outputFrameRate: nil, isSmoothMotionEnhanced: false)
        XCTAssertNil(identity.mediaInformation(in: [nil, wrongSize], stateBefore: .playing(request),
            stateAfter: .playing(request), request: request, identityAfter: identity))
        XCTAssertNil(identity.mediaInformation(in: [nil, output], stateBefore: .recovering(request),
            stateAfter: .playing(request), request: request, identityAfter: identity))
    }

    func testProductionHLSRouteHandoffClearsMediaAndRejectsOldCallbacksAfterSampleBuffer() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        try await withProductionMediaController { controller, registry, _, sdk in
            let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "metadata-route",
                streamURL: fixture.source, title: "Route metadata")
            await controller.play(request)
            let startupDiagnostic = await self.mediaControllerDiagnostic(controller, registry: registry)
            let old = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle,
                startupDiagnostic)
            let stream = await controller.playbackMediaInformation()
            let values = PlaybackStreamRecorder<PlaybackMediaInformation?>()
            let collector = Task { for await value in stream { values.append(value) } }
            defer { collector.cancel() }
            let handoffStartIndex = values.snapshot.count
            sdk.lock.withLock { sdk.initialPorts = .hdmi }
            await controller.requestRouteHandoff(to: .sampleBuffer)
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            var observed: [PlaybackMediaInformation?] = []
            var stateBefore: PlaybackState = .idle
            var stateAfter: PlaybackState = .idle
            var contextBefore: OutputResourceContext?
            var contextAfter: OutputResourceContext?
            var accepted: PlaybackMediaInformation?
            var acceptedIdentity: HLSHandoffOutputIdentity?
            while ContinuousClock.now < deadline {
                contextBefore = registry.outputResourceContextSnapshot()
                stateBefore = await controller.currentStateForTesting
                // Each poll evaluates one immutable recorder snapshot. The last
                // value must be output facts, not an earlier source probe.
                observed = Array(values.snapshot.dropFirst(handoffStartIndex))
                stateAfter = await controller.currentStateForTesting
                contextAfter = registry.outputResourceContextSnapshot()
                let before = HLSHandoffOutputIdentity.current(contextBefore, retired: old)
                let after = HLSHandoffOutputIdentity.current(contextAfter, retired: old)
                if let before, ContinuousClock.now < deadline,
                   let candidate = before.mediaInformation(in: observed, stateBefore: stateBefore,
                       stateAfter: stateAfter, request: request, identityAfter: after) {
                    accepted = candidate
                    acceptedIdentity = before
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let diagnostic = HLSHandoffOutputIdentity.diagnostic(observed,
                stateBefore: stateBefore, stateAfter: stateAfter,
                contextBefore: contextBefore, contextAfter: contextAfter)
            XCTAssertEqual(contextAfter?.desiredBackendKind, .sampleBuffer, diagnostic)
            XCTAssertTrue(observed.contains(where: { $0 == nil }), "Route retirement must clear the old facts; \(diagnostic)")
            let local = try XCTUnwrap(accepted, diagnostic)
            let localIdentity = try XCTUnwrap(acceptedIdentity, diagnostic)
            XCTAssertFalse(local.isSourceProbe)
            XCTAssertEqual(local.width, 1_280)
            XCTAssertNil(local.airPlayOutputMode, "The AirPlay field must clear on the HDMI/sample-buffer path")
            // End the original consumer before the existing final current-value
            // read creates a subscription. Cancellation terminates AsyncStream's
            // next(); this collector has no other suspending work to join.
            collector.cancel()
            await collector.value
            await controller.refreshPreparedMediaInformation(for: old)
            await controller.invalidatePreparedMediaInformation(for: old)
            let afterStaleCallbacks = await self.currentMediaInformation(controller)
            XCTAssertEqual(afterStaleCallbacks, local)
            let finalState = await controller.currentStateForTesting
            XCTAssertEqual(finalState, .playing(request))
            XCTAssertEqual(HLSHandoffOutputIdentity.current(registry.outputResourceContextSnapshot(),
                retired: old), localIdentity)
            XCTAssertNil(registry.preparedHLSMediaInformation(for: old))
        }
    }

    func testProductionCanceledPrefixReleasesDriverAdmissionForDifferentChannel() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "task22-progressive-h264-aac-16s.ts", withExtension: nil))
        let stalled = try Task22LatePublicationFixtureServer(fileURL: file, prefixByteLimit: 188)
        let next = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { stalled.stop(); next.server?.stop() }
        let observation = HLSPreparingGraphObservation()
        let factory = AudioReviewProductionBackendFactory(factory: SystemPlaybackBackendFactory(
            hlsGraphFactory: { source, invocation, ledger, failureSink in
                let authority = try SystemHLSMediaGraphAuthority(
                    lifecycle: invocation.outputLifecycleEpoch, failureSink: failureSink)
                if source == stalled.sourceURL { observation.record(authority) }
                return HLSMediaGraphAssembler(sourceURL: source, applicationLedger: ledger,
                    graph: SystemHLSDeliveryGraph(authority: authority))
            }))
        try await withProductionMediaController(factory: factory) { controller, registry, factory, _ in
            let play = Task { await controller.play(.init(sourceProfileID: UUID(), channelID: "cancel-stalled-prefix",
                streamURL: stalled.sourceURL, title: "Stalled prefix")) }
            _ = try await waitUntilBackendCondition(timeout: .seconds(10), pollInterval: .milliseconds(5)) {
                observation.waiting
            }
            XCTAssertTrue(observation.waiting, "Hold the real graph before any playable publication")
            let original = factory.backend?.identity
            XCTAssertNotNil(original, "The production factory has allocated the real SystemAVPlayerDriver")
            XCTAssertNil(factory.backend?.outputItemGeneration, "No prefix may install an item")
            let stopSignal = HLSBackendAsyncSignal()
            let stop = Task { await controller.stop(); stopSignal.signal() }
            let finished = await stopSignal.wait(timeout: .seconds(3))
            XCTAssertTrue(finished, "Stop must cancel and join the real prefix wait without source EOF")
            XCTAssertFalse(stalled.hasSentSourceEOF)
            // Only bound a failed RED after its cancellation assertion. Do not
            // release source readiness on the passing cancellation path.
            if !finished { stalled.stop() }
            await play.value
            await stop.value
            await registry.joinOwnedTerminalCleanup()
            XCTAssertNil(registry.outputResourceContextSnapshot())
            XCTAssertNil(factory.backend, "No test-owned backend alias may keep driver admission alive")
            guard finished else { return }

            let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "different-after-prefix-cancel",
                streamURL: next.source, title: "Different channel")
            await controller.play(request)
            let state = await controller.currentStateForTesting
            XCTAssertEqual(state, .playing(request))
            XCTAssertNotNil(factory.backend)
            XCTAssertNotEqual(factory.backend?.identity, original,
                "A new production backend must pass real process-wide driver admission")
            XCTAssertTrue(registry.outputResourceContextSnapshot()?.prepared ?? false)
        }
    }

    func testProductionDefaultLargeH264IDRsPreserveThreeGOPsAndSourceAAC44100() async throws {
        let probe = try await exerciseProductionLargeIDRFixture(
            named: "homepod-large-idr-h264-1080p30-aac44100.mp4",
            codec: .h264, width: 1_920, height: 1_080, frameRate: 30,
            audioRate: 44_100, minimumIDRBytes: 600_000)
        try await assertLargeIDRNativeOwnersRetired(probe)
    }

    func testProductionDefaultLargeHEVCMain10HLGIDRsPreserveThreeGOPs() async throws {
        let probe = try await exerciseProductionLargeIDRFixture(
            named: "homepod-large-idr-hevc-hlg-2160p50-aac48000.mp4",
            codec: .hevc, width: 3_840, height: 2_160, frameRate: 50,
            audioRate: 48_000, minimumIDRBytes: 500_000)
        try await assertLargeIDRNativeOwnersRetired(probe)
    }

    func testSyntheticAACRawOrdinalsRejectChangedPayloadAndClockDrift() throws {
        let duration = ExactMediaTime(value: 1_024, timescale: 44_100)
        let first = SyntheticRawMediaSample(start: .init(value: 10, timescale: 1), duration: duration,
            size: 1, digest: Data(SHA256.hash(data: Data([0x21]))))
        let second = SyntheticRawMediaSample(start: try first.start.adding(duration), duration: duration,
            size: 1, digest: Data(SHA256.hash(data: Data([0x22]))))
        func reader(_ sample: SyntheticRawMediaSample, pts: ExactMediaTime) -> SyntheticReaderByteTiming.ReaderSample {
            .init(size: sample.size, digest: sample.digest, pts: pts.cmTime, duration: sample.duration.cmTime)
        }
        var exact = SyntheticReaderByteTiming()
        try exact.observe(raw: first, reader: reader(first, pts: .init(value: 0, timescale: 1)))
        try exact.observe(raw: second, reader: reader(second, pts: duration))
        XCTAssertEqual(exact.frames, 2, "The complete reader may use a different constant time origin")
        var changedPayload = SyntheticReaderByteTiming()
        XCTAssertThrowsError(try changedPayload.observe(raw: first,
            reader: reader(second, pts: .init(value: 0, timescale: 1))))
        var droppedHead = SyntheticReaderByteTiming()
        XCTAssertThrowsError(try droppedHead.observe(raw: first, reader: reader(second, pts: duration)))
        var shifted = SyntheticReaderByteTiming()
        try shifted.observe(raw: first, reader: reader(first, pts: .init(value: 0, timescale: 1)))
        XCTAssertThrowsError(try shifted.observe(raw: second, reader: reader(second,
            pts: duration.adding(.init(value: 1, timescale: 44_100)))))
        var duplicate = SyntheticReaderByteTiming()
        try duplicate.observe(raw: first, reader: reader(first, pts: .init(value: 0, timescale: 1)))
        XCTAssertThrowsError(try duplicate.observe(raw: second, reader: reader(first, pts: duration)))
        let repeatedPayload = SyntheticRawMediaSample(start: second.start, duration: duration,
            size: first.size, digest: first.digest)
        var repeatedTiming = SyntheticReaderByteTiming()
        try repeatedTiming.observe(raw: first, reader: reader(first, pts: .init(value: 0, timescale: 1)))
        XCTAssertThrowsError(try repeatedTiming.observe(raw: repeatedPayload,
            reader: reader(first, pts: .init(value: 0, timescale: 1))),
            "Identical payloads cannot select a different sample ordinal or conceal repeated PTS")
    }

    func testSyntheticVideoCoordinateProofRequiresEveryRawOrdinalAndEndpoint() throws {
        let start = ExactMediaTime(value: 10, timescale: 1)
        let duration = ExactMediaTime(value: 1, timescale: 30)
        let digest = Data(SHA256.hash(data: Data([1, 2, 3, 4])))
        let first = SyntheticRawMediaSample(start: start, duration: duration, size: 4, digest: digest)
        // Repeated genuine payloads are allowed, but never choose their own ordinal.
        let second = SyntheticRawMediaSample(start: try start.adding(duration), duration: duration,
            size: 4, digest: digest)
        let end = try second.start.adding(duration)
        func reader(_ pts: ExactMediaTime, size: Int = 4, hash: Data? = nil,
                    length: ExactMediaTime? = nil) -> SyntheticReaderByteTiming.ReaderSample {
            .init(size: size, digest: hash ?? digest, pts: pts.cmTime, duration: (length ?? duration).cmTime)
        }
        func firstObserved() throws -> SyntheticReaderByteTiming {
            var result = SyntheticReaderByteTiming()
            try result.observe(raw: first, reader: reader(.init(value: 0, timescale: 1)))
            return result
        }
        var proof = try firstObserved()
        XCTAssertThrowsError(try proof.coverage(expectedSamples: 2, rawStart: start, rawEnd: end),
            "A first-sample translation cannot authorize endpoint mapping")
        try proof.observe(raw: second, reader: reader(duration))
        let mapping = try proof.coverage(expectedSamples: 2, rawStart: start, rawEnd: end)
        XCTAssertEqual(try mapping.presentationTime(forRawTime: start), .init(value: 0, timescale: 1))
        XCTAssertEqual(try mapping.presentationTime(forRawTime: second.start), duration)
        XCTAssertEqual(try mapping.presentationTime(forRawTime: end), try duration.adding(duration))
        try mapping.requirePresentationTime(duration, forRawTime: second.start)
        XCTAssertThrowsError(try mapping.requirePresentationTime(
            duration.adding(.init(value: 1, timescale: 720_000)), forRawTime: second.start),
            "A shifted interior decoded frame must fail the completed compressed mapping")
        XCTAssertThrowsError(try mapping.requirePresentationTime(second.start, forRawTime: second.start),
            "Decoded output cannot select its own independent constant offset")
        XCTAssertThrowsError(try mapping.presentationTime(forRawTime: start.subtracting(duration)))
        XCTAssertThrowsError(try mapping.presentationTime(forRawTime: end.adding(duration)))
        XCTAssertThrowsError(try proof.coverage(expectedSamples: 1, rawStart: start, rawEnd: end))
        XCTAssertThrowsError(try proof.coverage(expectedSamples: 2, rawStart: second.start, rawEnd: end))
        XCTAssertThrowsError(try proof.coverage(expectedSamples: 2, rawStart: start, rawEnd: second.start))
        for fault in [reader(.init(value: 0, timescale: 1)),
                      reader(try duration.adding(.init(value: 1, timescale: 720_000))),
                      reader(duration, size: 3),
                      reader(duration, hash: Data(SHA256.hash(data: Data([4, 3, 2, 1])))),
                      reader(duration, length: .init(value: 1, timescale: 50))] {
            var invalid = try firstObserved()
            XCTAssertThrowsError(try invalid.observe(raw: second, reader: fault),
                "Duplicate, drifting, resized, changed or shortened samples must fail")
        }
        var rawReorder = try firstObserved()
        XCTAssertThrowsError(try rawReorder.observe(raw: first, reader: reader(duration)))
        var extra = proof
        let third = SyntheticRawMediaSample(start: end, duration: duration, size: 4, digest: digest)
        try extra.observe(raw: third, reader: reader(try duration.adding(duration)))
        XCTAssertThrowsError(try extra.coverage(expectedSamples: 2, rawStart: start, rawEnd: end))
    }

    func testSyntheticVideoFragmentSamplesRequireExactDurationsOffsetsAndPayloadCoverage() throws {
        func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func box(_ name: String, _ payload: Data) -> Data {
            word(UInt32(payload.count + 8)) + Data(name.utf8) + payload
        }
        let tkhd = box("tkhd", word(0) + Data(count: 8) + word(1) + Data(count: 68))
        let mdhd = box("mdhd", word(0) + Data(count: 8) + word(720_000) + Data(count: 8))
        let trex = box("trex", word(0) + word(1) + word(1) + word(24_000) + word(4) + word(0))
        let initialization = box("moov", box("trak", tkhd + box("mdia", mdhd)) + box("mvex", trex))
        func fragment(duration: UInt32 = 24_000, size: UInt32 = 4, composition: UInt32 = 0,
                      offsetAdjustment: Int32 = 0, count: UInt32 = 2,
                      payload: Data = Data([1, 2, 3, 4, 5, 6, 7, 8]), useDefaults: Bool = false,
                      headerDuration: UInt32? = nil, headerSize: UInt32? = nil,
                      secondDuration: UInt32? = nil) -> Data {
            let headerFlags: UInt32 = 0x020000 | (headerDuration == nil ? 0 : 8) | (headerSize == nil ? 0 : 0x10)
            let tfhd = box("tfhd", word(headerFlags) + word(1) +
                (headerDuration.map { word($0) } ?? Data()) + (headerSize.map { word($0) } ?? Data()))
            let tfdt = box("tfdt", word(0) + word(7_200_000))
            func moof(_ offset: Int32) -> Data {
                let entries = useDefaults ? Data() :
                    word(duration) + word(size) + word(composition) + word(secondDuration ?? duration) + word(size) + word(composition)
                let trun = box("trun", word(useDefaults ? 1 : 0x000b01) + word(count) +
                    word(UInt32(bitPattern: offset)) + entries)
                return box("moof", box("mfhd", word(0) + word(1)) + box("traf", tfhd + tfdt + trun))
            }
            return moof(Int32(moof(0).count + 8) + offsetAdjustment) + box("mdat", payload)
        }
        func samples(_ bytes: Data) throws -> [SyntheticRawMediaSample] {
            try SyntheticAACFragmentInspector.unreorderedSamples(initialization: initialization, media: bytes,
                timescale: 720_000, maximumSamples: 2)
        }
        for defaults in [false, true] {
            let actual = try samples(fragment(useDefaults: defaults))
            XCTAssertEqual(actual.count, 2)
            XCTAssertEqual(actual.map(\.duration), [.init(value: 1, timescale: 30), .init(value: 1, timescale: 30)])
            XCTAssertEqual(actual[0].start, .init(value: 10, timescale: 1))
            XCTAssertEqual(actual[1].start, .init(value: 301, timescale: 30))
            XCTAssertEqual(actual.map(\.size), [4, 4])
            XCTAssertEqual(actual[0].digest, Data(SHA256.hash(data: Data([1, 2, 3, 4]))))
            XCTAssertEqual(actual[1].digest, Data(SHA256.hash(data: Data([5, 6, 7, 8]))))
        }
        let headerDefaults = try samples(fragment(useDefaults: true, headerDuration: 12_000))
        XCTAssertEqual(headerDefaults.map(\.duration), [.init(value: 1, timescale: 60), .init(value: 1, timescale: 60)])
        let runOverrides = try samples(fragment(headerDuration: 12_000, headerSize: 3))
        XCTAssertEqual(runOverrides.map(\.duration), [.init(value: 1, timescale: 30), .init(value: 1, timescale: 30)])
        XCTAssertEqual(runOverrides.map(\.size), [4, 4])
        let compensated = try samples(fragment(duration: 23_999, secondDuration: 24_001))
        XCTAssertEqual(try compensated[0].duration.adding(compensated[1].duration), .init(value: 1, timescale: 15))
        var timing = SyntheticReaderByteTiming()
        XCTAssertThrowsError(try timing.observe(raw: compensated[0], reader: .init(size: 4,
            digest: compensated[0].digest, pts: .zero, duration: CMTime(value: 1, timescale: 30))),
            "Compensating native duration changes must not hide behind the same total endpoint")
        for bytes in [fragment(duration: 0), fragment(size: 0), fragment(composition: 1),
                      fragment(composition: UInt32.max), fragment(offsetAdjustment: 1),
                      fragment(offsetAdjustment: -1), fragment(count: 3), fragment(count: 1),
                      fragment(useDefaults: true, headerDuration: 0), fragment(useDefaults: true, headerSize: 3),
                      fragment(payload: Data([1, 2, 3, 4, 5, 6, 7])),
                      fragment(payload: Data([1, 2, 3, 4, 5, 6, 7, 8, 9])), fragment() + box("mdat", Data())] {
            XCTAssertThrowsError(try samples(bytes),
                "Malformed duration, CTS, ordinal, data offset or incomplete mdat coverage must fail")
        }
    }

    func testSyntheticAACSilenceMeterDetectsOffsetTwentyOneMillisecondMute() throws {
        let frameCount = 48_000
        var samples = [Float](repeating: 0.1, count: frameCount * 2)
        func measure(_ values: [Float], leading: Int? = nil) throws -> SyntheticAACPCMStatistics {
            let bytes = values.withUnsafeBytes { Data($0) }
            let sample = try PCMSampleBufferBuilder.make(bytes: bytes, frameCount: frameCount,
                sampleRate: 48_000, channels: 2, channelOrder: .native,
                channelLayoutMask: 0x3, presentationTimeStamp: .zero)
            var statistics = SyntheticAACPCMStatistics(startupLeadingFrames: leading)
            try statistics.consume(sample)
            return statistics
        }
        XCTAssertEqual(try measure(samples).silentShortWindows, 0)
        // 266 ms is deliberately offset from both 5 ms and 100 ms bucket edges.
        for index in (12_768 * 2)..<((12_768 + 1_008) * 2) { samples[index] = 0 }
        let muted = try measure(samples)
        XCTAssertEqual(muted.silentWindows, 0, "The coarse meter alone misses this mute")
        XCTAssertGreaterThanOrEqual(muted.silentShortWindows, 3)
        var padded = [Float](repeating: 0.1, count: frameCount * 2)
        for index in ((frameCount - 1_008) * 2)..<(frameCount * 2) { padded[index] = 0 }
        XCTAssertEqual(try measure(padded).silentShortWindows, 0,
            "Padding at the actual EOF must not be classified as an interior mute")
        // A startup-only mute was invisible to the old interior meter. Use an
        // arbitrary non-bucket-aligned prime count so the meter follows raw
        // ordinals relative to the actual leading trim, not a guessed 44 ms.
        let leading = 1_057
        var startup = [Float](repeating: 0.1, count: frameCount * 2)
        for index in 0..<(leading * 2) { startup[index] = 0 }
        let intact = try measure(startup, leading: leading)
        XCTAssertEqual(intact.checkedStartupWindows, 19)
        XCTAssertEqual(intact.silentStartupWindows, 0)
        for index in (leading * 2)..<((leading + 615) * 2) { startup[index] = 0 }
        let droppedCrossing = try measure(startup, leading: leading)
        XCTAssertEqual(droppedCrossing.silentShortWindows, 0)
        XCTAssertGreaterThan(droppedCrossing.silentStartupWindows, 0,
            "A missing 12.8 ms crossing-AU remainder must fail startup coverage")
    }

    func testSyntheticHLG50AC3OriginalAACFragmentsDecodeContinuously() async throws {
        let file = try requireMandatoryOrLocalSkippableGeneratedFixture(
            named: "synthetic-hlg50-ac3-64s.ts",
            subdirectory: "Video",
            mandatoryMessage: "Generate the mandatory synthetic fixture with Scripts/generate-homepod-audio-diagnostic-fixture.py before running this regression")
        // Initialize the permanent resource-ledger bootstrap charge before
        // measuring graph-owned allocations against the application baseline.
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let baseline = HLSDeliveryApplicationChargeLedger.shared.chargedBytes
        let probe = HLSWriterAcceptanceProbe()
        var failure: (any Error)?
        do { try await exerciseSyntheticAC3CompatibleTransition(file: file, probe: probe) }
        catch { failure = error }
        try await assertLargeIDRNativeOwnersRetired(probe)
        _ = try await waitUntilBackendCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
            HLSDeliveryApplicationChargeLedger.shared.chargedBytes <= baseline
                && PlaybackResourceContextLedger.shared.chargedBytes <= resourceBaseline
        }
        XCTAssertLessThanOrEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, baseline,
            "The production shared ledger must release the owned source and every graph tail")
        XCTAssertLessThanOrEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline,
            "The production resource ledger must release every graph-owned allocation")
        if let failure { throw failure }
    }

    func testProductionInterlacedGraphUsesYADIF2xAndFailsClosedWithoutHardwareEncoder()
        async throws {
        let fixture = try makeProductionFixture(named: "task22-interlaced-h264-mp2-16s.ts")
        defer { fixture.server?.stop() }
        let source = fixture.source
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_004)
        let authority = try SystemHLSMediaGraphAuthority(lifecycle: lifecycle)
        let assembler = HLSMediaGraphAssembler(
            sourceURL: source,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            graph: SystemHLSDeliveryGraph(authority: authority))

        #if targetEnvironment(simulator)
        do {
            _ = try await assembler.startUntilPlayablePrefix()
            XCTFail("模拟器不能签发真实 VT 硬件编码证明")
        } catch {
            let diagnostic = try XCTUnwrap(error as? ErrorDiagnosticSnapshot, String(reflecting: error))
            XCTAssertTrue(diagnostic.summary.contains("VTVideoEncoderFailure"), diagnostic.summary)
            XCTAssertEqual(diagnostic, authority.failureDiagnostic)
        }
        XCTAssertNotNil(authority.failureDescriptionForDiagnostics)
        XCTAssertEqual(assembler.currentPhase, .retired)
        #else
        let replacement: AVPlayerItemReplacementBundle
        do {
            replacement = try await assembler.startUntilPlayablePrefix()
        } catch {
            XCTFail("真机隔行生产图失败：\(authority.failureDescriptionForDiagnostics ?? String(reflecting: error))")
            return
        }
        XCTAssertNotEqual(replacement.request.itemURL, source)
        XCTAssertEqual(replacement.mediaInformation, PlaybackMediaInformation(
            width: 1_920, height: 1_080, scanMode: .interlaced,
            sourceFrameRate: MediaRational(num: 25, den: 1), outputFrameRate: 50,
            isSmoothMotionEnhanced: true).withAirPlayOutputMode(.mixedTranscode))
        let finished = await authority.finishAllTracksAtNaturalEOF()
        XCTAssertTrue(
            finished,
            "真机隔行自然 EOF 未闭合：\(authority.failureDescriptionForDiagnostics ?? "无错误描述")")
        let retired = await assembler.retireAndAwaitReceipt()
        XCTAssertTrue(retired)
        #endif
    }
}
