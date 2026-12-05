// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CryptoKit
import CoreMedia
import Darwin
import Foundation
import Network
import XCTest
@testable import VPlayerPlayback

final class LoopbackHTTPServerTests: LoopbackHTTPServerTestCase {
    func testCancellationBeforeStartupProbeStartsJoinsListenerAndProbeAndReleasesOwner() async throws {
        try await checkStartupCancellationJoinsOwnedTails(holdBeforeStart: true, cancelBeforeHandoff: true)
    }

    func testCancellationWaitsForStartedProbeTerminalTailBeforeReturning() async throws {
        // The same accepted-peer tail gates both cancellation and normal handoff.
        for cancel in [true, false] {
            try await checkStartupCancellationJoinsOwnedTails(holdBeforeStart: false, cancelBeforeHandoff: cancel)
        }
    }

    func testCurrentFinalProjectionRequiresCommittedFinalAndExactCompletedBodies() async throws {
        let fixture = try await Task20HTTPFixture.start(terminalLogicalSequence: 5)
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let binding = try XCTUnwrap(fixture.task19.tracks[2]?.binding)
        XCTAssertNil(store.currentFinalPublication(matching: binding))
        XCTAssertEqual(try fixture.task19.publisher.publish(
            ticket: fixture.task19.publisher.ticket, now: Task19.second,
            naturalEnd: true), .published)
        let snapshot = try XCTUnwrap(fixture.task19.publisher.visible?.media[2])
        let terminal = try XCTUnwrap(snapshot.resources.last)
        let initialization = try XCTUnwrap(snapshot.initializationResources.first)
        XCTAssertNil(store.currentFinalPublication(matching: binding),
            "A committed final playlist alone cannot prove completed media")
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: terminal)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) {
            store.completedEvidenceSnapshot(for: terminal)?.isComplete == true
        })
        XCTAssertNil(store.currentFinalPublication(matching: binding),
            "The terminal body cannot replace initialization completion")
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: initialization)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) {
            store.currentFinalPublication(matching: binding) != nil
        })
        let final = try XCTUnwrap(store.currentFinalPublication(matching: binding))
        XCTAssertEqual(final.effectivePlaybackHorizon, snapshot.effectivePlaybackHorizon)
        XCTAssertEqual(final.effectivePlaybackHorizon,
                       fixture.task19.publisher.visible?.media[1]?.effectivePlaybackHorizon,
                       "A/V endpoint metadata preserves the committed common video tail")
        XCTAssertEqual(final.publicationSequence, snapshot.version)
        XCTAssertEqual(final.terminalKey, terminal)
        XCTAssertEqual(final.initializationKey, initialization)
        XCTAssertTrue(final.initializationKey.authentication.isEmpty)
        XCTAssertTrue(final.terminalKey.authentication.isEmpty)
        XCTAssertThrowsError(try store.resourceURI(final.terminalKey),
                             "Escaping final metadata must not retain routable authentication")
        XCTAssertEqual(MemoryLayout.size(ofValue: final.initializationDigest), 32)
        XCTAssertEqual(MemoryLayout.size(ofValue: final.terminalDigest), 32)
        XCTAssertFalse(final.isAudioOnly)
        XCTAssertTrue(store.validatesCurrentFinalPublication(final))

        let wrongEpoch = Task19.binding(id: 2, epoch: binding.mediaEpoch.rawValue + 1)
        XCTAssertNil(store.currentFinalPublication(matching: wrongEpoch))
        let wrongRendition = FMP4WriterBinding(outputLifecycleEpoch: binding.outputLifecycleEpoch,
            itemGeneration: binding.itemGeneration, mediaEpoch: binding.mediaEpoch,
            publicationParticipantID: binding.publicationParticipantID,
            renditionIdentity: .init(rawValue: 999), writerIdentity: binding.writerIdentity)
        XCTAssertNil(store.currentFinalPublication(matching: wrongRendition))
        let other = SealedMediaStore(token: Task19.token, itemGeneration: 19)
        XCTAssertFalse(other.validatesCurrentFinalPublication(final))

        try await fixture.task19.beginEpoch(binding.mediaEpoch.rawValue + 1)
        XCTAssertNil(store.currentFinalPublication(matching: binding),
            "An unbridged successor epoch invalidates the old final projection")
        XCTAssertFalse(store.validatesCurrentFinalPublication(final))
    }

    func testCompressedLifecycleFixtureRejectsBothAACFlavors() async throws {
        for codec in [HLSAudioCodec.aac, .sourceAAC] {
            do {
                let track = try await Task21CompressedLifecycleTrack(codec: codec,
                    outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 73_121))
                await track.shutdown()
                XCTFail("The Dolby lifecycle fixture must reject \(codec)")
            } catch {
                XCTAssertEqual(error as? LoopbackHTTPServerError, .invalidConfiguration)
            }
        }
    }

#if DEBUG

    func testCompressedShutdownWaitsForTheOriginalLastNativeInputAlias() async throws {
        let held = Task21HeldCompressedInputAlias()
        let track = try await Task21CompressedLifecycleTrack(codec: .ac3,
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 73_121),
            nativeInputObserver: held.retainFirst)
        defer { held.release() }
        XCTAssertTrue(held.isHoldingAlias, "The real native append must submit the held backing")
        let retirement = Task {
            held.recordShutdownStart()
            await track.shutdown()
            held.recordShutdownReturn()
        }
        defer { held.release(); retirement.cancel() }
        let startDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !held.shutdownStarted, ContinuousClock.now < startDeadline { await Task.yield() }
        XCTAssertTrue(held.shutdownStarted)
        let tailDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !held.shutdownReturned, ContinuousClock.now < tailDeadline { await Task.yield() }
        XCTAssertFalse(held.shutdownReturned,
                       "Joined cancellation must not masquerade as the last native backing release")
        XCTAssertTrue(held.isHoldingAlias)
        held.release()
        await retirement.value
        XCTAssertTrue(held.shutdownReturned)
    }

#endif

    func testCompressedFinalProjectionUsesCommittedCommonTailWithoutAACAuthority() async throws {
        for codec in [HLSAudioCodec.ac3, .eac3] {
            let fixture = try await Task21CompressedLifecycleHTTPFixture.start(codec: codec,
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 73_120))
            defer { fixture.shutdown() }
            do {
                let publisher = fixture.publication.publisher
                let binding = try XCTUnwrap(publisher.ticket.participantVector.first?.binding)
                XCTAssertNil(fixture.publication.store.currentFinalPublication(matching: binding))
                XCTAssertEqual(try publisher.publish(ticket: publisher.ticket,
                    now: Task19.second, naturalEnd: true), .published)
                XCTAssertTrue(try XCTUnwrap(publisher.visible?.media[2]).isFinal)
                XCTAssertTrue(try XCTUnwrap(publisher.visible).aacTerminalBindings.isEmpty)
                try await fixture.serveCompletedPublication()
                XCTAssertTrue(waitUntil(timeout: 2) {
                    fixture.publication.store.currentFinalPublication(matching: binding) != nil
                })
                let final = try XCTUnwrap(fixture.publication.store.currentFinalPublication(matching: binding))
                XCTAssertTrue(final.isAudioOnly)
                XCTAssertEqual(final.effectivePlaybackHorizon, Task19.time(6))
                XCTAssertEqual(final.effectivePlaybackHorizon,
                               publisher.visible?.media[2]?.effectivePlaybackHorizon)
            } catch {
                await fixture.shutdownWriter()
                throw error
            }
            await fixture.shutdownWriter()
        }
    }

    func testPausedWindowRequiresItsOwnFrozenInitializationCompletion() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        try fixture.beginPreparationHistory()
        let store = fixture.task19.store
        let playlist = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        let media = try XCTUnwrap(playlist.resources.first)
        XCTAssertEqual(playlist.initializationResources.count, 1)
        let initialization = try XCTUnwrap(playlist.initializationResources.first)
        let map = try XCTUnwrap(store.decodeCoverageMap(for: media))
        let requested = try XCTUnwrap(map.samples.first).presentationRange
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: media)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) {
            store.completedEvidenceSnapshot(for: media)?.isComplete == true
        })
        XCTAssertFalse(store.completedEvidenceSnapshot(for: initialization)?.isComplete == true)

        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        var frozen: PausedWindowCoverageLease? = try .reserve()
        let slot = try XCTUnwrap(frozen).slot
        let mediaSlot = try XCTUnwrap(frozen).retainMetadata(in: store, key: media)
        let initSlot = try XCTUnwrap(frozen).retainMetadata(in: store, key: initialization)
        try XCTUnwrap(frozen).freezeCompletedResources()
        XCTAssertTrue(try XCTUnwrap(frozen).containsCompletedResource(mediaSlot))
        XCTAssertFalse(try XCTUnwrap(frozen).containsCompletedResource(initSlot))
        XCTAssertNil(try store.pausedWindowCoverageReceipt(owner: XCTUnwrap(frozen),
            rendition: .init(rawValue: 1), requested: requested),
            "Completed media cannot certify a merely pinned initialization")

        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: initialization)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) {
            store.completedEvidenceSnapshot(for: initialization)?.isComplete == true
        })
        XCTAssertFalse(try XCTUnwrap(frozen).containsCompletedResource(initSlot))
        XCTAssertNil(try store.pausedWindowCoverageReceipt(owner: XCTUnwrap(frozen),
            rendition: .init(rawValue: 1), requested: requested),
            "Later HTTP completion cannot rewrite an already frozen lease")
        frozen = nil
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)

        var renewed: PausedWindowCoverageLease? = try .reserve()
        XCTAssertEqual(try XCTUnwrap(renewed).slot, slot)
        _ = try XCTUnwrap(renewed).retainMetadata(in: store, key: media)
        _ = try XCTUnwrap(renewed).retainMetadata(in: store, key: initialization)
        try XCTUnwrap(renewed).freezeCompletedResources()
        var dependencies = try store.pausedWindowCoverageReceipt(owner: XCTUnwrap(renewed),
            rendition: .init(rawValue: 1), requested: requested)?.dependencies
        XCTAssertNotNil(dependencies)
        XCTAssertTrue(dependencies?.input(atOrdinal: 0)?.initialization.isComplete == true)
        XCTAssertTrue(dependencies?.input(atOrdinal: 0)?.media.isComplete == true)
        renewed = nil
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes,
            baseline + PausedWindowCoverageLease.reservationBytes)
        XCTAssertFalse(store.preparationLeaseChargeSnapshot(ownerSlot: slot).identities.isEmpty)
        dependencies = nil
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)
        XCTAssertTrue(store.preparationLeaseChargeSnapshot(ownerSlot: slot).identities.isEmpty)
    }

    func testPausedWindowAndStartupCoverageKeepIdenticalDigestsAndGapRejection() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        defer { fixture.shutdown() }
        let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)
        let timeline = try makeRealTimelineEvidence(
            fixture: fixture, snapshot: snapshot, lifecycle: lifecycle)
        let store = fixture.publication.store
        let playlist = try XCTUnwrap(snapshot.media[2])
        let media = try XCTUnwrap(playlist.resources.last)
        let map = try XCTUnwrap(store.decodeCoverageMap(for: media))
        let initialization = try XCTUnwrap(playlist.initializationResources.first {
            store.completedEvidenceSnapshot(for: $0)?.resourceIdentity == map.initializationBackingIdentity
        })
        let requested = try XCTUnwrap(map.samples.first).presentationRange
        let context = Self.makeCoverageContext(rendition: 2, nonce: 72_401,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        let original = fixture.evidenceSource.preparationOwner
        let startup = try XCTUnwrap(store.preparationCoverageReceipt(owner: original,
            context: context, requested: requested))

        let paused = try PausedWindowCoverageLease.reserve()
        _ = try paused.retainMetadata(in: store, key: media)
        _ = try paused.retainMetadata(in: store, key: initialization)
        try paused.freezeCompletedResources()
        let renewed = try XCTUnwrap(store.pausedWindowCoverageReceipt(owner: paused,
            rendition: .init(rawValue: 2), requested: requested))
        XCTAssertEqual(renewed.itemGeneration, startup.itemGeneration)
        XCTAssertEqual(renewed.renditionIdentity, startup.renditionIdentity)
        XCTAssertEqual(renewed.presentationRange, startup.presentationRange)
        XCTAssertEqual(renewed.canonicalCoverageDigest, startup.canonicalCoverageDigest)
        XCTAssertEqual(renewed.dependencies, startup.dependencies)

        let end = try XCTUnwrap(map.samples.last).presentationRange.end
        let gap = try FMP4PresentationRange(start: requested.start,
            duration: end.adding(Task19.time(1)).subtracting(requested.start))
        XCTAssertNil(try store.preparationCoverageReceipt(owner: original,
            context: context, requested: gap))
        XCTAssertNil(try store.pausedWindowCoverageReceipt(owner: paused,
            rendition: .init(rawValue: 2), requested: gap))
        XCTAssertNil(original.coverage(at: 1))
        XCTAssertNil(paused.coverage(at: 1))
        XCTAssertEqual(try store.preparationCoverageReceipt(owner: original,
            context: context, requested: requested)?.canonicalCoverageDigest,
            startup.canonicalCoverageDigest)
    }

    func testPausedWorkspaceMallocBuffersRespectAlignmentAndPhysicalPrechargeBoundaries() throws {
        for count in [1, 16, 17, 24, 31, 32, 384] {
            for _ in 0..<3 {
                let limit = try PausedWorkspaceBuffer<UInt16>.reservationBytes(count: count)
                let storage = try PausedWorkspaceBuffer<UInt16>(count: count, repeating: 0)
                XCTAssertEqual(UInt(bitPattern: storage.values) % UInt(MemoryLayout<UInt16>.alignment), 0)
                XCTAssertLessThanOrEqual(storage.actualBytes, limit)
                for index in 0..<count { storage.values[index] = UInt16(index) }
                XCTAssertEqual(storage.values[count - 1], UInt16(count - 1))
                print("PAUSED_WORKSPACE_MALLOC count=\(count) alignment=\(MemoryLayout<UInt16>.alignment) reserved=\(limit) actual=\(storage.actualBytes)")
                storage.destroy()
            }
        }
        let aligned = try PausedWorkspaceBuffer<SIMD8<UInt64>>(count: 3, repeating: .zero)
        XCTAssertEqual(UInt(bitPattern: aligned.values) % UInt(MemoryLayout<SIMD8<UInt64>>.alignment), 0)
        XCTAssertLessThanOrEqual(aligned.actualBytes,
            try PausedWorkspaceBuffer<SIMD8<UInt64>>.reservationBytes(count: 3))
        aligned.destroy()
        XCTAssertThrowsError(try PausedWorkspaceBuffer<UInt16>.reservationBytes(count: 0))
        XCTAssertThrowsError(try PausedWorkspaceBuffer<UInt16>.reservationBytes(count: Int.max))
        XCTAssertThrowsError(try PausedWorkspaceBuffer<UInt16>(count: 24, repeating: 0, allocator: { _ in nil }))
    }

    func testPausedWorkspacePartialAllocationFailureFreesEveryRawOwnerAndReservation() async throws {
        try await checkPausedWorkspacePartialAllocationFailure(releaseUnrelatedCharge: false)
    }

    func testPausedWorkspaceRollbackKeepsExactChargeWhenAnUnrelated16KiBOwnerRetires() async throws {
        try await checkPausedWorkspacePartialAllocationFailure(releaseUnrelatedCharge: true)
    }

    func testPausedWorkspaceChargeSurvivesUntilTheFinalWorkspaceAliasIsReleased() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let media = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        let owner = try PausedWindowCoverageLease.reserve()
        _ = try owner.retainMetadata(in: store, key: media)
        let contextBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let applicationLedger = PlaybackApplicationChargeLedger.shared
        // Capture before workspace admission, so the final workspace alias must
        // still release its own distinct charge while unrelated owners retire.
        let boundary = try applicationLedger.retainCurrentAllocationsForTesting()
        defer {
            boundary.reservations.forEach(applicationLedger.release)
            XCTAssertEqual(applicationLedger.snapshot(ownedBy: boundary.reservations)
                .registeredReservationCount, 0)
        }
        var workspace: PausedCoverageWorkspace? = try store.reservePausedCoverageWorkspace(owner: owner)
        let limit = try PausedCoverageWorkspace.allocationLimits(
            mapCount: XCTUnwrap(workspace).mapCount, sampleCount: XCTUnwrap(workspace).sampleCount)
        let actual = try XCTUnwrap(workspace?.actualAllocationBytes)
        XCTAssertLessThanOrEqual(actual.ordinals, limit.ordinals)
        XCTAssertLessThanOrEqual(actual.cursors, limit.cursors)
        XCTAssertLessThanOrEqual(actual.heap, limit.heap)
        let admittedCharge = PlaybackResourceContextLedger.shared.chargedBytes
        XCTAssertGreaterThan(admittedCharge, contextBaseline)
        XCTAssertEqual(applicationLedger.chargedBytes, boundary.chargedBytes + limit.total)
        var alias = workspace
        weak let weakWorkspace = workspace
        workspace = nil
        XCTAssertNotNil(weakWorkspace)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, admittedCharge)
        XCTAssertEqual(applicationLedger.chargedBytes, boundary.chargedBytes + limit.total)
        withExtendedLifetime(alias) {}
        alias = nil
        XCTAssertNil(weakWorkspace)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, contextBaseline)
        XCTAssertEqual(applicationLedger.chargedBytes, boundary.chargedBytes)
    }

    func testPausedCoverageWorkspaceReservesBeforeCompletionAndReleasesExactCharge() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let playlist = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        let media = try XCTUnwrap(playlist.resources.first)
        let map = try XCTUnwrap(store.decodeCoverageMap(for: media))
        let initialization = try XCTUnwrap(playlist.initializationResources.first)
        let requested = try XCTUnwrap(map.samples.first).presentationRange
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        for _ in 0..<3 {
            var owner: PausedWindowCoverageLease? = try .reserve()
            _ = try XCTUnwrap(owner).retainMetadata(in: store, key: media)
            _ = try XCTUnwrap(owner).retainMetadata(in: store, key: initialization)
            var workspace: PausedCoverageWorkspace? = try store.reservePausedCoverageWorkspace(
                owner: XCTUnwrap(owner))
            let admitted = try XCTUnwrap(workspace)
            XCTAssertEqual(admitted.mapCount, 1)
            XCTAssertEqual(admitted.sampleCount, map.samples.count)
            XCTAssertLessThanOrEqual(admitted.knownAllocationBytes, admitted.reservationBytes)
            XCTAssertNil(try store.pausedWindowCoverageReceipt(workspace: admitted,
                rendition: .init(rawValue: 1), requested: requested))
            for key in [media, initialization] {
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: fixture.server.path(for: key)).status, 200)
            }
            XCTAssertTrue(waitUntil(timeout: 2) {
                store.completedEvidenceSnapshot(for: media)?.isComplete == true
                    && store.completedEvidenceSnapshot(for: initialization)?.isComplete == true
            })
            try XCTUnwrap(owner).freezeCompletedResources()
            let receipt = try XCTUnwrap(store.pausedWindowCoverageReceipt(workspace: admitted,
                rendition: .init(rawValue: 1), requested: requested))
            // A distinct owner has no cached descriptor, so legacy selection
            // and union validation run independently rather than taking its cache hit.
            let legacy = try PausedWindowCoverageLease.reserve()
            _ = try legacy.retainMetadata(in: store, key: media)
            _ = try legacy.retainMetadata(in: store, key: initialization)
            try legacy.freezeCompletedResources()
            XCTAssertNil(legacy.coverage(at: 0))
            let legacyReceipt = try XCTUnwrap(store.pausedWindowCoverageReceipt(owner: legacy,
                rendition: .init(rawValue: 1), requested: requested))
            XCTAssertEqual(receipt.canonicalCoverageDigest, legacyReceipt.canonicalCoverageDigest)
            XCTAssertEqual(receipt.dependencies, legacyReceipt.dependencies)
            owner = nil
            workspace = nil
            withExtendedLifetime((admitted, receipt, legacy, legacyReceipt)) {}
        }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)
    }

    func testPausedResumeDecodePinsExcludeUnfetchedNoncontributingVideoHold() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let playlist = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        XCTAssertGreaterThanOrEqual(playlist.resources.count, 2)
        let priorKey = playlist.resources[0]
        let nextKey = playlist.resources[1]
        let prior = try XCTUnwrap(store.decodeCoverageMap(for: priorKey))
        let next = try XCTUnwrap(store.decodeCoverageMap(for: nextKey))
        let first = try XCTUnwrap(next.samples.first)
        let requested = first.presentationRange
        let priorEnd = try XCTUnwrap(prior.samples.max {
            CMTimeCompare($0.presentationRange.end.cmTime, $1.presentationRange.end.cmTime) < 0
        }).presentationRange.end
        let hold = try XCTUnwrap(PausedDecodeCoverageOrder.videoHold(map: prior))
        XCTAssertLessThanOrEqual(CMTimeCompare(priorEnd.cmTime, requested.start.cmTime), 0)
        XCTAssertGreaterThan(CMTimeCompare(try priorEnd.adding(hold).cmTime, requested.start.cmTime), 0)
        XCTAssertTrue(first.isRandomAccess)
        XCTAssertEqual(first.nearestRandomAccessOrdinal, first.decodeOrdinal,
            "The next map must decode independently of the prior map")
        let initialization = try XCTUnwrap(playlist.initializationResources.first {
            store.completedEvidenceSnapshot(for: $0)?.resourceIdentity == next.initializationBackingIdentity
        })
        for key in [initialization, nextKey] {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        XCTAssertTrue(waitUntil(timeout: 2) {
            store.completedEvidenceSnapshot(for: initialization)?.isComplete == true
                && store.completedEvidenceSnapshot(for: nextKey)?.isComplete == true
        })
        XCTAssertFalse(store.completedEvidenceSnapshot(for: priorKey)?.isComplete == true)
        let owner = try PausedWindowCoverageLease.reserve()
        try store.retainPausedDecodeClosure(key: priorKey, requested: requested, owner: owner)
        try store.retainPausedDecodeClosure(key: nextKey, requested: requested, owner: owner)
        let workspace = try store.reservePausedCoverageWorkspace(owner: owner)

        XCTAssertEqual(workspace.mapCount, 1,
            "A hold extension cannot admit a map discarded by the exact coverage verifier")
        XCTAssertTrue(store.pausedCoverageBodiesComplete(owner: owner),
            "The unfetched prior map must not gate the independently decodable current interval")
        try owner.freezeCompletedResources()
        let receipt = try XCTUnwrap(store.pausedWindowCoverageReceipt(workspace: workspace,
            rendition: .init(rawValue: 1), requested: requested))
        XCTAssertEqual(receipt.dependencies.count, 1)
        XCTAssertEqual(receipt.dependencies.first?.mediaBackingIdentity, next.resourceIdentity)
        XCTAssertFalse(receipt.dependencies.contains { $0.mediaBackingIdentity == prior.resourceIdentity })
    }

    func testPausedCoverageWorkspaceRejectsExpandedPinsAndInvalidCapacities() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let playlist = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        XCTAssertGreaterThanOrEqual(playlist.resources.count, 2)
        let owner = try PausedWindowCoverageLease.reserve()
        _ = try owner.retainMetadata(in: store, key: playlist.resources[0])
        let workspace = try store.reservePausedCoverageWorkspace(owner: owner)
        _ = try owner.retainMetadata(in: store, key: playlist.resources[1])
        let map = try XCTUnwrap(store.decodeCoverageMap(for: playlist.resources[0]))
        XCTAssertThrowsError(try store.pausedWindowCoverageReceipt(workspace: workspace,
            rendition: .init(rawValue: 1), requested: XCTUnwrap(map.samples.first).presentationRange))
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        for dimensions in [(0, 0), (129, 129), (1, 385), (128, 49_153)] {
            XCTAssertThrowsError(try PausedCoverageWorkspace.allocationLimits(
                mapCount: dimensions.0, sampleCount: dimensions.1))
        }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)
    }

    func testPausedDecodeOrderMatchesExistingNestedReorderedAndHeldFragments() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: key)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) {
            fixture.server.completedEvidence(for: key)?.isComplete == true
        })
        let evidence = try XCTUnwrap(fixture.server.completedEvidence(for: key))
        XCTAssertTrue(evidence.isComplete)
        func range(_ start: Int64, _ duration: Int64) throws -> FMP4PresentationRange {
            try .init(start: .init(value: start, timescale: 100),
                      duration: .init(value: duration, timescale: 100))
        }
        // The latest start has a smaller end than the containing earlier sample.
        // intersection must preserve lexicographic-last semantics, not max(end).
        let ranges = try [range(9, 1), range(0, 20), range(8, 2), range(0, 2)]
        let samples = ranges.enumerated().map { index, range in
            SealedDecodeSampleEntry(decodeOrdinal: UInt16(index), presentationRange: range,
                byteSpan: 8..<16, nearestRandomAccessOrdinal: 0,
                isRandomAccess: index == 0, containsInBandConfiguration: false)
        }
        let map = try SealedDecodeCoverageMap(mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [0..<8], samples: samples)
        let request = try range(0, 30)
        try withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 256) { storage in
            let order = UnsafeMutableBufferPointer(rebasing: storage[..<samples.count])
            try PausedDecodeCoverageOrder.prepare(map: map, ordinals: order)
            let eligibility = try PausedDecodeCoverageOrder.eligibility(map: map, evidence: evidence)
            XCTAssertEqual(try PausedDecodeCoverageOrder.intersection(
                map: map, ordinals: UnsafeBufferPointer(order), requested: ExactMediaInterval(request)),
                try map.intersection(with: request).map(ExactMediaInterval.init))
            var cursor = 0
            var actual: [FMP4PresentationRange] = []
            while let next = try PausedDecodeCoverageOrder.nextRange(map: map,
                ordinals: UnsafeBufferPointer(order), cursor: &cursor,
                requested: ExactMediaInterval(request), eligibility: eligibility) {
                if let previous = actual.last, CMTimeCompare(next.start.cmTime, previous.end.cmTime) <= 0 {
                    let end = CMTimeCompare(next.end.cmTime, previous.end.cmTime) > 0
                        ? next.end : previous.end
                    actual[actual.count - 1] = try .init(start: previous.start,
                        duration: end.subtracting(previous.start))
                } else { actual.append(try .init(start: next.start, duration: next.end.subtracting(next.start))) }
            }
            XCTAssertEqual(actual, try map.coveredFragments(by: evidence, intersecting: request))
        }
        let nearLimit = try SealedDecodeCoverageMap(mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [0..<8],
            samples: [.init(decodeOrdinal: 0,
                presentationRange: .init(start: Task19.time(Int64.max - 3), duration: Task19.time(1)),
                byteSpan: 8..<16, nearestRandomAccessOrdinal: 0,
                isRandomAccess: true, containsInBandConfiguration: false)])
        let nearLimitRequest = nearLimit.samples[0].presentationRange
        XCTAssertThrowsError(try nearLimit.coveredFragments(by: evidence, intersecting: nearLimitRequest))
        XCTAssertThrowsError(try pausedFragments(nearLimit, evidence: evidence, requested: nearLimitRequest))
    }

    func testPausedDecodeIntervalsPreserveNanosecondCursorWithoutDerivedDuration() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: key)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) { fixture.server.completedEvidence(for: key)?.isComplete == true })
        let evidence = try XCTUnwrap(fixture.server.completedEvidence(for: key))
        let cases: [(Int64, ExactMediaTime)] = [
            (0, HLSChecked.zero), (10, HLSChecked.zero),
            (0, ExactMediaTime(value: 1, timescale: 375))
        ]
        for (wholeSeconds, offset) in cases {
            let native = ExactMediaTime(value: wholeSeconds * 1_000_000_000 + 259_475_417,
                                        timescale: 1_000_000_000)
            let sample = try FMP4PresentationRange(
                start: .init(value: wholeSeconds * 375 + 96, timescale: 375),
                duration: .init(value: 8, timescale: 375))
            XCTAssertThrowsError(try sample.end.subtracting(native)) {
                XCTAssertEqual($0 as? HLSTimelineError, .arithmeticOverflow)
            }
            if offset != HLSChecked.zero {
                XCTAssertThrowsError(try native.subtracting(offset)) {
                    XCTAssertEqual($0 as? HLSTimelineError, .arithmeticOverflow)
                }
            }
            let requested = try ExactMediaInterval(start: native, end: sample.end.adding(offset))
            let map = try SealedDecodeCoverageMap(mediaType: .audio,
                sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [0..<8],
                samples: [.init(decodeOrdinal: 0, presentationRange: sample, byteSpan: 8..<16,
                    nearestRandomAccessOrdinal: 0, isRandomAccess: true, containsInBandConfiguration: false)])
            try withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 1) { order in
                try PausedDecodeCoverageOrder.prepare(map: map, ordinals: order)
                let eligibility = try PausedDecodeCoverageOrder.eligibility(map: map, evidence: evidence)
                XCTAssertEqual(try PausedDecodeCoverageOrder.intersection(map: map,
                    ordinals: UnsafeBufferPointer(order), requested: requested,
                    presentationOffset: offset), requested)
                XCTAssertTrue(try PausedDecodeCoverageOrder.canContribute(map: map,
                    requested: requested, presentationOffset: offset))
                var cursor = 0
                XCTAssertEqual(try PausedDecodeCoverageOrder.nextRange(map: map,
                    ordinals: UnsafeBufferPointer(order), cursor: &cursor, requested: requested,
                    eligibility: eligibility, presentationOffset: offset), requested)
                XCTAssertNil(try PausedDecodeCoverageOrder.nextRange(map: map,
                    ordinals: UnsafeBufferPointer(order), cursor: &cursor, requested: requested,
                    eligibility: eligibility, presentationOffset: offset))
            }
        }
    }

    func testExactComparisonAcceptsValidNanosecondPointsBeyondInt64CrossProduct() throws {
        let start = ExactMediaTime(value: 10_259_475_417, timescale: 1_000_000_000)
        let end = try start.adding(ExactMediaTime(value: 3, timescale: 1))
        XCTAssertEqual(try HLSChecked.compare(start, end), -1)
        XCTAssertEqual(try HLSChecked.compare(end, start), 1)
        XCTAssertEqual(try HLSChecked.compare(start, start), 0)
        let minimum = ExactMediaTime(value: .min, timescale: .max)
        let maximum = ExactMediaTime(value: .max, timescale: .max - 1)
        XCTAssertEqual(try HLSChecked.compare(minimum, maximum), -1)
        XCTAssertEqual(try HLSChecked.compare(maximum, minimum), 1)
    }

    func testPausedCoverageWorkspaceRejectsReentryWithoutInvalidatingOuterScope() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let media = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        let owner = try PausedWindowCoverageLease.reserve()
        _ = try owner.retainMetadata(in: store, key: media)
        let workspace = try store.reservePausedCoverageWorkspace(owner: owner)
        let request = try XCTUnwrap(store.decodeCoverageMap(for: media)?.samples.first).presentationRange
        let charged = PlaybackResourceContextLedger.shared.chargedBytes
        try workspace.withExclusiveUse {
            XCTAssertThrowsError(try store.pausedWindowCoverageReceipt(workspace: workspace,
                rendition: .init(rawValue: 1), requested: ExactMediaInterval(request)))
            XCTAssertThrowsError(try workspace.withExclusiveUse { XCTFail("Nested body must not run") })
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, charged)
        }
        XCTAssertNil(try store.pausedWindowCoverageReceipt(workspace: workspace,
            rendition: .init(rawValue: 1), requested: ExactMediaInterval(request)))
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, charged)
    }

    func testPausedCoverageWorkspaceHardCapacityFailureDoesNotAllocateOrLosePins() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let media = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        let owner = try PausedWindowCoverageLease.reserve()
        _ = try owner.retainMetadata(in: store, key: media)
        let ledger = PlaybackResourceContextLedger.shared
        let baseline = ledger.chargedBytes
        let blocker = try ledger.reserve(allocationIdentity: .stable(UUID()),
            bytes: PlaybackResourceContextLedger.hardBytes - baseline)
        var allocationAttempts = 0
        XCTAssertThrowsError(try store.reservePausedCoverageWorkspace(owner: owner, allocator: { bytes in
            allocationAttempts += 1
            return malloc(bytes)
        })) { error in
            XCTAssertEqual(error as? LoopbackHTTPReservationError, .hardCapacityExceeded)
        }
        XCTAssertEqual(allocationAttempts, 0, "Admission failure must precede raw allocation")
        XCTAssertEqual(ledger.chargedBytes, PlaybackResourceContextLedger.hardBytes)
        ledger.release(blocker)
        XCTAssertEqual(ledger.chargedBytes, baseline)
        XCTAssertFalse(store.preparationLeaseChargeSnapshot(ownerSlot: owner.slot).identities.isEmpty)
        let workspace = try store.reservePausedCoverageWorkspace(owner: owner)
        XCTAssertEqual(workspace.mapCount, 1)
    }

    func testPausedCoverageWorkspaceFrozenMissingInitializationCannotGainLaterCompletion() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let playlist = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        let media = try XCTUnwrap(playlist.resources.first)
        let initialization = try XCTUnwrap(playlist.initializationResources.first)
        let owner = try PausedWindowCoverageLease.reserve()
        _ = try owner.retainMetadata(in: store, key: media)
        _ = try owner.retainMetadata(in: store, key: initialization)
        let workspace = try store.reservePausedCoverageWorkspace(owner: owner)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: media)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) { store.completedEvidenceSnapshot(for: media)?.isComplete == true })
        try owner.freezeCompletedResources()
        let request = try XCTUnwrap(store.decodeCoverageMap(for: media)?.samples.first).presentationRange
        XCTAssertNil(try store.pausedWindowCoverageReceipt(workspace: workspace,
            rendition: .init(rawValue: 1), requested: ExactMediaInterval(request)))
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: initialization)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) {
            store.completedEvidenceSnapshot(for: initialization)?.isComplete == true
        })
        XCTAssertNil(try store.pausedWindowCoverageReceipt(workspace: workspace,
            rendition: .init(rawValue: 1), requested: ExactMediaInterval(request)))
        XCTAssertNil(owner.coverage(at: 0))
    }

    func testPausedDecodeOrderRejectsMissingCommonSampleAndRAPPrefixBytes() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: key), headers: ["Range": "bytes=16-23"]).status, 206)
        XCTAssertTrue(waitUntil(timeout: 2) {
            fixture.server.completedEvidence(for: key)?.covers(16..<24) == true
        })
        let evidence = try XCTUnwrap(fixture.server.completedEvidence(for: key))
        XCTAssertFalse(evidence.covers(0..<16))
        func sample(_ ordinal: UInt16, span: Range<Int>, start: Int64) throws -> SealedDecodeSampleEntry {
            .init(decodeOrdinal: ordinal,
                presentationRange: try .init(start: Task19.time(start, 100), duration: Task19.time(2, 100)),
                byteSpan: span, nearestRandomAccessOrdinal: 0, isRandomAccess: ordinal == 0,
                containsInBandConfiguration: false)
        }
        let missingCommon = try SealedDecodeCoverageMap(mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [0..<8],
            samples: [sample(0, span: 16..<24, start: 0)])
        let missingSample = try SealedDecodeCoverageMap(mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [16..<24],
            samples: [sample(0, span: 8..<16, start: 0)])
        let missingRAP = try SealedDecodeCoverageMap(mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [16..<24],
            samples: [sample(0, span: 8..<16, start: 0), sample(1, span: 16..<24, start: 2)])
        let request = try FMP4PresentationRange(start: Task19.time(0, 100), duration: Task19.time(4, 100))
        for map in [missingCommon, missingSample, missingRAP] {
            XCTAssertEqual(try pausedFragments(map, evidence: evidence, requested: request), [])
            XCTAssertEqual(try pausedFragments(map, evidence: evidence, requested: request),
                           try map.coveredFragments(by: evidence, intersecting: request))
        }
        // A held frame that ends at the requested start cannot supply coverage.
        let before = try SealedDecodeCoverageMap(mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [16..<24],
            samples: [sample(0, span: 16..<24, start: 0)])
        let following = try FMP4PresentationRange(start: Task19.time(2, 100), duration: Task19.time(2, 100))
        XCTAssertEqual(try pausedFragments(before, evidence: evidence, requested: following), [])
    }

    func testPausedTimeHeapJoinsComplementaryBFrameFragmentsAndRejectsRealGap() throws {
        func range(_ start: Int64, _ duration: Int64) throws -> FMP4PresentationRange {
            try .init(start: Task19.time(start, 100), duration: Task19.time(duration, 100))
        }
        let firstMap = try [range(0, 8), range(20, 4)]
        let complement = try [range(8, 8), range(16, 8)]
        let realGap = try [range(9, 7), range(16, 8)]
        let requested = try range(0, 24)
        for (other, expected) in [(complement, true), (realGap, false)] {
            let maps = [firstMap, other]
            var positions = [0, 0]
            var current = [maps[0][0], maps[1][0]]
            try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 2) { heap in
                var count = 0
                for index in 0..<2 {
                    try PausedCoverageTimeHeap.insert(UInt8(index), storage: heap,
                        count: &count, rangeAt: { ExactMediaInterval(current[$0]) })
                }
                var cursor = requested.start
                var gap = false
                var emitted = 0
                while count > 0 {
                    let index = Int(try PausedCoverageTimeHeap.pop(storage: heap,
                        count: &count, rangeAt: { ExactMediaInterval(current[$0]) }))
                    let next = current[index]
                    if CMTimeCompare(next.start.cmTime, cursor.cmTime) > 0 { gap = true }
                    if !gap, CMTimeCompare(next.end.cmTime, cursor.cmTime) > 0 { cursor = next.end }
                    emitted += 1
                    positions[index] += 1
                    if positions[index] < maps[index].count {
                        current[index] = maps[index][positions[index]]
                        try PausedCoverageTimeHeap.insert(UInt8(index), storage: heap,
                            count: &count, rangeAt: { ExactMediaInterval(current[$0]) })
                    }
                }
                XCTAssertEqual(emitted, 4, "Every dependency stream must be drained")
                XCTAssertEqual(!gap && cursor == requested.end, expected)
            }
        }
    }

    func testPausedCoverageWorkspaceReportsSerializedVerificationAndPhysicalComponents() async throws {
        let fixture = try await Task20HTTPFixture.start(audioCount: 3)
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
        let owner = try PausedWindowCoverageLease.reserve()
        // All genuine currently published video/audio maps, not an authority-bypassing fixture.
        for playlist in snapshot.media.values {
            for key in playlist.initializationResources + playlist.resources {
                _ = try owner.retainMetadata(in: store, key: key)
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: fixture.server.path(for: key)).status, 200)
            }
        }
        XCTAssertTrue(waitUntil(timeout: 2) {
            snapshot.media.values.allSatisfy { playlist in
                (playlist.initializationResources + playlist.resources).allSatisfy {
                    store.completedEvidenceSnapshot(for: $0)?.isComplete == true
                }
            }
        })
        let admissionStart = ContinuousClock.now
        let workspace = try store.reservePausedCoverageWorkspace(owner: owner)
        let admissionDuration = admissionStart.duration(to: .now)
        try owner.freezeCompletedResources()
        let video = try XCTUnwrap(snapshot.media[1])
        let firstMap = try XCTUnwrap(store.decodeCoverageMap(for: XCTUnwrap(video.resources.first)))
        let lastMap = try XCTUnwrap(store.decodeCoverageMap(for: XCTUnwrap(video.resources.last)))
        let audio = try XCTUnwrap(snapshot.media[2])
        let firstAudioMap = try XCTUnwrap(store.decodeCoverageMap(for: XCTUnwrap(audio.resources.first)))
        let lastAudioMap = try XCTUnwrap(store.decodeCoverageMap(for: XCTUnwrap(audio.resources.last)))
        let videoStart = try XCTUnwrap(firstMap.samples.min {
            CMTimeCompare($0.presentationRange.start.cmTime, $1.presentationRange.start.cmTime) < 0
        }).presentationRange.start
        let audioStart = try XCTUnwrap(firstAudioMap.samples.min {
            CMTimeCompare($0.presentationRange.start.cmTime, $1.presentationRange.start.cmTime) < 0
        }).presentationRange.start
        let videoEnd = try XCTUnwrap(lastMap.samples.max {
            CMTimeCompare($0.presentationRange.end.cmTime, $1.presentationRange.end.cmTime) < 0
        }).presentationRange.end
        let audioEnd = try XCTUnwrap(lastAudioMap.samples.max {
            CMTimeCompare($0.presentationRange.end.cmTime, $1.presentationRange.end.cmTime) < 0
        }).presentationRange.end
        let start = CMTimeCompare(videoStart.cmTime, audioStart.cmTime) > 0 ? videoStart : audioStart
        let end = CMTimeCompare(videoEnd.cmTime, audioEnd.cmTime) < 0 ? videoEnd : audioEnd
        XCTAssertGreaterThan(CMTimeCompare(end.cmTime, start.cmTime), 0)
        let requested = try FMP4PresentationRange(start: start, duration: end.subtracting(start))
        let verificationStart = ContinuousClock.now
        let videoReceipt = try store.pausedWindowCoverageReceipt(workspace: workspace,
            rendition: .init(rawValue: 1), requested: requested)
        let videoVerified = ContinuousClock.now
        let audioReceipt = try store.pausedWindowCoverageReceipt(workspace: workspace,
            rendition: .init(rawValue: 2), requested: requested)
        let audioVerified = ContinuousClock.now
        XCTAssertNotNil(videoReceipt)
        XCTAssertNotNil(audioReceipt)
        XCTAssertEqual(owner.coverage(at: 0)?.rendition, .init(rawValue: 1))
        XCTAssertEqual(owner.coverage(at: 1)?.rendition, .init(rawValue: 2))
        let actual = try XCTUnwrap(workspace.actualAllocationBytes)
        let videoDuration = verificationStart.duration(to: videoVerified)
        let audioDuration = videoVerified.duration(to: audioVerified)
        let sequentialDuration = verificationStart.duration(to: audioVerified)
        var report = "PAUSED_WORKSPACE maps=\(workspace.mapCount) samples=\(workspace.sampleCount) "
        report += "root=\(actual.root) ordinals=\(actual.ordinals) cursors=\(actual.cursors) heap=\(actual.heap) "
        report += "context=\(actual.context) application=\(actual.application) reserved=\(workspace.reservationBytes) "
        report += "serializedAdmission=\(admissionDuration) "
        report += "videoVerification=\(videoDuration) "
        report += "audioVerification=\(audioDuration) "
        report += "sequentialVerification=\(sequentialDuration) "
        report += "sourceMappingAuthorityProven=false"
        print(report)
        let ceiling = try PausedCoverageWorkspace.allocationLimits(mapCount: 128, sampleCount: 32_768)
        print("PAUSED_WORKSPACE_BOUND maps=128 samples=32768 root=\(ceiling.root) "
            + "ordinals=\(ceiling.ordinals) cursors=\(ceiling.cursors) heap=\(ceiling.heap) "
            + "context=\(ceiling.context) application=\(ceiling.application) total=\(ceiling.total) "
            + "actualAllocation=false actualAdmissionAttempt=false")
        // This is a report, not a timing success gate or a 128x256 full-store claim.
    }

    func testPausedDecodeKernelReports128By256ReverseOverlapAndGapWorkloads() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: key)).status, 200)
        XCTAssertTrue(waitUntil(timeout: 2) { fixture.server.completedEvidence(for: key)?.isComplete == true })
        let evidence = try XCTUnwrap(fixture.server.completedEvidence(for: key))
        XCTAssertTrue(evidence.isComplete)
        for scenario in ["reverse", "overlap", "gaps"] {
            let maps = try (0..<128).map { mapIndex in
                try SealedDecodeCoverageMap(mediaType: .video,
                    sealedBodyLength: evidence.sealedBodyLength, commonByteSpans: [0..<8],
                    samples: (0..<256).map { index in
                        let base = scenario == "overlap" ? 0 : mapIndex * 256
                        let tick = (base + 255 - index) * (scenario == "gaps" ? 5 : 1)
                        return SealedDecodeSampleEntry(decodeOrdinal: UInt16(index),
                            presentationRange: try .init(start: Task19.time(Int64(tick), 100),
                                duration: Task19.time(1, 100)), byteSpan: 8..<16,
                            nearestRandomAccessOrdinal: 0, isRandomAccess: index == 0,
                            containsInBandConfiguration: false)
                    })
            }
            let requestedTicks: Int64 = scenario == "overlap" ? 256
                : scenario == "gaps" ? 163_840 : 32_768
            let request = try FMP4PresentationRange(start: Task19.time(0, 100),
                duration: Task19.time(requestedTicks, 100))
            let storage = UnsafeMutablePointer<UInt16>.allocate(capacity: 32_768)
            storage.initialize(repeating: 0, count: 32_768)
            defer { storage.deinitialize(count: 32_768); storage.deallocate() }
            let begin = ContinuousClock.now
            for index in maps.indices {
                try PausedDecodeCoverageOrder.prepare(map: maps[index],
                    ordinals: .init(start: storage + index * 256, count: 256))
            }
            let sorted = ContinuousClock.now
            let eligibility = try maps.map {
                try PausedDecodeCoverageOrder.eligibility(map: $0, evidence: evidence)
            }
            let eligibilityComputed = ContinuousClock.now
            var positions = Array(repeating: 0, count: 128)
            var current = Array<ExactMediaInterval?>(repeating: nil, count: 128)
            let heapBacking = UnsafeMutablePointer<UInt8>.allocate(capacity: 128)
            heapBacking.initialize(repeating: 0, count: 128)
            defer { heapBacking.deinitialize(count: 128); heapBacking.deallocate() }
            let heap = UnsafeMutableBufferPointer(start: heapBacking, count: 128)
            var heapCount = 0
            func advance(_ index: Int) throws {
                current[index] = try PausedDecodeCoverageOrder.nextRange(map: maps[index],
                    ordinals: .init(start: storage + index * 256, count: 256), cursor: &positions[index],
                    requested: ExactMediaInterval(request), eligibility: eligibility[index])
            }
            for index in maps.indices {
                try advance(index)
                if current[index] != nil {
                    try PausedCoverageTimeHeap.insert(UInt8(index), storage: heap,
                        count: &heapCount, rangeAt: { current[$0]! })
                }
            }
            XCTAssertEqual(heapCount, 128)
            var cursor = request.start
            var gap = false
            var emitted = 0
            while heapCount > 0 {
                let index = Int(try PausedCoverageTimeHeap.pop(storage: heap,
                    count: &heapCount, rangeAt: { current[$0]! }))
                let range = try XCTUnwrap(current[index])
                if CMTimeCompare(range.start.cmTime, cursor.cmTime) > 0 { gap = true }
                if !gap, CMTimeCompare(range.end.cmTime, cursor.cmTime) > 0 { cursor = range.end }
                emitted += 1
                try advance(index)
                if current[index] != nil {
                    try PausedCoverageTimeHeap.insert(UInt8(index), storage: heap,
                        count: &heapCount, rangeAt: { current[$0]! })
                }
            }
            let end = ContinuousClock.now
            XCTAssertEqual(emitted, 32_768)
            XCTAssertTrue(positions.allSatisfy { $0 == 256 })
            XCTAssertEqual(!gap && cursor == request.end, scenario != "gaps")
            print("PAUSED_KERNEL scenario=\(scenario) maps=128 samples=32768 "
                + "ordinalBacking=\(malloc_size(storage)) heapBacking=\(malloc_size(heapBacking)) "
                + "sort=\(begin.duration(to: sorted)) "
                + "eligibility=\(sorted.duration(to: eligibilityComputed)) "
                + "heapMergeAndIteration=\(eligibilityComputed.duration(to: end)) "
                + "syntheticHeapMergeMeasured=true authenticatedStore=false domainHoldMeasured=false "
                + "admissionProven=false")
        }
    }

    func testPausedDecodeOrderHandles256ReverseOrdinalsAndVideoHoldOverflow() throws {
        var samples: [SealedDecodeSampleEntry] = []
        samples.reserveCapacity(256)
        for index in 0..<256 {
            let start = ExactMediaTime(value: Int64(255 - index), timescale: 100)
            let duration = ExactMediaTime(value: 1, timescale: 100)
            let range = try FMP4PresentationRange(start: start, duration: duration)
            let sample = SealedDecodeSampleEntry(decodeOrdinal: UInt16(index),
                presentationRange: range, byteSpan: 8..<16,
                nearestRandomAccessOrdinal: 0, isRandomAccess: index == 0,
                containsInBandConfiguration: false)
            samples.append(sample)
        }
        let map = try SealedDecodeCoverageMap(mediaType: .video, sealedBodyLength: 16,
            commonByteSpans: [0..<8], samples: samples)
        try withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 256) { storage in
            try PausedDecodeCoverageOrder.prepare(map: map, ordinals: storage)
            XCTAssertEqual(Array(storage), Array((0...255).reversed()).map(UInt16.init))
        }
        let overflow = try SealedDecodeCoverageMap(mediaType: .video, sealedBodyLength: 16,
            commonByteSpans: [0..<8], samples: [.init(decodeOrdinal: 0,
                presentationRange: .init(start: .init(value: 0, timescale: 1),
                    duration: .init(value: Int64.max / 2, timescale: 1)),
                byteSpan: 8..<16, nearestRandomAccessOrdinal: 0,
                isRandomAccess: true, containsInBandConfiguration: false)])
        try withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 1) { storage in
            try PausedDecodeCoverageOrder.prepare(map: overflow, ordinals: storage)
            XCTAssertThrowsError(try PausedDecodeCoverageOrder.videoHold(map: overflow))
        }
    }

    func testStartupCancellationClosesPreparedStoreAndCloseRejectsNewAccepts() async throws {
        let entered = XCTestExpectation(description: "startup preparation entered")
        let released = Task20StartupPreparationGate()
        let harnessBox = LockedHarness()
        let task = Task {
            try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(itemGeneration: 19, now: { 0 },
                logger: { _ in }, responseFailure: { _, _ in }) { capability in
                let harness = try await Task19Harness(loopbackSession: capability)
                try await harness.initial()
                harnessBox.value = harness
                entered.fulfill()
                await released.waitUntilReleased()
                XCTAssertTrue(Task.isCancelled, "prepare 必须保持挂起直到取消之后的显式 release")
                var declaration = try Task19.declaration()
                declaration.token = capability.value
                return LoopbackPreparedPublication(store: harness.store, declaration: declaration,
                    snapshot: try XCTUnwrap(harness.publisher.visible))
            }
        }
        let enteredResult = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(enteredResult, .completed)
        task.cancel()
        XCTAssertEqual(harnessBox.value?.store.isClosed, false,
                       "取消请求不能在 prepare gate 释放前提前结算 store")
        await released.release()
        do {
            _ = try await task.value
            XCTFail("prepare 后取消必须由统一 startup owner 封闭失败")
        } catch is CancellationError {}
        XCTAssertTrue(try XCTUnwrap(harnessBox.value).store.isClosed)

        let fixture = try await Task20HTTPFixture.start()
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        let path = try fixture.server.path(for: key)
        let ticket = fixture.server.closeAdmission()
        var sockets: [ConnectedSocket] = []
        for _ in 0..<8 { if let socket = try? ConnectedSocket(port: fixture.server.port) { sockets.append(socket) } }
        defer { sockets.removeAll(); try? fixture.server.drain(cleanupTicket: ticket); try? fixture.server.retire(cleanupTicket: ticket) }
        XCTAssertTrue(waitUntil { fixture.server.usage.connections == 0 })
        XCTAssertLessThanOrEqual(fixture.server.usage.maximumConnections, 16,
                                 "closed accept 仍须共用生产 hard gate")
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: path.replacingOccurrences(of: path.split(separator: "/").last.map(String.init) ?? "",
                                               with: "999999.m4s")).status, 404)
    }

    private func checkPausedWorkspacePartialAllocationFailure(releaseUnrelatedCharge: Bool) async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let store = fixture.task19.store
        let media = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        let map = try XCTUnwrap(store.decodeCoverageMap(for: media))
        let workspaceBytes = try PausedCoverageWorkspace.allocationLimits(
            mapCount: 1, sampleCount: map.samples.count).total
        let owner = try PausedWindowCoverageLease.reserve()
        _ = try owner.retainMetadata(in: store, key: media)
        let applicationLedger = PlaybackApplicationChargeLedger.shared
        for failureAt in 1...3 {
            let unrelated = try (releaseUnrelatedCharge
                ? applicationLedger.reserve(allocationIdentity: UUID(), bytes: 16 * 1_024) : nil)
            defer { if let unrelated { applicationLedger.release(unrelated) } }
            let contextBaseline = PlaybackResourceContextLedger.shared.chargedBytes
            // Retain only pre-existing allocations. The workspace's later
            // reservation remains outside this boundary, so a leak still fails.
            let boundary = try applicationLedger.retainCurrentAllocationsForTesting()
            defer {
                boundary.reservations.forEach(applicationLedger.release)
                XCTAssertEqual(applicationLedger.snapshot(ownedBy: boundary.reservations)
                    .registeredReservationCount, 0)
            }
            var attempts = 0
            var allocated: [UInt] = []
            var freed: [UInt] = []
            XCTAssertThrowsError(try store.reservePausedCoverageWorkspace(owner: owner, allocator: { bytes in
                attempts += 1
                XCTAssertEqual(applicationLedger.chargedBytes, boundary.chargedBytes + workspaceBytes,
                    "The workspace must own its full additional reservation before raw allocation")
                guard attempts != failureAt else {
                    // Force the unrelated release between sampling and rollback;
                    // an unretained process-wide baseline would fall by 16 KiB.
                    if let unrelated { applicationLedger.release(unrelated) }
                    return nil
                }
                let pointer = malloc(bytes)
                if let pointer { allocated.append(UInt(bitPattern: pointer)) }
                return pointer
            }, deallocator: { pointer in
                freed.append(UInt(bitPattern: pointer))
                free(pointer)
            })) { error in
                XCTAssertEqual(error as? LoopbackHTTPReservationError, .hardCapacityExceeded)
            }
            XCTAssertEqual(attempts, failureAt)
            XCTAssertEqual(freed.sorted(), allocated.sorted())
            XCTAssertEqual(Set(freed).count, freed.count)
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, contextBaseline)
            XCTAssertEqual(applicationLedger.chargedBytes, boundary.chargedBytes)
            if let unrelated {
                XCTAssertEqual(applicationLedger.snapshot(ownedBy: [unrelated]).registeredReservationCount, 0)
            }
        }
    }

    private func pausedFragments(_ map: SealedDecodeCoverageMap,
                                 evidence: CompletedBodyEvidenceSnapshot,
                                 requested: FMP4PresentationRange) throws -> [FMP4PresentationRange] {
        try withUnsafeTemporaryAllocation(of: UInt16.self, capacity: map.samples.count) { order in
            try PausedDecodeCoverageOrder.prepare(map: map, ordinals: order)
            let eligibility = try PausedDecodeCoverageOrder.eligibility(map: map, evidence: evidence)
            var cursor = 0
            var ranges: [FMP4PresentationRange] = []
            while let next = try PausedDecodeCoverageOrder.nextRange(map: map,
                ordinals: UnsafeBufferPointer(order), cursor: &cursor,
                requested: ExactMediaInterval(requested), eligibility: eligibility) {
                if let previous = ranges.last,
                   CMTimeCompare(next.start.cmTime, previous.end.cmTime) <= 0 {
                    let end = CMTimeCompare(next.end.cmTime, previous.end.cmTime) > 0 ? next.end : previous.end
                    ranges[ranges.count - 1] = try .init(start: previous.start,
                        duration: end.subtracting(previous.start))
                } else { ranges.append(try .init(start: next.start, duration: next.end.subtracting(next.start))) }
            }
            return ranges
        }
    }
}
