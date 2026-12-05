// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import SwiftData
import XCTest
@testable import VPlayerCore

@MainActor
final class SwiftDataEPGStagingTests: XCTestCase {
    private typealias Helpers = SwiftDataStoreTestHelpers

    func testEPGCoverageEndReportsLatestStopAndIsNilWithoutProgrammes() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let coverageWithoutEPG = try await store.epgCoverageEnd(profileID: profile.id)
        XCTAssertNil(coverageWithoutEPG)

        let channelOnlyURL = try Helpers.temporaryXML(
            "<tv><channel id=\"news\"><display-name>News</display-name></channel></tv>"
        )
        defer { try? FileManager.default.removeItem(at: channelOnlyURL) }
        _ = try await store.installEPG(
            profileID: profile.id,
            fileURL: channelOnlyURL,
            fetchedAt: Helpers.date(20)
        )
        let coverageWithoutProgrammes = try await store.epgCoverageEnd(profileID: profile.id)
        XCTAssertNil(coverageWithoutProgrammes)

        // The latest stop wins even when it belongs to a channel other than the
        // one carrying the latest start.
        let scheduleURL = try Helpers.temporaryXML(
            """
            <tv>
              <channel id="news"><display-name>News</display-name></channel>
              <channel id="film"><display-name>Film</display-name></channel>
              <programme channel="news" start="20260718150000 Z" stop="20260718160000 Z">
                <title>Bulletin</title>
              </programme>
              <programme channel="film" start="20260718140000 Z" stop="20260718183000 Z">
                <title>Feature</title>
              </programme>
            </tv>
            """
        )
        defer { try? FileManager.default.removeItem(at: scheduleURL) }
        _ = try await store.installEPG(
            profileID: profile.id,
            fileURL: scheduleURL,
            fetchedAt: Helpers.date(30)
        )

        let coverageEnd = try await store.epgCoverageEnd(profileID: profile.id)
        XCTAssertEqual(coverageEnd, ISO8601DateFormatter().date(from: "2026-07-18T18:30:00Z"))
    }

    func testMalformedEPGReplacementThrowsAndLeavesPreviousSnapshotQueryable() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let validURL = try Helpers.temporaryXML(
            """
            <tv>
              <channel id="news"><display-name>News</display-name></channel>
              <programme channel="news" start="20260718150000 Z" stop="20260718160000 Z">
                <title>Bulletin</title>
              </programme>
            </tv>
            """
        )
        defer { try? FileManager.default.removeItem(at: validURL) }
        let summary = try await store.installEPG(
            profileID: profile.id,
            fileURL: validURL,
            fetchedAt: Helpers.date(20)
        )
        XCTAssertEqual(
            summary,
            XMLTVParseSummary(
                channelCount: 1,
                programmeCount: 1,
                coverageEnd: ISO8601DateFormatter().date(from: "2026-07-18T16:00:00Z")
            )
        )
        let initialProgrammeCount = try await store.epgProgrammeCount(profileID: profile.id)
        XCTAssertEqual(initialProgrammeCount, 1)

        let malformedURL = Helpers.fixtureURL("epg/malformed.xml", bundleClass: Self.self)
        _ = await XCTAssertThrowsErrorAsync {
            _ = try await store.installEPG(
                profileID: profile.id,
                fileURL: malformedURL,
                fetchedAt: Helpers.date(30)
            )
        }

        let epgChannels = try await store.epgChannels(profileID: profile.id)
        let programmeCountAfterFailedReplacement = try await store.epgProgrammeCount(
            profileID: profile.id
        )
        XCTAssertEqual(programmeCountAfterFailedReplacement, 1)
        let programmes = try await store.programmes(
            profileID: profile.id,
            xmltvChannelID: "news",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        XCTAssertEqual(epgChannels.map(\.id), ["news"])
        XCTAssertEqual(programmes.map(\.title), ["Bulletin"])
    }

    func testDuplicateXMLTVChannelIDsRejectReplacementAndCleanStaging() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(
            "<tv><channel id=\"original\"><display-name>Original</display-name></channel></tv>"
        )
        let duplicateURL = try Helpers.temporaryXML(
            """
            <tv>
              <channel id="duplicate"><display-name>First</display-name></channel>
              <channel id="duplicate"><display-name>Second</display-name></channel>
            </tv>
            """
        )
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: duplicateURL)
        }
        _ = try await store.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(20)
        )
        try await store.recordSuccess(profileID: profile.id, resource: .epg, at: Helpers.date(25))

        _ = await XCTAssertThrowsErrorAsync {
            _ = try await store.installEPG(
                profileID: profile.id,
                fileURL: duplicateURL,
                fetchedAt: Helpers.date(30)
            )
        }

        let activeChannels = try await store.epgChannels(profileID: profile.id)
        let profiles = try await store.profiles()
        let currentProfile = try XCTUnwrap(profiles.first)
        let snapshotHeaders = try ModelContext(container).fetch(FetchDescriptor<EPGSnapshotRecord>())
        let inventory = try Helpers.snapshotInventory(container)
        XCTAssertEqual(activeChannels.map(\.id), ["original"])
        XCTAssertEqual(currentProfile.epgStatus.state, .succeeded)
        XCTAssertEqual(currentProfile.epgStatus.lastSuccessAt, Helpers.date(25))
        XCTAssertEqual(snapshotHeaders.count, 1)
        XCTAssertEqual(snapshotHeaders.first?.channelCount, 1)
        XCTAssertEqual(inventory.playlistHeaderIDs, [])
        XCTAssertEqual(inventory.channels, [])
        XCTAssertEqual(inventory.epgHeaderIDs, snapshotHeaders.map(\.id))
        XCTAssertEqual(inventory.epgChannels.map(\.valueID), ["original"])
        XCTAssertEqual(inventory.programmes, [])
    }

    func testDuplicateXMLTVProgrammeStableIDsImportOnceAndKeepFirstMetadata() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(
            """
            <tv>
              <channel id="original"><display-name>Original</display-name></channel>
              <programme channel="original" start="20260718150000 Z" stop="20260718160000 Z">
                <title>Original Show</title>
              </programme>
            </tv>
            """
        )
        let duplicateURL = try Helpers.temporaryXML(
            """
            <tv>
              <channel id="replacement"><display-name>Replacement</display-name></channel>
              <programme channel="replacement" start="20260718150000 Z" stop="20260718160000 Z">
                <title>Duplicated Show</title>
                <sub-title>First metadata</sub-title>
              </programme>
              <programme channel="replacement" start="20260718150000 Z" stop="20260718160000 Z">
                <title>Duplicated Show</title>
                <sub-title>Second metadata</sub-title>
              </programme>
            </tv>
            """
        )
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: duplicateURL)
        }
        _ = try await store.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(20)
        )
        try await store.recordSuccess(profileID: profile.id, resource: .epg, at: Helpers.date(25))

        let summary = try await store.installEPG(
            profileID: profile.id,
            fileURL: duplicateURL,
            fetchedAt: Helpers.date(30)
        )
        await store.waitForPendingBackgroundCleanup()

        let activeChannels = try await store.epgChannels(profileID: profile.id)
        let activeProgrammes = try await store.programmes(
            profileID: profile.id,
            xmltvChannelID: "replacement",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        let profiles = try await store.profiles()
        let currentProfile = try XCTUnwrap(profiles.first)
        let snapshotHeaders = try ModelContext(container).fetch(FetchDescriptor<EPGSnapshotRecord>())
        let inventory = try Helpers.snapshotInventory(container)
        XCTAssertEqual(
            summary,
            XMLTVParseSummary(
                channelCount: 1,
                programmeCount: 1,
                coverageEnd: ISO8601DateFormatter().date(from: "2026-07-18T16:00:00Z")
            )
        )
        XCTAssertEqual(activeChannels.map(\.id), ["replacement"])
        XCTAssertEqual(activeProgrammes.map(\.title), ["Duplicated Show"])
        XCTAssertEqual(activeProgrammes.map(\.subtitle), ["First metadata"])
        XCTAssertEqual(currentProfile.epgStatus.state, .succeeded)
        XCTAssertEqual(currentProfile.epgStatus.lastSuccessAt, Helpers.date(25))
        XCTAssertEqual(snapshotHeaders.count, 1)
        XCTAssertEqual(snapshotHeaders.first?.programmeCount, 1)
        XCTAssertEqual(inventory.playlistHeaderIDs, [])
        XCTAssertEqual(inventory.channels, [])
        XCTAssertEqual(inventory.epgHeaderIDs, snapshotHeaders.map(\.id))
        XCTAssertEqual(inventory.epgChannels.map(\.valueID), ["replacement"])
        XCTAssertEqual(inventory.programmes.map(\.valueID), [activeProgrammes[0].id])
    }

    func testEPGPointerSaveFailurePreservesOldPointerAndRemovesAllStagingRows() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalPlaylist = Helpers.channel(profileID: profile.id, name: "Original playlist", path: "original")
        let originalURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "original", title: "Original"))
        let replacementURL = try Helpers.temporaryXML(
            Helpers.singleProgrammeXMLTV(channelID: "replacement", title: "Replacement")
        )
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        try await initialStore.installPlaylist(
            profileID: profile.id,
            channels: [originalPlaylist],
            fetchedAt: Helpers.date(20)
        )
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(25)
        )
        try await initialStore.recordSuccess(profileID: profile.id, resource: .playlist, at: Helpers.date(30))
        try await initialStore.recordFailure(
            profileID: profile.id,
            resource: .epg,
            summary: "EPG refresh failed after the valid snapshot",
            at: Helpers.date(35)
        )
        let originalPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let originalProfiles = try await initialStore.profiles()
        let originalProfile = try XCTUnwrap(originalProfiles.first)
        let originalPlaylistResults = try await initialStore.channels(profileID: profile.id)
        let originalEPGChannels = try await initialStore.epgChannels(profileID: profile.id)
        let originalProgrammes = try await initialStore.programmes(
            profileID: profile.id,
            xmltvChannelID: "original",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        let originalInventory = try Helpers.snapshotInventory(container)
        let failingStore = Helpers.makeStore(container: container, failingSave: .epgPointer)

        let error = await XCTAssertThrowsErrorAsync {
            _ = try await failingStore.installEPG(
                profileID: profile.id,
                fileURL: replacementURL,
                fetchedAt: Helpers.date(30)
            )
        }

        XCTAssertEqual(error as? InjectedSaveError, .expected)
        let pointersAfterFailure = try Helpers.snapshotPointers(container, profileID: profile.id)
        let profilesAfterFailure = try await failingStore.profiles()
        let profileAfterFailure = try XCTUnwrap(profilesAfterFailure.first)
        let playlistAfterFailure = try await failingStore.channels(profileID: profile.id)
        let epgChannelsAfterFailure = try await failingStore.epgChannels(profileID: profile.id)
        let programmesAfterFailure = try await failingStore.programmes(
            profileID: profile.id,
            xmltvChannelID: "original",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        XCTAssertEqual(pointersAfterFailure.playlist, originalPointers.playlist)
        XCTAssertEqual(pointersAfterFailure.epg, originalPointers.epg)
        XCTAssertEqual(profileAfterFailure.m3uStatus, originalProfile.m3uStatus)
        XCTAssertEqual(profileAfterFailure.epgStatus, originalProfile.epgStatus)
        XCTAssertEqual(playlistAfterFailure, originalPlaylistResults)
        XCTAssertEqual(epgChannelsAfterFailure, originalEPGChannels)
        XCTAssertEqual(programmesAfterFailure, originalProgrammes)
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: originalInventory)
    }

    func testEPGSinkFinishPropagatesCancellationBeforeFinalFlush() throws {
        let cancellation = CancellationOccurrenceProbe(failingAt: 2)
        let batches = EPGBatchRecorder()
        let sink = EPGPersistenceSink(
            cancellationCheck: { try cancellation.check() },
            persistBatch: { batches.persist($0) }
        )
        try sink.accept(channel: EPGChannel(
            id: "guide",
            displayNames: ["Guide"],
            iconURL: nil
        ))

        XCTAssertThrowsError(try sink.finish()) { error in
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(batches.recorded.count, 0)
    }

    func testEPGSinkFinishPropagatesCancellationAfterFinalBatchPersistence() throws {
        let cancellation = CancellationOccurrenceProbe(failingAt: 3)
        let batches = EPGBatchRecorder()
        let sink = EPGPersistenceSink(
            cancellationCheck: { try cancellation.check() },
            persistBatch: { batches.persist($0) }
        )
        try sink.accept(channel: EPGChannel(
            id: "guide",
            displayNames: ["Guide"],
            iconURL: nil
        ))

        XCTAssertThrowsError(try sink.finish()) { error in
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(batches.recorded.count, 1)
        XCTAssertEqual(batches.recorded.first?.channels.map(\.id), ["guide"])
        XCTAssertEqual(batches.recorded.first?.programmes, [])
    }

    func testEPGSinkPersistsExactCombinedBatchSizesWithoutDroppingOrDuplicatingEvents() throws {
        let batches = EPGBatchRecorder()
        let sink = EPGPersistenceSink(
            cancellationCheck: {},
            persistBatch: { batches.persist($0) }
        )
        try sink.accept(channel: EPGChannel(
            id: "guide",
            displayNames: ["Guide"],
            iconURL: nil
        ))
        let expectedProgrammeIDs = (0..<1_001).map { "programme-\($0)" }
        for (index, id) in expectedProgrammeIDs.enumerated() {
            try sink.accept(programme: Programme(
                id: id,
                xmltvChannelID: "guide",
                start: Helpers.date(TimeInterval(index)),
                stop: Helpers.date(TimeInterval(index + 1)),
                title: "Programme \(index)",
                subtitle: nil,
                summary: nil,
                categories: []
            ))
        }
        try sink.accept(programme: Programme(
            id: "programme-0",
            xmltvChannelID: "guide",
            start: Helpers.date(10_000),
            stop: Helpers.date(10_001),
            title: "Conflicting duplicate metadata",
            subtitle: nil,
            summary: nil,
            categories: []
        ))

        try sink.finish()

        let recorded = batches.recorded
        XCTAssertEqual(
            recorded.map { $0.channels.count + $0.programmes.count },
            [500, 500, 2]
        )
        let channelIDs = recorded.flatMap(\.channels).map(\.id)
        let programmeIDs = recorded.flatMap(\.programmes).map(\.id)
        XCTAssertEqual(channelIDs, ["guide"])
        XCTAssertEqual(Set(channelIDs).count, 1)
        XCTAssertEqual(programmeIDs, expectedProgrammeIDs)
        XCTAssertEqual(Set(programmeIDs).count, 1_001)
        XCTAssertEqual(recorded.flatMap(\.programmes).first?.title, "Programme 0")
    }

    func testEPGImportPersistsHeaderThreeBoundedBatchesAndFinalCounts() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(
            Helpers.singleProgrammeXMLTV(channelID: "original", title: "Original")
        )
        let replacementURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 1_001))
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(20)
        )
        let oldPointer = try XCTUnwrap(
            try Helpers.snapshotPointers(container, profileID: profile.id).epg
        )
        let saveProbe = SaveOccurrenceFaultProbe()
        let contextProbe = SaveContextObservationProbe()
        let store = SwiftDataLibraryStore(
            modelContainer: container,
            saveContextObserver: { contextProbe.record($0) }
        ) { phase in
            try saveProbe.record(phase)
        }

        let summary = try await store.installEPG(
            profileID: profile.id,
            fileURL: replacementURL,
            fetchedAt: Helpers.date(30)
        )
        await store.waitForPendingBackgroundCleanup()

        XCTAssertEqual(summary.channelCount, 1)
        XCTAssertEqual(summary.programmeCount, 1_001)
        XCTAssertNotNil(summary.coverageEnd)
        XCTAssertEqual(saveProbe.occurrence(of: .epgHeader), 1)
        XCTAssertEqual(saveProbe.occurrence(of: .epgBatch), 3)
        XCTAssertEqual(saveProbe.occurrence(of: .epgStaging), 1)
        XCTAssertEqual(saveProbe.occurrence(of: .epgPointer), 1)
        let pointer = try XCTUnwrap(try Helpers.snapshotPointers(container, profileID: profile.id).epg)
        XCTAssertNotEqual(pointer, oldPointer)
        let context = ModelContext(container)
        let snapshotID = pointer
        let header = try XCTUnwrap(try context.fetch(FetchDescriptor<EPGSnapshotRecord>(
            predicate: #Predicate { $0.id == snapshotID }
        )).first)
        XCTAssertEqual(header.channelCount, 1)
        XCTAssertEqual(header.programmeCount, 1_001)
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<EPGChannelRecord>(
                predicate: #Predicate { $0.snapshotID == snapshotID }
            )).count,
            1
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<ProgrammeRecord>(
                predicate: #Predicate { $0.snapshotID == snapshotID }
            )).count,
            1_001
        )
        let programmeCount = try await store.epgProgrammeCount(profileID: profile.id)
        XCTAssertEqual(programmeCount, 1_001)
        let contextObservations = contextProbe.recorded.filter {
            $0.phase == .epgHeader
                || $0.phase == .epgBatch
                || $0.phase == .epgStaging
                || $0.phase == .epgPointer
                || $0.phase == .epgCleanup
        }
        XCTAssertEqual(contextObservations.map(\.phase), [
            .epgHeader,
            .epgBatch,
            .epgBatch,
            .epgBatch,
            .epgStaging,
            .epgPointer,
            .epgCleanup
        ])
        XCTAssertEqual(Set(contextObservations.map(\.contextIdentity)).count, 7)
        let pointerContext = try XCTUnwrap(
            contextObservations.first { $0.phase == .epgPointer }?.contextIdentity
        )
        XCTAssertTrue(
            contextObservations
                .filter { $0.phase != .epgPointer }
                .allSatisfy { $0.contextIdentity != pointerContext }
        )
    }

    func testEPGCancellationBeforeFinalFlushCleansStagingWithoutReachingPointer() async throws {
        try await assertEPGStagingCancellation(
            checkpoint: .beforeFinalFlush,
            replacementProgrammeCount: 1,
            expectedBatchOccurrences: 0
        )
    }

    func testLateEPGCancellationBoundsCleanupContextPopulationIndependentlyOfStagedRowCount() async throws {
        try await assertEPGStagingCancellation(
            checkpoint: .beforeFinalFlush,
            replacementProgrammeCount: 1_001,
            expectedBatchOccurrences: 2,
            expectedReachedCheckpoints: [
                .afterBatchPersist,
                .afterBatchCancellationCheck,
                .afterBatchPersist,
                .afterBatchCancellationCheck,
                .beforeFinalFlush
            ],
            maximumCleanupDeletedModelCount: 500
        )
    }

    func testEPGCancellationAfterSavedBatchCleansStagingWithoutReachingPointer() async throws {
        try await assertEPGStagingCancellation(
            checkpoint: .afterBatchPersist,
            replacementProgrammeCount: 499,
            expectedBatchOccurrences: 1
        )
    }

    func testEPGHeaderSaveFailureCleansStagingAndPreservesLastKnownGoodState() async throws {
        try await assertEPGStagingFailure(
            phase: .epgHeader,
            occurrence: 1,
            expectedBatchOccurrences: 0,
            expectedFinalOccurrences: 0
        )
    }

    func testEPGSecondBatchSaveFailureCleansEverySavedBatchAndPreservesLastKnownGoodState() async throws {
        try await assertEPGStagingFailure(
            phase: .epgBatch,
            occurrence: 2,
            expectedBatchOccurrences: 2,
            expectedFinalOccurrences: 0
        )
    }

    func testEPGFinalHeaderUpdateFailureCleansEverySavedBatchAndPreservesLastKnownGoodState() async throws {
        try await assertEPGStagingFailure(
            phase: .epgStaging,
            occurrence: 1,
            expectedBatchOccurrences: 3,
            expectedFinalOccurrences: 1
        )
    }

    func testEPGCleanupFailureLeavesOnlyUnreferencedRowsForRestartPurge() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(
            Helpers.singleProgrammeXMLTV(channelID: "original", title: "Original")
        )
        let replacementURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 1_001))
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(20)
        )
        try await initialStore.recordSuccess(
            profileID: profile.id,
            resource: .epg,
            at: Helpers.date(25)
        )
        let originalPointer = try XCTUnwrap(
            try Helpers.snapshotPointers(container, profileID: profile.id).epg
        )
        let originalInventory = try Helpers.snapshotInventory(container)
        let originalProfiles = try await initialStore.profiles()
        let originalProfile = try XCTUnwrap(originalProfiles.first)
        let saveProbe = SaveOccurrenceFaultProbe(failures: [
            SaveOccurrenceFailure(
                phase: .epgBatch,
                occurrence: 2,
                error: .staging
            ),
            SaveOccurrenceFailure(
                phase: .epgCleanup,
                occurrence: 1,
                error: .cleanup
            )
        ])
        let failingStore = SwiftDataLibraryStore(modelContainer: container) { phase in
            try saveProbe.record(phase)
        }

        let error = await XCTAssertThrowsErrorAsync {
            _ = try await failingStore.installEPG(
                profileID: profile.id,
                fileURL: replacementURL,
                fetchedAt: Helpers.date(30)
            )
        }

        XCTAssertEqual(error as? InjectedSaveError, .staging)
        XCTAssertEqual(try Helpers.snapshotPointers(container, profileID: profile.id).epg, originalPointer)
        let profilesAfterFailure = try await failingStore.profiles()
        XCTAssertEqual(profilesAfterFailure.first?.epgStatus, originalProfile.epgStatus)
        let inventoryWithResidual = try Helpers.snapshotInventory(container)
        let referencedIDs = Set(
            try ModelContext(container).fetch(FetchDescriptor<SourceProfileRecord>())
                .compactMap(\.epgSnapshotID)
        )
        let residualHeaderIDs = Set(inventoryWithResidual.epgHeaderIDs)
            .subtracting(referencedIDs)
        XCTAssertEqual(referencedIDs, [originalPointer])
        XCTAssertEqual(residualHeaderIDs.count, 1)
        XCTAssertTrue(
            inventoryWithResidual.epgChannels
                .filter { !referencedIDs.contains($0.snapshotID) }
                .allSatisfy { residualHeaderIDs.contains($0.snapshotID) }
        )
        XCTAssertTrue(
            inventoryWithResidual.programmes
                .filter { !referencedIDs.contains($0.snapshotID) }
                .allSatisfy { residualHeaderIDs.contains($0.snapshotID) }
        )
        XCTAssertEqual(
            inventoryWithResidual.epgChannels.filter {
                residualHeaderIDs.contains($0.snapshotID)
            }.count,
            1
        )
        XCTAssertEqual(
            inventoryWithResidual.programmes.filter {
                residualHeaderIDs.contains($0.snapshotID)
            }.count,
            499
        )

        let restartedStore = SwiftDataLibraryStore(modelContainer: container)
        try await restartedStore.purgeUnreferencedSnapshots()

        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: originalInventory)
        XCTAssertEqual(try Helpers.snapshotPointers(container, profileID: profile.id).epg, originalPointer)
        let profilesAfterPurge = try await restartedStore.profiles()
        XCTAssertEqual(profilesAfterPurge.first?.epgStatus, originalProfile.epgStatus)
    }

    func testEPGBatchSaveFailureAbortsInstallAndPreservesLastKnownGoodState() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "original", title: "Original"))
        let replacementURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 499))
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        let playlist = Helpers.channel(profileID: profile.id, name: "Live", path: "live")
        try await initialStore.installPlaylist(
            profileID: profile.id,
            channels: [playlist],
            fetchedAt: Helpers.date(20)
        )
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(30)
        )
        try await initialStore.recordSuccess(profileID: profile.id, resource: .playlist, at: Helpers.date(35))
        try await initialStore.recordSuccess(profileID: profile.id, resource: .epg, at: Helpers.date(40))
        let originalPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let originalInventory = try Helpers.snapshotInventory(container)
        let failingStore = Helpers.makeStore(container: container, failingSave: .epgBatch)

        let error = await XCTAssertThrowsErrorAsync {
            _ = try await failingStore.installEPG(
                profileID: profile.id,
                fileURL: replacementURL,
                fetchedAt: Helpers.date(50)
            )
        }

        XCTAssertEqual(error as? InjectedSaveError, .expected)
        let pointersAfterFailure = try Helpers.snapshotPointers(container, profileID: profile.id)
        let playlistAfterFailure = try await failingStore.channels(profileID: profile.id)
        let epgAfterFailure = try await failingStore.epgChannels(profileID: profile.id)
        let profilesAfterFailure = try await failingStore.profiles()
        let currentProfile = try XCTUnwrap(profilesAfterFailure.first)
        XCTAssertEqual(pointersAfterFailure.playlist, originalPointers.playlist)
        XCTAssertEqual(pointersAfterFailure.epg, originalPointers.epg)
        XCTAssertEqual(playlistAfterFailure, [playlist])
        XCTAssertEqual(epgAfterFailure.map(\.id), ["original"])
        XCTAssertEqual(currentProfile.m3uStatus.state, .succeeded)
        XCTAssertEqual(currentProfile.m3uStatus.lastSuccessAt, Helpers.date(35))
        XCTAssertEqual(currentProfile.epgStatus.state, .succeeded)
        XCTAssertEqual(currentProfile.epgStatus.lastSuccessAt, Helpers.date(40))
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: originalInventory)
    }

    func testEPGCleanupSaveFailureStillReportsInstallSuccessAndDefersPurge() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(
            "<tv><channel id=\"original\"><display-name>Original</display-name></channel></tv>"
        )
        let replacementURL = try Helpers.temporaryXML(
            "<tv><channel id=\"replacement\"><display-name>Replacement</display-name></channel></tv>"
        )
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(20)
        )
        let failingStore = Helpers.makeStore(container: container, failingSave: .epgCleanup)

        let summary = try await failingStore.installEPG(
            profileID: profile.id,
            fileURL: replacementURL,
            fetchedAt: Helpers.date(30)
        )
        await failingStore.waitForPendingBackgroundCleanup()

        let installedChannels = try await failingStore.epgChannels(profileID: profile.id)
        XCTAssertEqual(summary, XMLTVParseSummary(channelCount: 1, programmeCount: 0))
        XCTAssertEqual(installedChannels.map(\.id), ["replacement"])
        try await failingStore.setManualMapping(
            profileID: profile.id,
            channelID: "unrelated-channel",
            xmltvChannelID: "replacement"
        )
        XCTAssertEqual(
            try ModelContext(container).fetch(FetchDescriptor<EPGSnapshotRecord>()).count,
            2
        )

        try await failingStore.purgeUnreferencedSnapshots()

        let remainingHeaders = try ModelContext(container).fetch(FetchDescriptor<EPGSnapshotRecord>())
        let channelsAfterPurge = try await failingStore.epgChannels(profileID: profile.id)
        XCTAssertEqual(remainingHeaders.count, 1)
        XCTAssertEqual(remainingHeaders.first?.channelCount, 1)
        XCTAssertEqual(channelsAfterPurge.map(\.id), ["replacement"])
    }

    func testEPGFinalSaveFailureAfterBatchStagingCleansStagingAndPreservesResources() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalEPGURL = try Helpers.temporaryXML(
            """
            <tv>
              <channel id="original"><display-name>Original</display-name></channel>
              <programme channel="original" start="20260718150000 Z" stop="20260718160000 Z">
                <title>Original Show</title>
              </programme>
            </tv>
            """
        )
        let replacementEPGURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 499))
        defer {
            try? FileManager.default.removeItem(at: originalEPGURL)
            try? FileManager.default.removeItem(at: replacementEPGURL)
        }
        let playlist = Helpers.channel(profileID: profile.id, name: "Live", path: "live")
        try await initialStore.installPlaylist(
            profileID: profile.id,
            channels: [playlist],
            fetchedAt: Helpers.date(20)
        )
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalEPGURL,
            fetchedAt: Helpers.date(30)
        )
        try await initialStore.recordSuccess(profileID: profile.id, resource: .playlist, at: Helpers.date(35))
        try await initialStore.recordSuccess(profileID: profile.id, resource: .epg, at: Helpers.date(40))
        let phaseRecorder = SavePhaseRecorder(failingAt: .epgStaging)
        let failingStore = SwiftDataLibraryStore(modelContainer: container) { phase in
            try phaseRecorder.record(phase)
        }

        let error = await XCTAssertThrowsErrorAsync {
            _ = try await failingStore.installEPG(
                profileID: profile.id,
                fileURL: replacementEPGURL,
                fetchedAt: Helpers.date(50)
            )
        }
        XCTAssertEqual(error as? InjectedSaveError, .expected)
        XCTAssertEqual(
            phaseRecorder.recorded.filter { $0 == .epgBatch || $0 == .epgStaging },
            [.epgBatch, .epgStaging]
        )

        let activeEPGChannels = try await failingStore.epgChannels(profileID: profile.id)
        let activeProgrammes = try await failingStore.programmes(
            profileID: profile.id,
            xmltvChannelID: "original",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        let profiles = try await failingStore.profiles()
        let activePlaylist = try await failingStore.channels(profileID: profile.id)
        XCTAssertEqual(activeEPGChannels.map(\.id), ["original"])
        XCTAssertEqual(activeProgrammes.map(\.title), ["Original Show"])
        XCTAssertEqual(activePlaylist, [playlist])
        XCTAssertEqual(profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertEqual(profiles.first?.m3uStatus.lastSuccessAt, Helpers.date(35))
        XCTAssertEqual(profiles.first?.epgStatus.state, .succeeded)
        XCTAssertEqual(profiles.first?.epgStatus.lastSuccessAt, Helpers.date(40))
        XCTAssertEqual(
            try ModelContext(container).fetch(FetchDescriptor<EPGSnapshotRecord>()).count,
            1
        )
        XCTAssertEqual(
            try ModelContext(container).fetch(FetchDescriptor<ProgrammeRecord>()).count,
            1
        )
        let pointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let inventory = try Helpers.snapshotInventory(container)
        XCTAssertEqual(inventory.playlistHeaderIDs, [try XCTUnwrap(pointers.playlist)])
        XCTAssertEqual(inventory.channels.map(\.valueID), [playlist.id])
        XCTAssertEqual(inventory.epgHeaderIDs, [try XCTUnwrap(pointers.epg)])
        XCTAssertEqual(inventory.epgChannels.map(\.valueID), ["original"])
        XCTAssertEqual(inventory.programmes.map(\.valueID), [activeProgrammes[0].id])
    }

    func testEPGStagingDoesNotBlockMainActorReadsConcurrentPlaylistCommitOrPurge() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let gate = EPGStagingGate()
        let store = SwiftDataLibraryStore(
            modelContainer: container,
            epgStagingCheckpoint: { checkpoint in
                guard checkpoint == .afterBatchPersist else { return }
                gate.pauseFirstOccurrence()
            },
            saveFault: { _ in }
        )

        let profile = try await store.createProfile(Helpers.input(name: "Concurrent"), now: Helpers.date(10))
        let epgURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 600))
        defer { try? FileManager.default.removeItem(at: epgURL) }

        let epgContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.epgURL),
            attemptID: UUID()
        )
        let beganEPG = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: epgContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganEPG)

        let playlistContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.m3uURL),
            attemptID: UUID()
        )
        let beganPlaylist = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: playlistContext,
            at: Helpers.date(21)
        )
        XCTAssertTrue(beganPlaylist)

        let fetchedAt = Helpers.date(25)
        let epgTask = Task.detached {
            try await store.commitEPGRefresh(
                profileID: profile.id,
                fileURL: epgURL,
                fetchedAt: fetchedAt,
                context: epgContext
            )
        }

        let entered = await gate.waitUntilPaused(timeoutSeconds: 5)
        XCTAssertTrue(entered, "EPG staging must reach first batch checkpoint")

        // While EPG staging is paused, MainActor reads, playlist commit, and purge
        // must all complete promptly without waiting on EPG staging.
        let readTask = Task { @MainActor in
            let profiles = try await store.profiles()
            XCTAssertEqual(profiles.count, 1)
            let updatedChannel = Helpers.channel(profileID: profile.id, name: "并发频道", path: "concurrent")
            try await store.commitPlaylistRefresh(
                profileID: profile.id,
                channels: [updatedChannel],
                fetchedAt: Helpers.date(22),
                context: playlistContext
            )
            try await store.purgeUnreferencedSnapshots()
            return try await store.channels(profileID: profile.id)
        }

        let completedWhileGated = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    let channels = try await readTask.value
                    return channels.map(\.displayName) == ["并发频道"]
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        gate.release()

        XCTAssertTrue(
            completedWhileGated,
            "MainActor reads, playlist commit, and purge must not block behind EPG staging"
        )
        let summary = try await epgTask.value
        XCTAssertEqual(summary.channelCount, 1)
        XCTAssertEqual(summary.programmeCount, 600)
        XCTAssertNotNil(summary.coverageEnd)
        let count = try await store.epgProgrammeCount(profileID: profile.id)
        XCTAssertEqual(count, 600)
    }

    func testMainActorRunLoopRemainsResponsiveWhileAwaitingStoreOperations() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let gate = EPGStagingGate()
        let store = SwiftDataLibraryStore(
            modelContainer: container,
            epgStagingCheckpoint: { checkpoint in
                guard checkpoint == .afterBatchPersist else { return }
                gate.pauseFirstOccurrence()
            },
            saveFault: { _ in }
        )
        let profile = try await store.createProfile(Helpers.input(name: "Responsive"), now: Helpers.date(10))
        let epgURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 600))
        defer { try? FileManager.default.removeItem(at: epgURL) }

        let runLoopTicks = RunLoopTickCounter()
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in
            runLoopTicks.increment()
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }

        let installTask = Task { @MainActor in
            try await store.installEPG(profileID: profile.id, fileURL: epgURL, fetchedAt: Helpers.date(20))
        }
        let entered = await gate.waitUntilPaused(timeoutSeconds: 5)
        XCTAssertTrue(entered)

        // While installEPG is suspended mid-staging, MainActor queries and timers
        // must continue making progress deterministically.
        let ticksBefore = runLoopTicks.value
        let profiles = try await store.profiles()
        XCTAssertEqual(profiles.count, 1)
        await runLoopTicks.waitUntilGreaterThan(ticksBefore)
        XCTAssertGreaterThan(
            runLoopTicks.value,
            ticksBefore,
            "Main RunLoop must keep firing while EPG staging runs"
        )

        gate.release()
        let summary = try await installTask.value
        XCTAssertEqual(summary.channelCount, 1)
        XCTAssertEqual(summary.programmeCount, 600)
        XCTAssertNotNil(summary.coverageEnd)
    }

    func testEPGCoverageEndReadsPersistedHeaderDirectlyAndFallsBackForLegacySnapshots() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Coverage"), now: Helpers.date(10))
        let scheduleURL = try Helpers.temporaryXML(
            """
            <tv>
              <channel id="news"><display-name>News</display-name></channel>
              <programme channel="news" start="20260718150000 Z" stop="20260718183000 Z">
                <title>Feature</title>
              </programme>
            </tv>
            """
        )
        defer { try? FileManager.default.removeItem(at: scheduleURL) }

        let expectedEnd = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-18T18:30:00Z"))
        let summary = try await store.installEPG(
            profileID: profile.id,
            fileURL: scheduleURL,
            fetchedAt: Helpers.date(20)
        )
        XCTAssertEqual(summary.coverageEnd, expectedEnd)

        let snapshotID = try XCTUnwrap(try Helpers.snapshotPointers(container, profileID: profile.id).epg)
        let context = ModelContext(container)
        let header = try XCTUnwrap(try context.fetch(FetchDescriptor<EPGSnapshotRecord>(
            predicate: #Predicate { $0.id == snapshotID }
        )).first)
        XCTAssertEqual(header.coverageEnd, expectedEnd)

        // 删除所有 ProgrammeRecord 后仍能从快照头 O(1) 返回 coverageEnd，证明不再扫描节目表。
        try context.delete(model: ProgrammeRecord.self, where: #Predicate { $0.snapshotID == snapshotID })
        try context.save()
        let readerAfterRowDeletion = SwiftDataLibraryStore(modelContainer: container)
        let fastCoverageEnd = try await readerAfterRowDeletion.epgCoverageEnd(profileID: profile.id)
        XCTAssertEqual(fastCoverageEnd, expectedEnd)

        // 模拟旧版本遗留快照（coverageEnd == nil 但 programmeCount > 0）回退扫描 ProgrammeRecord。
        let legacyStop = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-19T22:00:00Z"))
        header.coverageEnd = nil
        header.programmeCount = 1
        context.insert(ProgrammeRecord(
            snapshotID: snapshotID,
            stableID: "legacy-programme",
            xmltvChannelID: "news",
            start: expectedEnd,
            stop: legacyStop,
            title: "Legacy",
            subtitle: nil,
            programmeDescription: nil,
            categories: []
        ))
        try context.save()
        let legacyReader = SwiftDataLibraryStore(modelContainer: container)
        let legacyCoverageEnd = try await legacyReader.epgCoverageEnd(profileID: profile.id)
        XCTAssertEqual(legacyCoverageEnd, legacyStop)
    }

    func testEPGSinkDeduplicatesSHA256HexIDsAndTracksMaxStop() throws {
        let batches = EPGBatchRecorder()
        let sink = EPGPersistenceSink(
            cancellationCheck: {},
            persistBatch: { batches.persist($0) }
        )
        try sink.accept(channel: EPGChannel(id: "news", displayNames: ["News"], iconURL: nil))

        let id1 = ProgrammeStableID.make(
            channelID: "news",
            startEpochSeconds: 1_784_000_000,
            stopEpochSeconds: 1_784_003_600,
            title: "Show A"
        )
        let id2 = ProgrammeStableID.make(
            channelID: "news",
            startEpochSeconds: 1_784_003_600,
            stopEpochSeconds: 1_784_010_800,
            title: "Show B"
        )
        try sink.accept(programme: Programme(
            id: id1,
            xmltvChannelID: "news",
            start: Helpers.date(1_784_000_000),
            stop: Helpers.date(1_784_003_600),
            title: "Show A",
            subtitle: nil,
            summary: nil,
            categories: []
        ))
        try sink.accept(programme: Programme(
            id: id2,
            xmltvChannelID: "news",
            start: Helpers.date(1_784_003_600),
            stop: Helpers.date(1_784_010_800),
            title: "Show B",
            subtitle: nil,
            summary: nil,
            categories: []
        ))
        // 重复的 SHA-256 ID 即使 stop 更晚也必须被忽略。
        try sink.accept(programme: Programme(
            id: id1,
            xmltvChannelID: "news",
            start: Helpers.date(1_784_000_000),
            stop: Helpers.date(1_784_099_999),
            title: "Show A duplicate",
            subtitle: nil,
            summary: nil,
            categories: []
        ))
        try sink.finish()

        XCTAssertEqual(sink.acceptedSummary.channelCount, 1)
        XCTAssertEqual(sink.acceptedSummary.programmeCount, 2)
        XCTAssertEqual(sink.acceptedSummary.coverageEnd, Helpers.date(1_784_010_800))
        XCTAssertEqual(batches.recorded.flatMap(\.programmes).map(\.id), [id1, id2])
    }

    func testUpdateProfileDoesNotStallBehindActiveEPGStagingTask() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let gate = EPGStagingGate()
        let store = SwiftDataLibraryStore(
            modelContainer: container,
            epgStagingCheckpoint: { checkpoint in
                guard checkpoint == .afterBatchPersist else { return }
                gate.pauseFirstOccurrence()
            },
            saveFault: { _ in }
        )

        let stagingProfile = try await store.createProfile(Helpers.input(name: "Staging"), now: Helpers.date(10))
        let editedProfile = try await store.createProfile(
            Helpers.input(name: "Edited"),
            now: Helpers.date(20)
        )
        let oldEditedEPGURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "old-edited", title: "Old"))
        let stagingEPGURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 600))
        defer {
            try? FileManager.default.removeItem(at: oldEditedEPGURL)
            try? FileManager.default.removeItem(at: stagingEPGURL)
        }
        _ = try await store.installEPG(
            profileID: editedProfile.id,
            fileURL: oldEditedEPGURL,
            fetchedAt: Helpers.date(25)
        )
        let oldEditedSnapshotID = try XCTUnwrap(
            try Helpers.snapshotPointers(container, profileID: editedProfile.id).epg
        )

        let fetchedAt = Helpers.date(30)
        let stagingTask = Task.detached {
            try await store.installEPG(
                profileID: stagingProfile.id,
                fileURL: stagingEPGURL,
                fetchedAt: fetchedAt
            )
        }
        let entered = await gate.waitUntilPaused(timeoutSeconds: 5)
        XCTAssertTrue(entered)

        // 当 stagingProfile 正在占用 EPGStagingWorker 时，修改 editedProfile 的 EPG URL
        // 必须立即提交并返回，不能阻塞在旧 EPG 快照清理上。
        let replacementURL = URL(string: "https://epg.example/retargeted.xml")!
        let updateInput = try Helpers.editedInput(editedProfile, epgURL: replacementURL)
        let updatedAt = Helpers.date(40)
        let updatedWhileGated = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await store.updateProfile(
                        id: editedProfile.id,
                        input: updateInput,
                        now: updatedAt
                    )
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        gate.release()

        XCTAssertTrue(updatedWhileGated, "updateProfile 不应阻塞在正在运行的 EPGStagingWorker 上")
        _ = try await stagingTask.value
        await store.waitForPendingBackgroundCleanup()

        let inventory = try Helpers.snapshotInventory(container)
        XCTAssertFalse(inventory.epgHeaderIDs.contains(oldEditedSnapshotID))
        XCTAssertFalse(inventory.epgChannels.contains { $0.snapshotID == oldEditedSnapshotID })
        XCTAssertFalse(inventory.programmes.contains { $0.snapshotID == oldEditedSnapshotID })
    }

    func testCommitEPGRefreshPrunesLargeFeedHistoricalBackfillWithoutBlockingMainRunLoop() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftDataEPGStagingTests-LargeEPG-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let container = try VPlayerModelContainer.make(
            persistentStoreURL: tempRoot.appendingPathComponent("VPlayer.store"),
            recoveryRootURL: tempRoot.appendingPathComponent("Recovery", isDirectory: true)
        )
        let gate = EPGStagingGate()
        let store = SwiftDataLibraryStore(
            modelContainer: container,
            epgStagingCheckpoint: { checkpoint in
                guard checkpoint == .afterBatchPersist else { return }
                gate.pauseFirstOccurrence()
            },
            saveFault: { _ in }
        )
        let fetchedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-18T12:00:00Z"))
        let profile = try await store.createProfile(Helpers.input(name: "LargeEPG"), now: fetchedAt)

        // 生成超过 64 KB 的多批次 XMLTV（600 条三天前历史节目 + 550 条当前/未来节目），
        // 验证跨多个 500 条批次落库时：
        // 1) 历史回看条目不写入 ProgrammeRecord，避免放大 SQLite 事务与查询扫描；
        // 2) 快照总计数与最新覆盖时间保持完整；
        // 3) 主线程 RunLoop 与并发读取在分批落库期间保持流畅响应。
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<tv>\n"
        xml += "  <channel id=\"live-hd\"><display-name>高清综合</display-name></channel>\n"
        for idx in 0..<600 {
            xml += "  <programme start=\"20260715080000 +0000\" stop=\"20260715090000 +0000\" channel=\"live-hd\"><title>历史节目 \(idx)</title><desc>已结束回看内容描述文本填充以超过裁剪阈值</desc></programme>\n"
        }
        for idx in 0..<550 {
            let stopStamp = idx == 549 ? "20260719060000 +0000" : "20260718150000 +0000"
            xml += "  <programme start=\"20260718113000 +0000\" stop=\"\(stopStamp)\" channel=\"live-hd\"><title>当前与后续节目 \(idx)</title><desc>正在播出或即将播出节目详情填充文本</desc></programme>\n"
        }
        xml += "</tv>\n"

        let epgURL = tempRoot.appendingPathComponent("large-feed.xml")
        let xmlData = Data(xml.utf8)
        XCTAssertGreaterThanOrEqual(xmlData.count, 65_536)
        try xmlData.write(to: epgURL)

        let context = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.epgURL),
            attemptID: UUID()
        )
        let began = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: context,
            at: fetchedAt
        )
        XCTAssertTrue(began)

        let runLoopTicks = RunLoopTickCounter()
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in
            runLoopTicks.increment()
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }

        let commitTask = Task { @MainActor in
            try await store.commitEPGRefresh(
                profileID: profile.id,
                fileURL: epgURL,
                fetchedAt: fetchedAt,
                context: context
            )
        }
        let entered = await gate.waitUntilPaused(timeoutSeconds: 5)
        XCTAssertTrue(entered, "Large EPG staging must reach its first batch checkpoint")

        let ticksBefore = runLoopTicks.value
        let concurrentProfiles = try await store.profiles()
        XCTAssertEqual(concurrentProfiles.count, 1)
        await runLoopTicks.waitUntilGreaterThan(ticksBefore)
        XCTAssertGreaterThan(runLoopTicks.value, ticksBefore)

        gate.release()
        let summary = try await commitTask.value

        XCTAssertEqual(summary.channelCount, 1)
        XCTAssertEqual(summary.programmeCount, 1_150)
        let expectedCoverageEnd = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-19T06:00:00Z"))
        XCTAssertEqual(summary.coverageEnd, expectedCoverageEnd)

        let storedCount = try await store.epgProgrammeCount(profileID: profile.id)
        let storedCoverageEnd = try await store.epgCoverageEnd(profileID: profile.id)
        let activeWindow = fetchedAt.addingTimeInterval(-3_600)..<fetchedAt.addingTimeInterval(24 * 3_600)
        let activeProgrammes = try await store.programmes(
            profileID: profile.id,
            xmltvChannelID: "live-hd",
            overlapping: activeWindow
        )
        let inventory = try Helpers.snapshotInventory(container)

        XCTAssertEqual(storedCount, 1_150)
        XCTAssertEqual(storedCoverageEnd, expectedCoverageEnd)
        XCTAssertEqual(activeProgrammes.count, 550)
        XCTAssertEqual(inventory.programmes.count, 550)
    }

    private func assertEPGStagingCancellation(
        checkpoint: EPGStagingCheckpoint,
        replacementProgrammeCount: Int,
        expectedBatchOccurrences: Int,
        expectedReachedCheckpoints: [EPGStagingCheckpoint]? = nil,
        maximumCleanupDeletedModelCount: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(
            Helpers.singleProgrammeXMLTV(channelID: "original", title: "Original")
        )
        let replacementURL = try Helpers.temporaryXML(
            Helpers.batchedXMLTV(programmeCount: replacementProgrammeCount)
        )
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(20)
        )
        try await initialStore.recordSuccess(
            profileID: profile.id,
            resource: .epg,
            at: Helpers.date(25)
        )
        let originalPointer = try Helpers.snapshotPointers(container, profileID: profile.id)
        let originalInventory = try Helpers.snapshotInventory(container)
        let originalProfiles = try await initialStore.profiles()
        let originalProfile = try XCTUnwrap(originalProfiles.first, file: file, line: line)
        let originalChannels = try await initialStore.epgChannels(profileID: profile.id)
        let originalProgrammes = try await initialStore.programmes(
            profileID: profile.id,
            xmltvChannelID: "original",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        let cancellation = EPGStagingCancellationProbe(armingAt: checkpoint)
        let saveProbe = SaveOccurrenceFaultProbe()
        let contextProbe = SaveContextObservationProbe()
        let store = SwiftDataLibraryStore(
            modelContainer: container,
            epgCancellationCheck: {
                try Task.checkCancellation()
                try cancellation.check()
            },
            epgStagingCheckpoint: { cancellation.reach($0) },
            saveContextObserver: { contextProbe.record($0) }
        ) { phase in
            try saveProbe.record(phase)
        }

        let error = await XCTAssertThrowsErrorAsync({
            _ = try await store.installEPG(
                profileID: profile.id,
                fileURL: replacementURL,
                fetchedAt: Helpers.date(30)
            )
        }, file: file, line: line)

        XCTAssertTrue(error is CancellationError, file: file, line: line)
        XCTAssertEqual(cancellation.reachedCount, 1, file: file, line: line)
        XCTAssertEqual(
            cancellation.reachedCheckpoints,
            expectedReachedCheckpoints ?? [checkpoint],
            file: file,
            line: line
        )
        XCTAssertTrue(cancellation.didThrow, file: file, line: line)
        XCTAssertEqual(saveProbe.occurrence(of: .epgHeader), 1, file: file, line: line)
        XCTAssertEqual(
            saveProbe.occurrence(of: .epgBatch),
            expectedBatchOccurrences,
            file: file,
            line: line
        )
        XCTAssertEqual(saveProbe.occurrence(of: .epgStaging), 0, file: file, line: line)
        XCTAssertEqual(saveProbe.occurrence(of: .epgPointer), 0, file: file, line: line)
        XCTAssertEqual(saveProbe.occurrence(of: .epgCleanup), 1, file: file, line: line)
        if let maximumCleanupDeletedModelCount {
            let cleanupObservations = contextProbe.recorded.filter { $0.phase == .epgCleanup }
            XCTAssertEqual(cleanupObservations.count, 1, file: file, line: line)
            XCTAssertLessThanOrEqual(
                cleanupObservations.map(\.deletedModelCount).max() ?? 0,
                maximumCleanupDeletedModelCount,
                file: file,
                line: line
            )
        }
        XCTAssertEqual(
            try Helpers.snapshotPointers(container, profileID: profile.id).epg,
            originalPointer.epg,
            file: file,
            line: line
        )
        let profilesAfterFailure = try await store.profiles()
        let channelsAfterFailure = try await store.epgChannels(profileID: profile.id)
        let programmesAfterFailure = try await store.programmes(
            profileID: profile.id,
            xmltvChannelID: "original",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        XCTAssertEqual(
            profilesAfterFailure.first?.epgStatus,
            originalProfile.epgStatus,
            file: file,
            line: line
        )
        XCTAssertEqual(channelsAfterFailure, originalChannels, file: file, line: line)
        XCTAssertEqual(programmesAfterFailure, originalProgrammes, file: file, line: line)
        Helpers.assertInventory(
            try Helpers.snapshotInventory(container),
            equals: originalInventory,
            file: file,
            line: line
        )
    }

    private func assertEPGStagingFailure(
        phase: LibraryStoreSavePhase,
        occurrence: Int,
        expectedBatchOccurrences: Int,
        expectedFinalOccurrences: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let originalURL = try Helpers.temporaryXML(
            Helpers.singleProgrammeXMLTV(channelID: "original", title: "Original")
        )
        let replacementURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 1_001))
        defer {
            try? FileManager.default.removeItem(at: originalURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalURL,
            fetchedAt: Helpers.date(20)
        )
        try await initialStore.recordSuccess(
            profileID: profile.id,
            resource: .epg,
            at: Helpers.date(25)
        )
        let originalPointer = try Helpers.snapshotPointers(container, profileID: profile.id)
        let originalInventory = try Helpers.snapshotInventory(container)
        let originalProfiles = try await initialStore.profiles()
        let originalProfile = try XCTUnwrap(originalProfiles.first, file: file, line: line)
        let originalChannels = try await initialStore.epgChannels(profileID: profile.id)
        let originalProgrammes = try await initialStore.programmes(
            profileID: profile.id,
            xmltvChannelID: "original",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        let saveProbe = SaveOccurrenceFaultProbe(failures: [
            SaveOccurrenceFailure(
                phase: phase,
                occurrence: occurrence,
                error: .staging
            )
        ])
        let failingStore = SwiftDataLibraryStore(modelContainer: container) { actualPhase in
            try saveProbe.record(actualPhase)
        }

        let error = await XCTAssertThrowsErrorAsync({
            _ = try await failingStore.installEPG(
                profileID: profile.id,
                fileURL: replacementURL,
                fetchedAt: Helpers.date(30)
            )
        }, file: file, line: line)

        XCTAssertEqual(error as? InjectedSaveError, .staging, file: file, line: line)
        XCTAssertEqual(saveProbe.occurrence(of: .epgHeader), 1, file: file, line: line)
        XCTAssertEqual(
            saveProbe.occurrence(of: .epgBatch),
            expectedBatchOccurrences,
            file: file,
            line: line
        )
        XCTAssertEqual(
            saveProbe.occurrence(of: .epgStaging),
            expectedFinalOccurrences,
            file: file,
            line: line
        )
        XCTAssertEqual(saveProbe.occurrence(of: .epgPointer), 0, file: file, line: line)
        XCTAssertEqual(saveProbe.occurrence(of: .epgCleanup), 1, file: file, line: line)
        XCTAssertEqual(
            try Helpers.snapshotPointers(container, profileID: profile.id).epg,
            originalPointer.epg,
            file: file,
            line: line
        )
        let profilesAfterFailure = try await failingStore.profiles()
        XCTAssertEqual(
            profilesAfterFailure.first?.epgStatus,
            originalProfile.epgStatus,
            file: file,
            line: line
        )
        let channelsAfterFailure = try await failingStore.epgChannels(profileID: profile.id)
        let programmesAfterFailure = try await failingStore.programmes(
            profileID: profile.id,
            xmltvChannelID: "original",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        XCTAssertEqual(channelsAfterFailure, originalChannels, file: file, line: line)
        XCTAssertEqual(programmesAfterFailure, originalProgrammes, file: file, line: line)
        Helpers.assertInventory(
            try Helpers.snapshotInventory(container),
            equals: originalInventory,
            file: file,
            line: line
        )
    }
}
