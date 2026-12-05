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

@MainActor

final class AVPlayerDriverAndLoadedRangeTests: AVPlayerItemCoordinatorTestCase {
    func testSystemPlaybackClockReadRejectsForeignPhysicalItemBeforeReadingTime() throws {
        let player = Task21PausedTimePlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_103),
            itemGeneration: 1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-progress-observation.m3u8"), identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        let chargedBytes = PlaybackResourceContextLedger.shared.chargedBytes
        let callbacks = AVPlayerSDKCallbackLease.occupiedCount
        player.observedPausedTime = CMTime(value: 336_001, timescale: 48_000)
        XCTAssertEqual(driver.playbackTime(item: item), ExactMediaTime(value: 336_001, timescale: 48_000))
        player.observedPausedTime = .indefinite
        XCTAssertNil(driver.playbackTime(item: item))
        XCTAssertEqual(driver.playbackClockObservation(item: item), .currentItem(nil))
        let reads = player.pausedTimeReadCount
        XCTAssertNil(driver.playbackTime(item: Task21Fixtures.staleGenerationItem(from: item)))
        player.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/tmp/new-progress-item.m3u8")))
        XCTAssertNil(driver.playbackTime(item: item))
        XCTAssertEqual(driver.playbackClockObservation(item: item), .staleItem)
        XCTAssertEqual(player.pausedTimeReadCount, reads)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, chargedBytes)
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbacks,
            "Direct progress reads must not allocate an SDK periodic observer")
        XCTAssertEqual(driver.fixedTimerCount, 0)
    }

    func testTVOS27InitialPreparationStaysConnectedUntilActualSuspension() async throws {
        try await withConnectedPlayerLifecycleHarness { harness in
            _ = try await harness.prepare()
            XCTAssertEqual(harness.driver.audioConnectionChanges, [],
                           "Connected rate-zero preparation must not insert an early disconnect")
            XCTAssertEqual(harness.driver.readyConnectionStates, [false])
            XCTAssertFalse(harness.driver.systemAudioDisconnected)
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertEqual(harness.driver.playCallCount, 0)
            _ = try await harness.activate()
            XCTAssertEqual(harness.driver.audioConnectionChanges, [],
                           "The first signed activation must not reconnect an already connected player")
            XCTAssertFalse(harness.driver.playedWhileDisconnected)
            XCTAssertEqual(harness.driver.playCallCount, 1)
            _ = try await harness.stop()
            XCTAssertEqual(harness.driver.audioConnectionChanges, [true])
            XCTAssertTrue(harness.driver.systemAudioDisconnected)
        }
    }

    func testTVOS27ReusedDisconnectedPlayerReconnectsBeforeInitialReadiness() async throws {
        try await withConnectedPlayerLifecycleHarness { harness in
            // A previous item's real suspension can leave the reused player
            // disconnected. The new preparation must settle connection first.
            harness.driver.systemAudioDisconnected = true
            _ = try await harness.prepare()
            XCTAssertEqual(harness.driver.audioConnectionChanges, [false])
            XCTAssertEqual(harness.driver.readyConnectionStates, [false])
            XCTAssertFalse(harness.driver.systemAudioDisconnected)
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertEqual(harness.driver.playCallCount, 0)
        }
    }

    func testTVOS27StopWaitsForPhysicalDisconnectBeforeReceipt() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        _ = try await harness.activate()
        harness.driver.holdAudioConnectionCompletion = true
        let stopping = Task { try await harness.stop() }
        guard await harness.driver.waitForHeldAudioConnection() else {
            XCTFail("The coordinator never requested the physical connection transition")
            return
        }
        XCTAssertFalse(harness.driver.systemAudioDisconnected)
        XCTAssertNil(harness.backend.quiescenceReceipt)
        harness.driver.releaseAudioConnection()
        let receipt = try await stopping.value
        XCTAssertTrue(harness.driver.systemAudioDisconnected)
        XCTAssertTrue(harness.coordinator.accept(receipt))
    }

    func testTVOS27DisconnectCallbackWithoutDisconnectedStateCannotSignReceipt() async throws {
        try await withOwnedStopFailureHarness { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            harness.driver.ignoreDisconnectStateChange = true
            let stopping = Task { try await harness.stop() }
            defer { harness.backend.allowRetirementCompletion(); stopping.cancel() }
            let retiring = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
            XCTAssertTrue(retiring, "The failed physical disconnect must enter its original retirement")
            XCTAssertEqual(harness.backend.lastError as? AVPlayerItemCoordinatorFailure,
                           .systemAudioConnectionNotConfirmed)
            harness.backend.allowRetirementCompletion()
            await XCTAssertThrowsErrorAsync(try await stopping.value)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertNil(harness.backend.lastRetiredEpoch)
            XCTAssertFalse(harness.driver.systemAudioDisconnected)
        }
    }

    func testTVOS27ReconnectDuringDirectPauseReadCannotSignReceipt() async throws {
        try await withOwnedStopFailureHarness { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            let priorReads = harness.driver.directStateCallCount
            harness.driver.holdDirectPausedRead = true
            let stopping = Task { try await harness.stop() }
            defer {
                harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
                harness.backend.allowRetirementCompletion()
                stopping.cancel()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while harness.driver.directStateCallCount == priorReads,
                  ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertGreaterThan(harness.driver.directStateCallCount, priorReads)
            // Simulate a changed physical state at the final async proof boundary.
            harness.driver.systemAudioDisconnected = false
            harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
            let retiring = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
            XCTAssertTrue(retiring, "The changed direct pause proof must enter its original retirement")
            XCTAssertEqual(harness.backend.lastError as? AVPlayerItemCoordinatorFailure,
                           .directPauseNotConfirmed)
            harness.backend.allowRetirementCompletion()
            await XCTAssertThrowsErrorAsync(try await stopping.value)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertNil(harness.backend.lastRetiredEpoch)
        }
    }

    func testTVOS27CancelledResumeReconnectSettlesBeforeStopAndCannotPlayAgain() async throws {
        try await withConnectedPlayerLifecycleHarness { harness in
            let prepared = try await harness.prepare()
            harness.driver.observedPausedTime = prepared.identity.playerItemTime.cmTime
            _ = try await harness.activate()
            _ = try await harness.stop()
            let firstOwner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertTrue(harness.graph.registry.finishOutputPause(owner: firstOwner))
            harness.driver.holdAudioConnectionCompletion = true
            let activation = Task { try await harness.resumeThroughRegistry() }
            guard await harness.driver.waitForHeldAudioConnection() else {
                XCTFail("The coordinator never requested the physical connection transition")
                return
            }
            let stopping = Task { try await harness.stop(strongerReason: true) }
            let stopDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while harness.graph.registry.outputResourceContextSnapshot()?.owner == nil,
                  ContinuousClock.now < stopDeadline { await Task.yield() }
            XCTAssertNotNil(harness.graph.registry.outputResourceContextSnapshot()?.owner,
                "Revoke the activation before releasing the delayed connection callback")
            XCTAssertEqual(harness.driver.playCallCount, 1)
            harness.driver.holdAudioConnectionCompletion = false
            harness.driver.releaseAudioConnection()
            _ = try? await activation.value
            _ = try await stopping.value
            XCTAssertEqual(harness.driver.playCallCount, 1)
            XCTAssertTrue(harness.driver.systemAudioDisconnected)
        }
    }

    func testTVOS27FailedPreparationRetainsInstalledOwnerUntilPhysicalRetirement() async throws {
        for failsDuringInstallation in [false, true] {
            let forwarding = Task27HLSBackendForwarder()
            let graph = try OutputGraphFixture(backendObject: forwarding)
            let fixture = try await Task21HarnessAuthorityFixture.make(
                lifecycle: graph.lifecycle, audioOnly: false)
            let transport = Task21LogTransportOwner(fixture: fixture)
            defer { fixture.shutdown() }
            let driver = Task21FakeDriver()
            driver.prepareMutation = .readyTimeout
            driver.failAccessLogObservation = failsDuringInstallation
            let coordinator = try AVPlayerItemCoordinator(driver: driver,
                evidenceSource: fixture.source,
                backendPublicationReplacementAuthoritySlot:
                    forwarding.backendPublicationReplacementAuthoritySlot)
            let replacement = AVPlayerItemReplacementBundle(
                request: fixture.request, evidenceSource: fixture.source)
            let builder = Task27FixedHLSBundleBuilder(replacement: replacement)
            let backend = HLSAVPlayerPlaybackBackend(identity: graph.lifecycle.backendIdentity,
                coordinator: coordinator, bundleBuilder: builder,
                replacementSlot: forwarding.backendPublicationReplacementAuthoritySlot)
            forwarding.attach(backend)
            var operationError: (any Error)?
            do {
                let prepare = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
                XCTAssertTrue(graph.registry.startOutputPrepareOperation(prepare))
                _ = await graph.registry.joinOutputBackendOperation(prepare)
                XCTAssertEqual(backend.outputItemGeneration, fixture.request.item.itemGeneration,
                    "An installed failed item must retain its bundle and coordinator cleanup owner")
            } catch { operationError = error }
            var cleanupError: (any Error)?
            do {
                let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
                let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
                    reason: .stop, at: graph.registry.clock.nowNanoseconds, teardown: true))
                let receiver = Task21FinalEOSCleanupReceiver(registry: graph.registry, audioLane: graph.lane)
                let started = graph.registry.startOwnedTerminalCleanup(owner: owner, receiver: receiver,
                    terminalState: .stopped)
                XCTAssertTrue(started, "A .stop owner must run the original owned terminal cleanup")
                await graph.registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
                try receiver.result()
                XCTAssertNil(graph.registry.outputResourceContextSnapshot())
                XCTAssertNil(graph.registry.ownedResourceSnapshot())
                XCTAssertNil(graph.registry.cleanupReservationSnapshot())
                XCTAssertNil(driver.currentItemIdentity)
                XCTAssertTrue(driver.systemAudioDisconnected)
            } catch { cleanupError = error }
            do { try await transport.retire() }
            catch {
                XCTFail("Failed-preparation transport did not drain: \(error)")
                throw operationError ?? cleanupError ?? error
            }
            if let cleanupError {
                if let operationError {
                    XCTFail("Failed-preparation terminal cleanup also failed: \(cleanupError)")
                    throw operationError
                }
                throw cleanupError
            }
            if let operationError { throw operationError }
        }
    }

    func testTVOS27SystemDriverRebindsObserverAfterPauseAndRejectsOldActivation() async throws {
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_120),
            itemGeneration: 1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-observer-resume.m3u8"), identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        let first = ActivationEpoch(outputLifecycleEpoch: item.outputLifecycleEpoch,
            audioAdmissionFenceRevision: 0, activationNonce: 1)
        let second = ActivationEpoch(outputLifecycleEpoch: item.outputLifecycleEpoch,
            audioAdmissionFenceRevision: 0, activationNonce: 2)
        var delivered: [ActivationEpoch] = []
        try driver.installTimeControlStatusRelay(item: item, activation: first) {
            _, _, activation in delivered.append(activation)
        }
        driver.eventHub.receive(.playing, item: item, activation: first)
        driver.pause(item: item)
        try await driver.setDisconnectedFromSystemAudio(true, item: item)
        try driver.installTimeControlStatusRelay(item: item, activation: second) {
            _, _, activation in delivered.append(activation)
        }
        driver.eventHub.receive(.playing, item: item, activation: first)
        driver.eventHub.receive(.waitingToPlayAtSpecifiedRate, item: item, activation: second)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertFalse(delivered.contains(first), "An old queued status must not be relabelled on resume")
        XCTAssertTrue(delivered.contains(second))
    }

    func testTVOS27RawDriverRejectsMissingAlternativeGroupWithoutInferringAudioSelection()
        async throws {
        let progress = NativeAudibleSelectionProgressProbe()
        defer { progress.stop() }
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_122),
            audioOnly: true)
        defer { fixture.shutdown() }
        progress.mark("driver")
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        progress.driver = driver
        let item = fixture.request.item
        try driver.install(url: fixture.request.itemURL, identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        var operationError: (any Error)?
        do {
            progress.mark("connect")
            try await driver.setDisconnectedFromSystemAudio(false, item: item)
            progress.mark("ready")
            let ready = try await driver.waitUntilReady(item: item)
            XCTAssertEqual(ready, item)
            let physical = try XCTUnwrap(driver.player.currentItem)
            progress.mark("audible-group")
            let group = try await physical.asset.loadMediaSelectionGroup(for: .audible)
            print("NATIVE_AUDIBLE_GROUP present=\(group != nil) optionCount=\(group?.options.count ?? 0)")
            progress.mark("audio-tracks")
            let tracks = try await physical.asset.loadTracks(withMediaType: .audio)
            print("NATIVE_AUDIBLE_SELECTION groupPresent=\(group != nil) optionCount=\(group?.options.count ?? 0) audioTrackCount=\(tracks.count)")
            progress.mark("item-tracks")
            do {
                // HLS item tracks can differ from its source asset's metadata.
                // Inspect a bounded snapshot without selecting, enabling, or playing it.
                let itemTracks = physical.tracks
                let selection = fixture.source.currentAudioSelectionCapability(
                    itemURL: fixture.request.itemURL, item: item,
                    publicationSequence: fixture.request.publicationSequence)
                let direct = fixture.request.directAudioOnlyRendition
                print("NATIVE_AUDIBLE_AUTHORITY direct=\(direct != nil) "
                    + "requirements=\(fixture.request.audioParticipants.count) "
                    + "selectionPresent=\(selection != nil) "
                    + "selectionMatchesDirect=\(selection?.renditionIdentity == direct) "
                    + "selectionMatchesItem=\(selection?.outputLifecycleEpoch == item.outputLifecycleEpoch && selection?.itemGeneration == item.itemGeneration)")
                print("NATIVE_AUDIBLE_ITEM_TRACKS count=\(itemTracks.count) "
                    + "enabled=\(itemTracks.filter(\.isEnabled).count) "
                    + "missingAssetTrack=\(itemTracks.filter { $0.assetTrack == nil }.count) "
                    + "sameItem=\(driver.player.currentItem === physical) status=\(physical.status.rawValue)")
                for (index, itemTrack) in itemTracks.prefix(4).enumerated() {
                    guard let assetTrack = itemTrack.assetTrack else { continue }
                    print("NATIVE_AUDIBLE_ITEM_TRACK index=\(index) "
                        + "mediaType=\(assetTrack.mediaType.rawValue) enabled=\(itemTrack.isEnabled)")
                    do {
                        let (playable, formats) = try await assetTrack.load(
                            .isPlayable, .formatDescriptions)
                        print("NATIVE_AUDIBLE_ITEM_FORMAT index=\(index) "
                            + "playable=\(playable) formatCount=\(formats.count)")
                        for format in formats.prefix(2) {
                            let audio = CMFormatDescriptionGetMediaType(format) == kCMMediaType_Audio
                                ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : nil
                            print("NATIVE_AUDIBLE_FORMAT index=\(index) "
                                + "subtype=\(CMFormatDescriptionGetMediaSubType(format)) "
                                + "sampleRate=\(audio?.pointee.mSampleRate ?? 0) "
                                + "channels=\(audio?.pointee.mChannelsPerFrame ?? 0)")
                        }
                    } catch {
                        let failure = error as NSError
                        print("NATIVE_AUDIBLE_ITEM_FORMAT_FAILED index=\(index) "
                            + "domain=\(failure.domain) code=\(failure.code)")
                    }
                }
            }
            XCTAssertNil(group, "the direct media-playlist fixture must exercise no alternative group")

            progress.mark("production-selection")
            await XCTAssertThrowsErrorAsync(try await driver.selectAudibleMedia(item: item)) {
                XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .insufficientCoverage)
            }
            progress.mark("complete")

            XCTAssertTrue(driver.player.currentItem === physical)
            XCTAssertEqual(driver.rate, 0)
            XCTAssertFalse(driver.disconnectedFromSystemAudio)
        } catch { operationError = error }
        driver.cancelPendingPrerolls(item: item)
        driver.pause(item: item)
        do {
            try await driver.setDisconnectedFromSystemAudio(true, item: item)
        } catch {
            if let operationError {
                XCTFail("Native selection cleanup also failed: \(error)")
                throw operationError
            }
            throw error
        }
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        if let operationError { throw operationError }
    }

    func testTVOS27SystemDriverWaitsForNativeConnectionState() async throws {
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_099),
            itemGeneration: 1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-native-connection-test.m3u8"),
            identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        try await driver.setDisconnectedFromSystemAudio(true, item: item)
        XCTAssertTrue(driver.player.disconnectedFromSystemAudio)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        try await driver.setDisconnectedFromSystemAudio(false, item: item)
        XCTAssertFalse(driver.player.disconnectedFromSystemAudio)
        XCTAssertFalse(driver.disconnectedFromSystemAudio)
        try await driver.setDisconnectedFromSystemAudio(true, item: item)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        let settled = try await driver.directState(item: item)
        XCTAssertEqual(settled.item, item)
        XCTAssertEqual(settled.rate, 0)
        XCTAssertEqual(settled.timeControlStatus, .paused)
    }

    func testTVOS27SettledConnectionDoesNotReserveAnotherSDKCallback() async throws {
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_100),
            itemGeneration: 1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-settled-connection.m3u8"),
                           identity: item)
        var leases: [AVPlayerSDKCallbackLease] = []
        defer {
            leases.removeAll()
            driver.replaceCurrentItemWithNil(item: item)
        }
        for _ in 0..<8 { leases.append(try driver.reserveSDKCallbackLease(.ready)) }
        let bytes = PlaybackResourceContextLedger.shared.chargedBytes
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 8)
        XCTAssertFalse(driver.player.disconnectedFromSystemAudio)

        try await driver.setDisconnectedFromSystemAudio(false, item: item)
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 8)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, bytes,
                       "An already settled connection must not allocate or hand off a native callback")
        let stale = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: item.outputLifecycleEpoch,
                                                itemGeneration: item.itemGeneration + 1)
        do {
            try await driver.setDisconnectedFromSystemAudio(false, item: stale)
            XCTFail("Idempotence must not bypass exact-item validation")
        } catch { XCTAssertEqual(error, .staleIdentity) }
        do {
            try await driver.setDisconnectedFromSystemAudio(true, item: item)
            XCTFail("A real connection change must still reserve its physical callback")
        } catch { XCTAssertEqual(error, .capacityExceeded) }
        XCTAssertFalse(driver.player.disconnectedFromSystemAudio)
    }

    func testTVOS27DirectStateContractRejectsHeldConnectionCompletion() async throws {
        // The Swift overlay setter cannot be overridden to hold a native
        // callback. Exercise the exact protocol contract with the existing
        // deterministic fake; native connection smoke covers settled reads.
        let driver = Task21FakeDriver()
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_101),
            itemGeneration: 1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-held-connection.m3u8"),
                           identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        driver.holdAudioConnectionCompletion = true
        let transition = Task { try await driver.setDisconnectedFromSystemAudio(true, item: item) }
        let hasHeldCompletion = await driver.waitForHeldAudioConnection()
        var operationError: (any Error)?
        do {
            XCTAssertTrue(hasHeldCompletion)
            guard hasHeldCompletion else {
                throw AVPlayerItemCoordinatorFailure.operationInFlight
            }
            // Model physical state reaching its target before the completion
            // resumes the original connection runner.
            driver.systemAudioDisconnected = true
            XCTAssertFalse(driver.disconnectedFromSystemAudio,
                           "The public projection must not certify an in-flight transition")
            do {
                _ = try await driver.directState(item: item)
                XCTFail("A paused scalar snapshot cannot certify an in-flight connection")
            } catch { XCTAssertEqual(error, .operationInFlight) }
            do {
                try await driver.setDisconnectedFromSystemAudio(true, item: item)
                XCTFail("Matching raw state must not bypass the in-flight guard")
            } catch { XCTAssertEqual(error, .operationInFlight) }
        } catch { operationError = error }
        // Release and join the original transition before detaching the item.
        driver.holdAudioConnectionCompletion = false
        driver.releaseAudioConnection()
        do { try await transition.value }
        catch {
            if let operationError {
                XCTFail("Joining the held connection also failed: \(error)")
                throw operationError
            }
            throw error
        }
        let settled = try await driver.directState(item: item)
        XCTAssertEqual(settled.item, item)
        XCTAssertEqual(settled.rate, 0)
        XCTAssertEqual(settled.timeControlStatus, .paused)
        XCTAssertTrue(driver.disconnectedFromSystemAudio)
        if let operationError { throw operationError }
    }

    func testSDKFixedStopStorageAndGapRejection() async throws {
        XCTAssertLessThanOrEqual(malloc_good_size(class_getInstanceSize(OutputPlayerStopTask.self)), 96,
                                "固定错误不能保留任意 Error 图")
        let harness = try await Task21Harness()
        harness.driver.returnGappedLoadedRangeFragments = true
        await XCTAssertThrowsErrorAsync(try await harness.prepare())
    }

    func testSDKLoadedEndpointScanPreservesUnrepresentableDurationAndRejectsGap() throws {
        let start = ExactMediaTime(value: 259_475_417, timescale: 1_000_000_000)
        let end = ExactMediaTime(value: 104, timescale: 375)
        XCTAssertThrowsError(try end.subtracting(start))
        func scan(_ ranges: [CMTimeRange], from first: CMTime, through last: CMTime) -> UInt32 {
            ranges.withUnsafeBufferPointer {
                VPScanLoadedIntervalBuffer($0.baseAddress, $0.count, first, last).code
            }
        }
        let complete = CMTimeRange(start: .zero, duration: end.cmTime)
        XCTAssertEqual(scan([complete], from: start.cmTime, through: end.cmTime), 0)
        let beforeEnd = try end.subtracting(ExactMediaTime(value: 1, timescale: 48_000))
        XCTAssertEqual(scan([.init(start: .zero, duration: beforeEnd.cmTime)],
            from: start.cmTime, through: end.cmTime), 1)
        let afterStart = try start.adding(ExactMediaTime(value: 1, timescale: 1_000_000_000))
        XCTAssertEqual(scan([.init(start: afterStart.cmTime, duration: CMTime(value: 1, timescale: 1))],
            from: start.cmTime, through: end.cmTime), 1)
        XCTAssertEqual(scan([complete], from: end.cmTime, through: end.cmTime), 3)
        XCTAssertEqual(scan([complete], from: end.cmTime, through: start.cmTime), 3)
        XCTAssertEqual(scan([complete, .invalid], from: start.cmTime, through: end.cmTime), 3)
        XCTAssertEqual(scan(Array(repeating: complete, count: 129),
            from: start.cmTime, through: end.cmTime), 2)
        let laterStart = ExactMediaTime(value: 10_259_475_417, timescale: 1_000_000_000)
        let laterEnd = try laterStart.adding(ExactMediaTime(value: 3, timescale: 1))
        XCTAssertEqual(scan([.init(start: laterStart.cmTime, duration: CMTime(value: 3, timescale: 1))],
            from: laterStart.cmTime, through: laterEnd.cmTime), 0)
    }

    func testSDKFixedRangeKernelBoundariesAndExactUnion() {
        func range(_ start: Int64, _ duration: Int64) -> CMTimeRange {
            CMTimeRange(start: CMTime(value: start, timescale: 1),
                        duration: CMTime(value: duration, timescale: 1))
        }
        func check(_ ranges: [CMTimeRange], _ requested: CMTimeRange, _ code: UInt32,
                   file: StaticString = #filePath, line: UInt = #line) {
            let result = ranges.withUnsafeBufferPointer {
                VPScanLoadedRangeBuffer($0.baseAddress, $0.count, requested)
            }
            XCTAssertEqual(result.code, code, file: file, line: line)
            XCTAssertEqual(result.count, UInt32(ranges.count), file: file, line: line)
        }
        // 0=覆盖，1=未覆盖，2=容量，3=非法时间。这里只测试同步扫描内核。
        check([], range(0, 3), 1)
        check([range(0, 3)], range(0, 3), 0)
        check(Array(repeating: range(0, 3), count: 128), range(0, 3), 0)
        check(Array(repeating: range(0, 3), count: 129), range(0, 3), 2)
        check([range(2, 1), range(0, 1), range(1, 1)], range(0, 3), 0)
        check([range(1, 2), range(0, 2), range(1, 2)], range(0, 3), 0)
        check([range(0, 1), range(2, 1)], range(0, 3), 1)
        check([range(0, 3)], range(1, 1), 0)
        check([range(0, 3)], range(3, 1), 1)
        check([range(1, 3)], range(0, 3), 1)
        check([range(0, 3), .invalid], range(0, 3), 3)
        check([range(-1, 4)], range(0, 3), 3)
        check([range(0, 0)], range(0, 3), 3)
        check([CMTimeRange(start: .indefinite, duration: CMTime(value: 3, timescale: 1))], range(0, 3), 3)
        check([CMTimeRange(start: CMTime(value: 0, timescale: 1, flags: .valid, epoch: 1),
                           duration: CMTime(value: 3, timescale: 1))], range(0, 3), 3)
        check([range(0, 3)], .invalid, 3)
        check([range(Int64.max, 1)], range(0, 3), 3)
    }

    func testSDKFixedReceiptRejectsIdentityAndRequestMutation() async throws {
        for mutation in 1...8 {
            let harness = try await Task21Harness()
            harness.driver.loadedReceiptMutation = mutation
            await XCTAssertThrowsErrorAsync(try await harness.prepare(), "固定覆盖身份变异 \(mutation)")
        }
    }

    /// A delivered SDK completion is insufficient for reuse of one prepaid
    /// operation slot. Each phase must release its physical callback closure
    /// without requiring a later native operation to make that release happen.
    func testTVOS27NativePreparationCallbackTailsRetireBeforeNextOperation() async throws {
        let testName = "native_callback_tails"
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0,
                       "Run this native diagnostic in a fresh process")
        guard AVPlayerSDKCallbackLease.occupiedCount == 0 else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_123),
            audioOnly: true)
        defer { fixture.shutdown() }
        let playhead = try await fixture.makePreparedPlayhead()
        let item = fixture.request.item
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        try driver.install(url: fixture.request.itemURL, identity: item)
        defer {
            driver.replaceCurrentItemWithNil(item: item)
            driver.removeObservers(item: item)
        }
        let requested = try FMP4PresentationRange(start: playhead.playerItemTime,
            duration: ExactMediaTime(value: 3, timescale: 1))
        var lastCompleted = "installed"
        @MainActor func requireReleasedTail(_ phase: String) async throws {
            let immediately = AVPlayerSDKCallbackLease.occupiedCount
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while AVPlayerSDKCallbackLease.occupiedCount != 0,
                  ContinuousClock.now < deadline {
                try Task.checkCancellation()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            let remaining = AVPlayerSDKCallbackLease.occupiedCount
            print("NATIVE_CALLBACK_TAIL test=\(testName) itemGeneration=\(item.itemGeneration) "
                + "seekNonce=\(playhead.seekNonce) stage=\(phase) immediate=\(immediately) "
                + "remaining=\(remaining) waiters=\(driver.activeWaiterCount) "
                + "rate=\(driver.rate) contextBytes=\(PlaybackResourceContextLedger.shared.chargedBytes)")
            XCTAssertEqual(remaining, 0,
                "The previous physical tail must retire before another SDK call: \(phase)")
            guard remaining == 0 else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
            XCTAssertEqual(driver.activeWaiterCount, 0)
            XCTAssertEqual(driver.rate, 0)
            lastCompleted = phase
        }

        var operationError: (any Error)?
        do {
            let ready = try await driver.waitUntilReady(item: item)
            XCTAssertEqual(ready, item)
            try await requireReleasedTail("ready")
            for pass in 0..<2 {
                if pass == 1 {
                    try await driver.setDisconnectedFromSystemAudio(true, item: item)
                    XCTAssertTrue(driver.disconnectedFromSystemAudio)
                    try await requireReleasedTail("disconnected")
                    try await driver.setDisconnectedFromSystemAudio(false, item: item)
                    XCTAssertFalse(driver.disconnectedFromSystemAudio)
                    try await requireReleasedTail("reconnected")
                }
                let sought = try await driver.seek(to: playhead.playerItemTime,
                    item: item, playhead: playhead)
                XCTAssertEqual(sought.actualTime, playhead.playerItemTime)
                try await requireReleasedTail("seek_\(pass)")
                let loaded = try await driver.waitForLoadedTimeRanges(
                    item: item, playhead: playhead, covering: ExactMediaInterval(requested))
                XCTAssertEqual(loaded, .init(item: item, playhead: playhead, requested: ExactMediaInterval(requested)))
                try await requireReleasedTail("loaded_\(pass)")
                let preroll = try await driver.preroll(item: item, playhead: playhead)
                XCTAssertTrue(preroll.succeeded)
                XCTAssertEqual(driver.pausedTime(item: item), playhead.playerItemTime)
                try await requireReleasedTail("preroll_\(pass)")
            }
        } catch {
            operationError = error
            print("NATIVE_CALLBACK_TAIL_FAILURE test=\(testName) lastCompleted=\(lastCompleted) "
                + "error=\(PlaybackErrorDiagnostics.snapshot(error)) callerCancelled=\(Task.isCancelled)")
        }

        do {
            driver.cancelPendingPrerolls(item: item)
            driver.pause(item: item)
            try await driver.setDisconnectedFromSystemAudio(true, item: item)
            XCTAssertTrue(driver.disconnectedFromSystemAudio)
            driver.replaceCurrentItemWithNil(item: item)
            driver.removeObservers(item: item)
            try await fixture.retireTransportAwaitingCompletion()
        } catch {
            print("NATIVE_CALLBACK_TAIL_CLEANUP_FAILURE test=\(testName) lastCompleted=\(lastCompleted) "
                + "error=\(PlaybackErrorDiagnostics.snapshot(error))")
            XCTFail("Native callback-tail cleanup failed: \(PlaybackErrorDiagnostics.snapshot(error))")
            throw operationError ?? error
        }
        let cleanupDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while AVPlayerSDKCallbackLease.occupiedCount != 0,
              ContinuousClock.now < cleanupDeadline { await Task.yield() }
        print("NATIVE_CALLBACK_TAIL_CLEANUP test=\(testName) lastCompleted=\(lastCompleted) "
            + "detached=\(driver.player.currentItem == nil) callbacks=\(AVPlayerSDKCallbackLease.occupiedCount)")
        XCTAssertNil(driver.player.currentItem)
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
        if let operationError { throw operationError }
    }

    func testSDKFixedSystemLoopbackLoadedReceiptAndItemFailure() async throws {
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0,
                       "Run this direct native-driver test in a fresh process")
        guard AVPlayerSDKCallbackLease.occupiedCount == 0 else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        print("SDK_FIXED_NATIVE_STAGE fixture_begin")
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 24_101), audioOnly: false)
        print("SDK_FIXED_NATIVE_STAGE fixture_returned")
        defer { fixture.shutdown() }
        print("SDK_FIXED_NATIVE_STAGE playhead_begin")
        let playhead = try await fixture.makePreparedPlayhead()
        print("SDK_FIXED_NATIVE_STAGE playhead_returned")
        let item = fixture.request.item
        try driver.install(url: fixture.request.itemURL, identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        @MainActor func requireReleasedTail(_ phase: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while AVPlayerSDKCallbackLease.occupiedCount != 0,
                  ContinuousClock.now < deadline {
                try Task.checkCancellation()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            let remaining = AVPlayerSDKCallbackLease.occupiedCount
            XCTAssertEqual(remaining, 0,
                           "The original native callback tail must retire before the next phase: \(phase)")
            guard remaining == 0 else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
            XCTAssertEqual(driver.activeWaiterCount, 0)
            XCTAssertEqual(driver.rate, 0)
        }
        var operationError: (any Error)?
        do {
            // The playhead above authenticates a position; it does not prepare or
            // move the native player. Drive the same physical prerequisites as the
            // coordinator before observing coverage at that exact frozen position.
            print("SDK_FIXED_NATIVE_STAGE ready_begin")
            let ready = try await driver.waitUntilReady(item: item)
            XCTAssertEqual(ready, item)
            XCTAssertFalse(driver.disconnectedFromSystemAudio)
            try await requireReleasedTail("ready")
            print("SDK_FIXED_NATIVE_STAGE ready_returned")
            print("SDK_FIXED_NATIVE_STAGE selection_begin")
            try await driver.selectAudibleMedia(item: item)
            try await requireReleasedTail("selection")
            print("SDK_FIXED_NATIVE_STAGE selection_returned")
            print("SDK_FIXED_NATIVE_STAGE prime_begin")
            try await driver.primeMediaData(item: item)
            try await requireReleasedTail("prime")
            print("SDK_FIXED_NATIVE_STAGE prime_returned")
            print("SDK_FIXED_NATIVE_STAGE seek_begin")
            let sought = try await driver.seek(to: playhead.playerItemTime,
                item: item, playhead: playhead)
            XCTAssertEqual(sought.item, item)
            XCTAssertEqual(sought.playhead, playhead)
            XCTAssertEqual(sought.actualTime, playhead.playerItemTime)
            XCTAssertEqual(driver.rate, 0)
            XCTAssertNotEqual(driver.timeControlStatus, .playing)
            try await requireReleasedTail("seek")
            print("SDK_FIXED_NATIVE_STAGE seek_returned")
            let requested = try FMP4PresentationRange(start: playhead.playerItemTime,
                duration: ExactMediaTime(value: 1, timescale: 100))
            print("SDK_FIXED_NATIVE_STAGE loaded_begin")
            let loaded = try await driver.waitForLoadedTimeRanges(item: item, playhead: playhead, covering: ExactMediaInterval(requested))
            try await requireReleasedTail("loaded")
            print("SDK_FIXED_NATIVE_STAGE loaded_returned")
            XCTAssertEqual(loaded, .init(item: item, playhead: playhead, requested: ExactMediaInterval(requested)))
            XCTAssertEqual(driver.activeWaiterCount, 0)
            let attachment = XCTAttachment(string:
                "systemDriverIdentity=\(ObjectIdentifier(driver)), systemDriverMalloc=\(malloc_size(Unmanaged.passUnretained(driver).toOpaque())), "
                + "waitSlotIdentity=\(ObjectIdentifier(driver.prepareWait)), waitSlotMalloc=\(malloc_size(Unmanaged.passUnretained(driver.prepareWait).toOpaque())), "
                + "receiptStride=\(MemoryLayout<AVPlayerLoadedRangeReceipt>.stride), cResultStride=\(MemoryLayout<VPLoadedRangeCoverage>.stride)")
            attachment.lifetime = .keepAlways
            add(attachment)
            driver.replaceCurrentItemWithNil(item: item)
            // Same 43-byte failure input validated by the raw Release controls.
            // A missing file-scheme .m3u8 did not reliably reach item failure.
            let invalidURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("VPlayer-readiness-failure-\(UUID().uuidString).mp4")
            let invalidBytes = Data("VPlayer deliberately malformed MP4 fixture\n".utf8)
            try invalidBytes.write(to: invalidURL, options: .atomic)
            defer {
                driver.replaceCurrentItemWithNil(item: item)
                driver.removeObservers(item: item)
                XCTAssertNoThrow(try FileManager.default.removeItem(at: invalidURL))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: invalidURL.path))
            let bytes = try Data(contentsOf: invalidURL)
            XCTAssertEqual(bytes, invalidBytes)
            guard bytes == invalidBytes else {
                throw NSError(domain: "NativeReadinessFixture", code: 1)
            }
            try driver.install(url: invalidURL, identity: item)
            let invalidItem = try XCTUnwrap(driver.player.currentItem)
            print("SDK_FIXED_NATIVE_STAGE invalid_ready_begin")
            do {
                _ = try await driver.waitUntilReady(item: item)
                XCTFail("Malformed media must report the native item failure")
            } catch {
                let diagnostic = try XCTUnwrap(error as? ErrorDiagnosticSnapshot)
                let nativeError = try XCTUnwrap(invalidItem.error)
                XCTAssertEqual(diagnostic, PlaybackErrorDiagnostics.snapshot(nativeError))
            }
            XCTAssertTrue(driver.player.currentItem === invalidItem)
            XCTAssertEqual(invalidItem.status, .failed)
            XCTAssertNotNil(invalidItem.error)
            XCTAssertEqual(driver.activeWaiterCount, 0)
            try await requireReleasedTail("invalid_ready")
            print("SDK_FIXED_NATIVE_STAGE native_failure_observed")
            driver.replaceCurrentItemWithNil(item: item)
            driver.removeObservers(item: item)
        } catch { operationError = error }
        do {
            // As in the native callback-tail control, join the original cleanup
            // even if the test caller was canceled; no success proof is forged.
            let cleanup = Task { @MainActor in
                if driver.currentItemIdentity == item {
                    driver.cancelPendingPrerolls(item: item)
                    driver.pause(item: item)
                    try await driver.setDisconnectedFromSystemAudio(true, item: item)
                    XCTAssertTrue(driver.disconnectedFromSystemAudio)
                }
                driver.replaceCurrentItemWithNil(item: item)
                driver.removeObservers(item: item)
                try await requireReleasedTail("cleanup")
                try await fixture.retireTransportAwaitingCompletion()
            }
            try await cleanup.value
        } catch {
            XCTFail("Native loaded-receipt cleanup failed: \(error)")
            throw operationError ?? error
        }
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertNil(driver.player.currentItem)
        if let operationError { throw operationError }
    }

    func testSystemDriverBootstrapsSelectionThenRestoresEveryConfiguredBuffer() throws {
        for seconds in PlaybackTuning.videoBufferSecondsChoices {
            let player = AVPlayer()
            let driver = try SystemAVPlayerDriver.make(player: player,
                preferredForwardBufferDuration: seconds)
            let item = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 24_102),
                itemGeneration: 1)
            try driver.install(url: URL(string: "http://127.0.0.1:1/configured-buffer.m3u8")!, identity: item)
            defer { driver.replaceCurrentItemWithNil(item: item) }
            XCTAssertEqual(driver.preferredForwardBufferDuration, seconds)
            XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, max(3, seconds),
                           "Paused startup must fetch enough for the unchanged authenticated selection floor")
            driver.preparationFenceReached(.seek, item: item)
            XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, seconds,
                           "After authenticated binding the user's buffering preference must be restored")
        }
    }

    func testHomePodStartupCoveragePreservesEveryVideoBufferChoice() {
        for seconds in PlaybackTuning.videoBufferSecondsChoices {
            XCTAssertEqual(AVPlayerStartupBufferPolicy.selectionBufferSeconds(configured: seconds), max(3, seconds))
            XCTAssertEqual(AVPlayerStartupBufferPolicy.initialPublicationSeconds(configured: seconds), seconds > 3 ? 4 : 3)
            XCTAssertEqual(
                AVPlayerStartupBufferPolicy.coverageDuration(seconds: seconds),
                ExactMediaTime(
                    value: Int64((seconds * 1_000).rounded()),
                    timescale: 1_000
                )
            )
        }
    }

    func testSDKFixedStopReplaysExactFailureAndMeasuresObjects() async throws {
        for failure in [AVPlayerItemCoordinatorFailure.staleIdentity, .directPauseNotConfirmed, .itemFailed] {
            try await withOwnedStopFailureHarness { harness in
                _ = try await harness.prepare()
                _ = try await harness.activate()
                harness.driver.directFailure = failure
                let stopping = Task { try await harness.stop() }
                defer { harness.backend.allowRetirementCompletion(); stopping.cancel() }
                let retiring = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
                XCTAssertTrue(retiring, "The original \(failure) stop must reach retirement")
                XCTAssertEqual(harness.backend.lastError as? AVPlayerItemCoordinatorFailure, failure)
                harness.backend.allowRetirementCompletion()
                await XCTAssertThrowsErrorAsync(try await stopping.value)
                XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
                XCTAssertNil(harness.backend.lastRetiredEpoch)
                let invocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
                let reads = harness.driver.directStateCallCount
                harness.driver.directFailure = nil
                for _ in 0..<2 {
                    do { _ = try await harness.coordinator.stop(invocation); XCTFail("必须重放原失败") }
                    catch { XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, failure) }
                }
                XCTAssertEqual(harness.driver.directStateCallCount, reads)
                let task = OutputPlayerStopTask(item: harness.item,
                    registryIssuerIdentity: invocation.registryIssuerIdentity,
                    suspendTicket: invocation.suspendTicket, closeClaim: invocation.closeClaim)
                task.complete(.failure(failure))
                task.complete(.failure(.capacityExceeded))
                do {
                    _ = try await task.value(registryIssuerIdentity: invocation.registryIssuerIdentity,
                        suspendTicket: invocation.suspendTicket, closeClaim: invocation.closeClaim)
                    XCTFail("单次终态不得被第二次完成覆盖")
                } catch { XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, failure) }
                do {
                    _ = try await task.value(registryIssuerIdentity: invocation.registryIssuerIdentity + 1,
                        suspendTicket: invocation.suspendTicket, closeClaim: invocation.closeClaim)
                    XCTFail("外来 issuer 不得读取终态")
                } catch { XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .operationInFlight) }
                let attachment = XCTAttachment(string:
                    "stopIdentity=\(ObjectIdentifier(task)), stopMalloc=\(malloc_size(Unmanaged.passUnretained(task).toOpaque())), "
                    + "driverIdentity=\(ObjectIdentifier(harness.driver)), driverMalloc=\(malloc_size(Unmanaged.passUnretained(harness.driver).toOpaque())), "
                    + "fixedFailureStride=\(MemoryLayout<AVPlayerItemCoordinatorFailure>.stride), "
                    + "cResultStride=\(MemoryLayout<VPLoadedRangeCoverage>.stride), "
                    + "receiptStride=\(MemoryLayout<AVPlayerLoadedRangeReceipt>.stride), "
                    + "errorReservation=\(ControlTaskRegistry.ownedControlAllocationReservation.fixedErrorReservation)")
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    func testStorageDriverAdmissionRollsBackAndRetainsLeaseUntilActualRelease() async throws {
        let occupied = AVPlayer(playerItem: AVPlayerItem(url: URL(string: "http://127.0.0.1:1/occupied")!))
        XCTAssertThrowsError(try SystemAVPlayerDriver.make(player: occupied))
        var first: SystemAVPlayerDriver? = try SystemAVPlayerDriver.make()
        XCTAssertThrowsError(try SystemAVPlayerDriver.make())
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_298), itemGeneration: 1)
        try first?.install(url: URL(string: "http://127.0.0.1:1/admission")!, identity: item)
        first?.replaceCurrentItemWithNil(item: item)
        XCTAssertThrowsError(try SystemAVPlayerDriver.make(), "cleanup不等于旧driver对象释放")
        first = nil
        let next = try SystemAVPlayerDriver.make()
        XCTAssertNil(next.currentItemIdentity)
    }

    func testStorageConcurrentFactoryRequestsAdmitOnePhysicalDriverAndReleaseLastOwner() async throws {
        let admitted = FinalLockedValue<SystemAVPlayerDriver>()
        let start = Task21FactoryStartBarrier()
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await start.arrive()
                    return await MainActor.run {
                        do { admitted.value = try SystemAVPlayerDriver.make(); return true }
                        catch { return false }
                    }
                }
            }
            var successes = 0
            for await success in group where success { successes += 1 }
            return successes
        }
        XCTAssertEqual(results, 1)
        weak var released = admitted.value
        var finalOwner = admitted.value
        admitted.value = nil
        XCTAssertNotNil(finalOwner)
        XCTAssertNotNil(released)
        XCTAssertThrowsError(try SystemAVPlayerDriver.make())
        finalOwner = nil
        XCTAssertNil(finalOwner)
        XCTAssertNil(released, "真正最后一个强引用释放后才能归还物理driver准入")
        released = nil
        let successor = try SystemAVPlayerDriver.make()
        XCTAssertNil(successor.currentItemIdentity)
    }

    func testStorageReadinessChecksOriginalURLGenerationAndSequenceAtBindAndRevalidation() async throws {
        for mutation in [Task21FakeEvidenceSource.ReadinessIdentityMutation.url, .generation, .sequence] {
            try await withConnectedPlayerLifecycleHarness { binding in
                binding.evidence.readinessIdentityMutation = mutation
                await XCTAssertThrowsErrorAsync(try await binding.prepare())
                XCTAssertEqual(binding.driver.playCallCount, 0)
            }

            try await withConnectedPlayerLifecycleHarness { revalidation in
                _ = try await revalidation.prepare()
                revalidation.evidence.readinessIdentityMutation = mutation
                let result = try await revalidation.activate()
                XCTAssertEqual(result, .rejected, "\(mutation)不能把当前身份补进冻结旧证据")
                XCTAssertEqual(revalidation.driver.playCallCount, 0)
                XCTAssertEqual(revalidation.coordinator.invalidationCount, 1)
            }
        }
    }

    func testSystemDriverIdentityRelayCancelsReadyLoadedAndPrerollWaitersExactlyOnce() async throws {
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let current = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 21_901),
            itemGeneration: 1
        )
        let stale = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: current.outputLifecycleEpoch,
            itemGeneration: 2
        )
        try driver.install(url: URL(string: "http://127.0.0.1:1/unreachable.m3u8")!,
                           identity: current)
        await XCTAssertThrowsErrorAsync(try await driver.directState(item: stale),
                                        "relay/direct state 必须拒绝 caller 的 stale identity")
    }

    func testSeekUsesTrackTimescaleAndLoadedRangesWaitMergeToContinuousThreeSeconds() async throws {
        try await withConnectedPlayerLifecycleHarness { harness in
            let threeSeconds = ExactMediaTime(value: 3, timescale: 1)
            let half = ExactMediaTime(value: 3, timescale: 2)
            var expectedSourceBoundary: ExactMediaTime?
            var expectedLoadedRange: FMP4PresentationRange?
            harness.driver.onPreparationFence = { [weak driver = harness.driver] fence, _ in
                guard fence == .loadedTimeRanges, expectedLoadedRange == nil,
                      let driver else { return }
                do {
                    // Read only the authenticated mapping facts. Neither the
                    // actual seek position nor the SDK range argument defines
                    // the expected boundary or the literal three-second window.
                    let authority = try XCTUnwrap(driver.observedPlayheads.first)
                        .timelineMappingAuthority
                    let limit = try authority.effectivePlaybackHorizon.subtracting(threeSeconds)
                    let boundary = try XCTUnwrap(authority.commonSampleBoundaries
                        .filter { CMTimeCompare($0.cmTime, limit.cmTime) <= 0 }
                        .max { CMTimeCompare($0.cmTime, $1.cmTime) < 0 })
                    let expectedStart = try boundary.subtracting(authority.effectiveSourceOrigin)
                    expectedSourceBoundary = boundary
                    expectedLoadedRange = try FMP4PresentationRange(
                        start: expectedStart, duration: threeSeconds)
                    driver.loadedRangesOverride = [
                        try FMP4PresentationRange(start: expectedStart, duration: half),
                        try FMP4PresentationRange(start: expectedStart.adding(half), duration: half),
                    ]
                } catch {
                    XCTFail("Could not derive the independent authenticated three-second range: \(error)")
                }
            }
            defer { harness.driver.onPreparationFence = nil }
            let prepared = try await harness.prepare()
            let expected = try XCTUnwrap(expectedLoadedRange)
            XCTAssertEqual(prepared.identity.mediaTime, try XCTUnwrap(expectedSourceBoundary))
            XCTAssertEqual(prepared.identity.playerItemTime, expected.start)
            XCTAssertEqual(harness.driver.requestedSeekTime, expected.start)
            XCTAssertEqual(harness.driver.lastRequestedLoadedRange, ExactMediaInterval(expected),
                           "The complete loaded request must match the independent mapped start and literal three-second duration")
        }

        for mutation in [Task21PrepareMutation.seekBeforeOneTick, .seekAfterOneTick] {
            try await withConnectedPlayerLifecycleHarness(prepareMutation: mutation) { rejected in
                await XCTAssertThrowsErrorAsync(try await rejected.prepare(), "\(mutation)")
            }
        }
        try await withConnectedPlayerLifecycleHarness(prepareMutation: .exactBoundaries) { exact in
            _ = try await exact.prepare()
        }
    }

    func testSystemLoadedRangeWaiterMergesAdjacentRangesAndFinishesOnceForCancelReplaceTimeout()
        async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let applicationBaseline = HLSDeliveryApplicationChargeLedger.shared.chargedBytes
        let callbackBaseline = AVPlayerSDKCallbackLease.occupiedCount
        try await verifyNativeLoadedRangeReplacementCancellation()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (PlaybackResourceContextLedger.shared.chargedBytes != resourceBaseline
               || HLSDeliveryApplicationChargeLedger.shared.chargedBytes != applicationBaseline
               || AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline),
              ContinuousClock.now < deadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline)
        XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, applicationBaseline)
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline)
        print("LOADED_REPLACEMENT_PHASE native-owner-released")

        let mergedBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        print("LOADED_REPLACEMENT_PHASE adjacent-fixture-begin")
        let merged = try await Task21Harness()
        let owner = Task21OwnedTestHarness(merged, resourceBaseline: mergedBaseline)
        addTeardownBlock { try await owner.tearDown() }
        merged.driver.returnAdjacentLoadedRangeFragments = true
        print("LOADED_REPLACEMENT_PHASE adjacent-prepare-begin")
        _ = try await merged.prepare()
        print("LOADED_REPLACEMENT_PHASE adjacent-prepare-return")
    }

    func testStorageStopReadsDirectlyAndLatePausedRelayCannotRepairFailedReceipt() async throws {
        try await withOwnedStopFailureHarness { harness in
            _ = try await harness.prepare()
            _ = try await harness.activate()
            harness.driver.pauseLeavesWaiting = true
            let readsBeforeStop = harness.driver.directStateCallCount
            let stop = Task { try await harness.stop() }
            defer { harness.backend.allowRetirementCompletion(); stop.cancel() }
            let retiring = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
            XCTAssertTrue(retiring, "The original non-paused direct read must reach retirement before the late relay")
            XCTAssertEqual(harness.backend.lastError as? AVPlayerItemCoordinatorFailure,
                           .directPauseNotConfirmed)
            let readsBeforePausedRelay = harness.driver.directStateCallCount
            harness.driver.emitTimeControlStatus(.paused)
            harness.backend.allowRetirementCompletion()
            await XCTAssertThrowsErrorAsync(try await stop.value,
                "pause 后真实 direct state 非 paused 必须失败闭合")

            XCTAssertEqual(readsBeforePausedRelay, readsBeforeStop + 1,
                           "pause 后立即 direct read；KVO 无权推迟或签发 receipt")
            XCTAssertEqual(harness.driver.directStateCallCount, readsBeforeStop + 1,
                           "迟到 KVO 不能重试或改写原停止终态")
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            XCTAssertNil(harness.backend.lastRetiredEpoch)
        }
    }

    func testSystemWaitersUseProductionKVOAndFinishExactlyOnce() async throws {
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_005),
            audioOnly: true)
        defer { fixture.shutdown() }
        let playhead = try await fixture.makePreparedPlayhead()
        let item = fixture.request.item
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        try driver.install(url: fixture.request.itemURL, identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        let requested = try FMP4PresentationRange(start: Task21Fixtures.time(3_600),
                                                  duration: Task21Fixtures.time(3))
        let first = Task {
            try await driver.waitForLoadedTimeRanges(item: item, playhead: playhead,
                                                     covering: ExactMediaInterval(requested))
        }
        let firstDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while driver.activeWaiterCount == 0, ContinuousClock.now < firstDeadline {
            await Task.yield()
        }
        guard driver.activeWaiterCount == 1 else {
            first.cancel()
            _ = try? await first.value
            XCTFail("the original production KVO waiter did not occupy its one slot")
            return
        }
        let overlapFinished = FinalLockedFlag()
        let overlap = Task {
            defer { overlapFinished.set() }
            return try await driver.waitForLoadedTimeRanges(
                item: item, playhead: playhead, covering: ExactMediaInterval(requested))
        }
        let overlapDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !overlapFinished.value, ContinuousClock.now < overlapDeadline {
            await Task.yield()
        }
        XCTAssertTrue(overlapFinished.value, "overlap must reject without waiting for a range")
        if !overlapFinished.value { overlap.cancel() }
        await XCTAssertThrowsErrorAsync(try await overlap.value) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded,
                           "overlap cannot allocate a second prepare waiter")
        }
        XCTAssertEqual(driver.activeWaiterCount, 1,
                       "rejected overlap must leave the original KVO waiter registered")
        first.cancel()
        await XCTAssertThrowsErrorAsync(try await first.value) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(driver.activeWaiterCount, 0)

        let successor = Task {
            try await driver.waitForLoadedTimeRanges(item: item, playhead: playhead,
                                                     covering: ExactMediaInterval(requested))
        }
        let successorDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while driver.activeWaiterCount == 0, ContinuousClock.now < successorDeadline {
            await Task.yield()
        }
        XCTAssertEqual(driver.activeWaiterCount, 1)
        first.cancel()
        XCTAssertEqual(driver.activeWaiterCount, 1,
                       "a retired task's repeated cancellation cannot retire its successor")
        driver.removeObservers(item: item)
        driver.replaceCurrentItemWithNil(item: item)
        driver.replaceCurrentItemWithNil(item: item)
        await XCTAssertThrowsErrorAsync(try await successor.value) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(driver.activeWaiterCount, 0,
                       "cancel, repeated replacement, and observer teardown finish the one slot")
    }

    func testStorageSystemPauseUsesDirectConfirmationWithoutDedicatedWaiter() async throws {
        let player = AVPlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_200),
            itemGeneration: 1)
        try driver.install(url: URL(string: "http://127.0.0.1:1/review3-paused.m3u8")!,
                           identity: item)
        player.play()
        XCTAssertNotEqual(player.timeControlStatus, .paused,
                          "夹具需要进入尚未激活 relay 的 waiting 状态")
        let waiter = Task { try await driver.waitUntilPaused(item: item) }
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(driver.activeWaiterCount, 0,
                       "未暂停必须直接拒绝，不能分配暂停专用 continuation/KVO/deadline")
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("未暂停的直接确认不得签成功")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .directPauseNotConfirmed)
        }
        driver.cancelPendingPrerolls(item: item)
        driver.pause(item: item)
        try await driver.waitUntilPaused(item: item)
        let direct = try await driver.directState(item: item)
        XCTAssertEqual(direct.rate, 0)
        XCTAssertEqual(direct.timeControlStatus, .paused)
        driver.replaceCurrentItemWithNil(item: item)
    }

    func testStoragePreparePhasesRejectOverlapAndLateCancellationCannotCloseNextPhase() async throws {
        let harness = try await Task21Harness()
        let prepared = try await harness.prepare()
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        try driver.install(url: URL(string: "http://127.0.0.1:1/storage-phases.m3u8")!,
            identity: harness.item)
        let ready = Task { try await driver.waitUntilReady(item: harness.item) }
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(driver.activeWaiterCount, 1)
        let loaded = Task {
            try await driver.waitForLoadedTimeRanges(item: harness.item, playhead: prepared.identity,
                covering: ExactMediaInterval(FMP4PresentationRange(start: Task21Fixtures.time(0),
                    duration: Task21Fixtures.time(3))))
        }
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(driver.activeWaiterCount, 1, "串行 prepare 只有一个真实等待槽")
        loaded.cancel()
        do { _ = try await loaded.value; XCTFail("重叠阶段必须拒绝") }
        catch { XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded) }
        ready.cancel()
        _ = try? await ready.value
        let next = Task { try await driver.waitUntilReady(item: harness.item) }
        for _ in 0..<16 { await Task.yield() }
        ready.cancel()
        XCTAssertEqual(driver.activeWaiterCount, 1, "旧 phase 的取消不得退休新 phase")
        next.cancel()
        _ = try? await next.value
        XCTAssertEqual(driver.activeWaiterCount, 0)
        driver.replaceCurrentItemWithNil(item: harness.item)
    }

    func testStorageDriverOwnsNoDeadlineTimerAndRejectsUnownedEOS() async throws {
        let player = AVPlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_299), itemGeneration: 1)
        try driver.install(url: URL(string: "http://127.0.0.1:1/storage-unowned-eos.m3u8")!,
            identity: item)
        XCTAssertEqual(driver.fixedTimerCount, 0, "driver 不得拥有独立 scheduler/timer")
        var terminal: AVPlayerNaturalEndTerminalCapability?
        try driver.installNaturalEndTerminalHandler(item: item) { capability, _ in terminal = capability }
        try driver.installAccessLogURIObservation(item: item, classify: { _ in .unrelated }, handler: { _, _ in })
        try driver.installTimeControlStatusRelay(item: item,
            activation: .init(outputLifecycleEpoch: item.outputLifecycleEpoch,
                audioAdmissionFenceRevision: 0, activationNonce: 1), handler: { _, _, _ in })
        try driver.constrainPlaybackEnd(to: Task21Fixtures.time(1), item: item)
        driver.inspectPreparationAllocations { role, pointer, bytes in
            XCTAssertGreaterThan(bytes, 0)
            print("TASK21_OWNER_STORAGE \(role) identity=\(UInt(bitPattern: pointer)) actual=\(bytes)")
        }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem)
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(driver.naturalEndTerminalResult, .failure(.deadlineCapacityExceeded),
            "没有原 activation owner 的 EOS 不得暗建 deadline")
        let issued = try XCTUnwrap(terminal)
        XCTAssertEqual(driver.consumeNaturalEndTerminal(issued, item: item), .failure(.deadlineCapacityExceeded))
        XCTAssertNil(driver.consumeNaturalEndTerminal(issued, item: item),
                     "值能力的别名不能重复消费原 driver 终态槽")
        driver.replaceCurrentItemWithNil(item: item)
        XCTAssertNil(driver.consumeNaturalEndTerminal(issued, item: item))
    }

    func testStorageHubKeepsConflictAndRejectsOldItemAndEndpointTokens() async throws {
        let harness = try await Task21Harness()
        let systemDriver = try SystemAVPlayerDriver.make()
        let hub = systemDriver.eventHub
        hub.activate(harness.item)
        var conflicts = 0
        var endpoints = 0
        hub.installAccessLog(classify: { $0.path == "/conflict" ? .conflicting : .matching },
            handler: { classification, _ in if classification == .conflicting { conflicts += 1 } })
        let old = UUID(), current = UUID()
        hub.installEndpoint(endpoint: Task21Fixtures.time(1), token: current) { _, _ in endpoints += 1 }
        hub.receive(URL(string: "http://127.0.0.1/conflict")!, item: harness.item)
        for _ in 0..<256 { hub.receive(URL(string: "http://127.0.0.1/matching")!, item: harness.item) }
        hub.receiveEndpoint(item: harness.item, token: old)
        hub.receiveEndpoint(item: Task21Fixtures.staleGenerationItem(from: harness.item), token: current)
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(conflicts, 1)
        XCTAssertEqual(endpoints, 0)
        hub.receiveEndpoint(item: harness.item, token: current)
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(endpoints, 1)
    }

    func testAlreadyCancelledReadyWaitCannotRetainObservationOrDeadlineSlot() async throws {
        let scheduler = FinalManualAVPlayerDeadlineScheduler()
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), deadlineScheduler: scheduler)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_250),
            itemGeneration: 1)
        try driver.install(
            url: URL(string: "http://127.0.0.1:1/final-cancelled-ready.m3u8")!,
            identity: item)

        let waiter = Task { () throws -> AVPlayerItemInstanceIdentity in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await driver.waitUntilReady(item: item)
        }
        _ = try? await waiter.value

        XCTAssertEqual(driver.activeWaiterCount, 0)
        XCTAssertEqual(scheduler.activeSlotCount, 0,
                       "取消先于 continuation install 时也不得重新安装20秒deadline")
        driver.replaceCurrentItemWithNil(item: item)
    }

    func testStorageRetiredPrepareTokenCannotResolveNewPhase() async throws {
        let slot = AVPlayerPrepareWaitSlot()
        for phase in [AVPlayerPrepareWaitSlot.Phase.ready, .mapping, .seek, .loaded, .preroll, .nativeTracks] {
            let old = try slot.begin(phase)
            slot.cancelCurrent()
            slot.retire(old)
            let current = try slot.begin(phase)
            let result = try await withCheckedThrowingContinuation { continuation in
                slot.install(continuation, token: current)
                slot.resolve(.success(false), token: old)
                slot.resolve(.success(true), token: current)
            }
            XCTAssertTrue(result, "旧token不能覆盖新阶段终态")
            slot.retire(current)
        }
    }

    func testEightPhysicalSDKCallbackLeasesRejectNinthBeforeSideEffectsAndWaitForLastAlias() throws {
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let player = AVPlayer()
        var driver: SystemAVPlayerDriver? = try SystemAVPlayerDriver.make(player: player)
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_398), itemGeneration: 1)
        try driver!.install(url: URL(string: "http://127.0.0.1:1/callback-lease.m3u8")!, identity: item)
        var leases: [AVPlayerSDKCallbackLease] = []
        for _ in 0..<7 { leases.append(try driver!.reserveSDKCallbackLease(.seek)) }
        var last: AVPlayerSDKCallbackLease? = try driver!.reserveSDKCallbackLease(.accessLog)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes,
                       resourceBaseline + 12 * 1_024 + 8 * 2 * 1_024,
                       "driver core与八个物理SDK callback租约必须分别强持原context escrow")
        for lease in leases + [try XCTUnwrap(last)] {
            lease.inspectAllocations { role, pointer, bytes in
                print("TASK21_OWNER_STORAGE \(role) identity=\(UInt(bitPattern: pointer)) actual=\(bytes)")
            }
        }
        var callback: (@Sendable (Notification) -> Void)? = { [lease = try XCTUnwrap(last)] _ in
            lease.assertRegistered()
        }
        last = nil
        let name = Notification.Name("task21.actual-sdk-callback-lease")
        var observer: (any NSObjectProtocol)? = NotificationCenter.default.addObserver(
            forName: name, object: nil, queue: nil, using: try XCTUnwrap(callback))
        let originalEnd = player.currentItem!.forwardPlaybackEndTime
        XCTAssertThrowsError(try driver!.constrainPlaybackEnd(to: Task21Fixtures.time(1), item: item)) {
            XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .capacityExceeded)
        }
        XCTAssertEqual(player.currentItem!.forwardPlaybackEndTime, originalEnd,
                       "第九注册拒绝必须先于原player或旧observer副作用")
        XCTAssertThrowsError(try driver!.reserveSDKCallbackLease(.ready))
        NotificationCenter.default.post(name: name, object: nil)
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 8,
                       "callback已执行但SDK/应用仍持原闭包时不能归还")
        leases.removeAll()
        driver!.replaceCurrentItemWithNil(item: item)
        driver = nil
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 1,
                       "driver销毁不能重置进程callback物理域")
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes,
                       resourceBaseline + 2 * 1_024,
                       "coordinator/driver销毁后最后callback alias仍必须保留原context费用")
        XCTAssertThrowsError(try SystemAVPlayerDriver.make(),
            "原SDK callback只持lease/gate而原driver已销毁时，物理准入仍不可复用")
        NotificationCenter.default.removeObserver(try XCTUnwrap(observer))
        observer = nil
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 1,
                       "取消注册后应用仍持实际原callback别名")
        XCTAssertThrowsError(try SystemAVPlayerDriver.make(), "最后callback别名仍占原准入")
        callback = nil
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline,
                       "最后SDK callback alias释放才可同时归还局部与全局费用")
        let replacement = try SystemAVPlayerDriver.make()
        for _ in 0..<8 { leases.append(try replacement.reserveSDKCallbackLease(.preroll)) }
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 8)
        leases.removeAll()
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
    }

    func testStorageDriverCancellationRetiresMappingBeforeSlotReuseAndRejectsOldRetry() async throws {
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_276), itemGeneration: 19)
        let pending = try await Task21RealAACSeed.makePending(outputLifecycleEpoch: item.outputLifecycleEpoch)
        let fixture = try await FinalWriterTerminalHTTPFixture.start(pending: pending, item: item)
        defer { fixture.shutdown() }
        let source = fixture.bundle.evidenceSource
        let driver = try SystemAVPlayerDriver.make()
        try driver.install(url: fixture.bundle.request.itemURL, identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }
        try source.bindPrepareWaitSlot(driver.prepareWait)
        let old = Task {
            try await source.consumePlayerItemTimelineMapping(endpointAuthority: nil,
                itemURL: fixture.bundle.request.itemURL, item: item,
                publicationSequence: fixture.publicationSequence, selection: nil)
        }
        for _ in 0..<128 where !driver.prepareWait.isActive { await Task.yield() }
        XCTAssertTrue(driver.prepareWait.isActive)
        driver.cancelPendingPrerolls(item: item)
        do { _ = try await old.value; XCTFail("driver取消必须结束mapping") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(old.isCancelled, "本负例不能靠Swift Task.cancel触发onCancel")
        XCTAssertNoThrow(try source.bindPrepareWaitSlot(driver.prepareWait),
            "共享槽退出必须同时退休pending mapping")

        let finished = try await fixture.finishWriter()
        let seed = try finished.sealEndpoint()
        let nextFinished = FinalLockedFlag()
        let next = Task {
            defer { nextFinished.set() }
            return try await source.consumePlayerItemTimelineMapping(endpointAuthority: nil,
                itemURL: fixture.bundle.request.itemURL, item: item,
                publicationSequence: fixture.publicationSequence + 1, selection: nil)
        }
        for _ in 0..<128 where !driver.prepareWait.isActive { await Task.yield() }
        try await fixture.publishNaturalEnd(seed: seed)
        try await fixture.serveCompletedPublication()
        XCTAssertFalse(nextFinished.value, "旧publication/selection retry不能完成新阶段")
        driver.cancelPendingPrerolls(item: item)
        do { _ = try await next.value; XCTFail("新mapping仍应独立等待直至取消") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertNoThrow(try source.bindPrepareWaitSlot(driver.prepareWait))
        let selection = try XCTUnwrap(source.currentAudioSelectionCapability(
            itemURL: fixture.bundle.request.itemURL, item: item,
            publicationSequence: fixture.publicationSequence))
        let mapping = try await source.consumePlayerItemTimelineMapping(endpointAuthority: seed.endpointAuthority,
            itemURL: fixture.bundle.request.itemURL, item: item,
            publicationSequence: fixture.publicationSequence, selection: selection)
        XCTAssertNotNil(mapping, "取消后合法新mapping仍可完成")
    }

    func testLoadedRangeKernelEnforcesExactRationalReductionOverflowAndFineGaps() {
        func range(_ start: Int64, _ duration: Int64, scale: Int32 = 1) -> CMTimeRange {
            CMTimeRange(start: CMTime(value: start, timescale: scale),
                        duration: CMTime(value: duration, timescale: scale))
        }
        func check(_ ranges: [CMTimeRange], _ requested: CMTimeRange, _ code: UInt32,
                   file: StaticString = #filePath, line: UInt = #line) {
            let result = ranges.withUnsafeBufferPointer {
                VPScanLoadedRangeBuffer($0.baseAddress, $0.count, requested)
            }
            XCTAssertEqual(result.code, code, file: file, line: line)
            XCTAssertEqual(result.count, UInt32(ranges.count), file: file, line: line)
        }

        // Exact rational reduction across distinct denominators: 1/3 + 1/6 = 1/2.
        check([range(1, 1, scale: 3)],
              CMTimeRange(start: CMTime(value: 1, timescale: 3),
                          duration: CMTime(value: 1, timescale: 6)), 0)

        // Reduced denominator 2,147,673,613 exceeds Int32.max and must be rejected rather than rounded.
        check([CMTimeRange(start: CMTime(value: 1, timescale: 46_337),
                           duration: CMTime(value: 1, timescale: 46_349))],
              CMTimeRange(start: CMTime(value: 1, timescale: 46_337),
                          duration: CMTime(value: 1, timescale: 46_349)), 3)

        // A 1/48,000s gap between adjacent segments must not be bridged by timescale rescaling.
        check([
            CMTimeRange(start: CMTime(value: 1, timescale: 3),
                        duration: CMTime(value: 1, timescale: 6)),
            CMTimeRange(start: CMTime(value: 24_001, timescale: 48_000),
                        duration: CMTime(value: 1, timescale: 6)),
        ], CMTimeRange(start: CMTime(value: 1, timescale: 3),
                       duration: CMTime(value: 1, timescale: 3)), 1)

        // Null buffer with non-zero count must be rejected safely for both range and interval entry points.
        let nullRangeResult = VPScanLoadedRangeBuffer(nil, 1, range(0, 3))
        XCTAssertEqual(nullRangeResult.code, 3)
        XCTAssertEqual(nullRangeResult.count, 1)

        let nullIntervalResult = VPScanLoadedIntervalBuffer(
            nil, 2, CMTime(value: 0, timescale: 1), CMTime(value: 3, timescale: 1))
        XCTAssertEqual(nullIntervalResult.code, 3)
        XCTAssertEqual(nullIntervalResult.count, 2)

        // Empty AVPlayerItem loadedTimeRanges reports uncovered (code 1) for both range and interval reads.
        let emptyItem = AVPlayerItem(url: URL(fileURLWithPath: "/tmp/vplayer-empty-loaded-ranges.m3u8"))
        XCTAssertEqual(VPReadLoadedRangeCoverage(emptyItem, range(0, 3)).code, 1)
        XCTAssertEqual(
            VPReadLoadedIntervalCoverage(
                emptyItem,
                CMTime(value: 0, timescale: 1),
                CMTime(value: 3, timescale: 1)
            ).code,
            1
        )
    }

    func testPrepareWaitPhaseSnapshotTracksOnlyCurrentToken() throws {
        let slot = AVPlayerPrepareWaitSlot()
        XCTAssertNil(slot.activePhase)
        for phase in [AVPlayerPrepareWaitSlot.Phase.ready, .mapping, .seek, .loaded, .preroll, .nativeTracks] {
            let retired = try slot.begin(phase)
            XCTAssertEqual(slot.activePhase, phase)
            slot.cancelCurrent()
            XCTAssertEqual(slot.activePhase, phase,
                           "A terminal result must not retire the physical wait token")
            slot.retire(retired)
            XCTAssertNil(slot.activePhase)

            let current = try slot.begin(phase)
            slot.retire(retired)
            XCTAssertEqual(slot.activePhase, phase,
                           "A stale token must not hide the current wait phase")
            slot.retire(current)
            XCTAssertNil(slot.activePhase)
        }
    }

    func testOutputPlayerStopTaskReplaysOriginalFailureAndRejectsForeignIssuer() async throws {
        for failure in [AVPlayerItemCoordinatorFailure.staleIdentity,
                        .directPauseNotConfirmed, .itemFailed] {
            let allocator = PlaybackIdentityAllocator()
            let session = PlaybackSessionIdentity(
                sessionID: try allocator.next(in: .session), requestID: UUID())
            let backend = PlaybackBackendIdentity(
                sessionIdentity: session,
                backendGeneration: try allocator.next(in: .backend))
            let lifecycle = OutputLifecycleEpoch(
                backendIdentity: backend,
                outputNonce: try allocator.next(in: .outputLifecycle))
            let resource = ControlResourceIdentity.backend(lifecycle.backendIdentity)
            let owner = ControlTaskOwnerTicket(
                resourceIdentity: resource,
                nonce: try allocator.next(in: .controlTask))
            let group = ControlTaskGroupTicket(
                resourceIdentity: resource,
                ownerTicket: owner,
                nonce: try allocator.next(in: .controlTask))
            let controlTask = ControlTaskTicket(
                group: group,
                nonce: try allocator.next(in: .controlTask))
            let issuer = try XCTUnwrap(allocator.issuerIdentity)
            let item = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: lifecycle,
                itemGeneration: try allocator.next(in: .outputItem))
            let suspend = OutputSuspendTicket(
                task: controlTask,
                lifecycle: lifecycle,
                priorActivation: nil,
                anchorInstant: 0)
            let task = OutputPlayerStopTask(
                item: item,
                registryIssuerIdentity: issuer,
                suspendTicket: suspend,
                closeClaim: nil)
            task.complete(.failure(failure))
            task.complete(.failure(.capacityExceeded))

            for _ in 0..<2 {
                do {
                    _ = try await task.value(
                        registryIssuerIdentity: issuer,
                        suspendTicket: suspend,
                        closeClaim: nil)
                    XCTFail("Fixed stop slot must replay the original failure")
                } catch {
                    XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, failure)
                }
            }
            do {
                _ = try await task.value(
                    registryIssuerIdentity: issuer + 1,
                    suspendTicket: suspend,
                    closeClaim: nil)
                XCTFail("Foreign issuer must not read terminal stop state")
            } catch {
                XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .operationInFlight)
            }
        }
    }
}
