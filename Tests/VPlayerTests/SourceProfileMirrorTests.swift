// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import SwiftData
import XCTest
@testable import VPlayerCore

@MainActor
final class SourceProfileMirrorTests: XCTestCase {
    private typealias Helpers = SwiftDataStoreTestHelpers

    func testPurgedStoreRebuildsMirroredProfilesAndTheActiveSelection() async throws {
        let defaults = try mirrorDefaults()
        let (_, original) = try Helpers.makeMirroringStore(defaults: defaults)
        _ = try await original.createProfile(Helpers.input(name: "First"), now: Helpers.date(10))
        let second = try await original.createProfile(Helpers.input(name: "Second"), now: Helpers.date(20))
        try await original.setActiveProfile(id: second.id)
        let mirroredProfiles = try await original.profiles()

        // A purged Caches directory leaves the next launch opening a store with
        // nothing in it, which a fresh in-memory container reproduces exactly.
        let (_, afterPurge) = try Helpers.makeMirroringStore(defaults: defaults)
        let restoredCount = try await afterPurge.synchronizeProfileMirror()

        let restored = try await afterPurge.profiles()
        let active = try await afterPurge.activeProfile()
        XCTAssertEqual(restoredCount, 2)
        XCTAssertEqual(active?.id, second.id)
        XCTAssertEqual(restored.map(\.id), mirroredProfiles.map(\.id))
        XCTAssertEqual(restored.map(\.name), ["First", "Second"])
        XCTAssertEqual(restored.map(\.m3uURL), mirroredProfiles.map(\.m3uURL))
        XCTAssertEqual(restored.map(\.epgURL), mirroredProfiles.map(\.epgURL))
        XCTAssertEqual(
            restored.map(\.m3uRefreshInterval),
            mirroredProfiles.map(\.m3uRefreshInterval)
        )
        XCTAssertEqual(
            restored.map(\.epgRefreshInterval),
            mirroredProfiles.map(\.epgRefreshInterval)
        )
        XCTAssertEqual(restored.map(\.createdAt), mirroredProfiles.map(\.createdAt))
        // The playlist and EPG the profile pointed at went with the purge, so a
        // restored profile has to read as never refreshed rather than claiming
        // data it no longer has.
        XCTAssertEqual(restored.map(\.m3uStatus.state), [.never, .never])
        XCTAssertEqual(restored.map(\.epgStatus.state), [.never, .never])
        let restoredChannels = try await afterPurge.channels(profileID: second.id)
        XCTAssertEqual(restoredChannels, [])
    }

    func testPurgedStoreRestoresManualMappingBeforeChannelsAndGuideAreRedownloaded() async throws {
        let defaults = try mirrorDefaults()
        let (_, original) = try Helpers.makeMirroringStore(defaults: defaults)
        let profile = try await original.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let playlistChannel = Helpers.channel(profileID: profile.id, name: "Live", path: "live")
        try await original.setManualMapping(
            profileID: profile.id, channelID: playlistChannel.id, xmltvChannelID: "chosen"
        )
        let recoveryData = defaults.data(forKey: SourceProfileMirror.storageKey)
        let guide = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "chosen", title: "Guide"))
        defer { try? FileManager.default.removeItem(at: guide) }
        try await original.installPlaylist(
            profileID: profile.id, channels: [playlistChannel], fetchedAt: Helpers.date(20)
        )
        _ = try await original.installEPG(profileID: profile.id, fileURL: guide, fetchedAt: Helpers.date(20))
        XCTAssertEqual(
            defaults.data(forKey: SourceProfileMirror.storageKey),
            recoveryData,
            "Rebuildable channel/programme snapshots must not be mirrored"
        )

        let (_, afterPurge) = try Helpers.makeMirroringStore(defaults: defaults)
        _ = try await afterPurge.synchronizeProfileMirror()
        let beforeRefresh = try await afterPurge.manualMappings(profileID: profile.id)
        let emptyChannels = try await afterPurge.channels(profileID: profile.id)
        let emptyGuide = try await afterPurge.epgChannels(profileID: profile.id)
        XCTAssertEqual(beforeRefresh, [playlistChannel.id: "chosen"])
        XCTAssertTrue(emptyChannels.isEmpty)
        XCTAssertTrue(emptyGuide.isEmpty)
        try await afterPurge.installPlaylist(
            profileID: profile.id, channels: [playlistChannel], fetchedAt: Helpers.date(30)
        )
        _ = try await afterPurge.installEPG(profileID: profile.id, fileURL: guide, fetchedAt: Helpers.date(30))
        let restoredChannels = try await afterPurge.channels(profileID: profile.id)
        let restoredGuide = try await afterPurge.epgChannels(profileID: profile.id)
        let mappings = try await afterPurge.manualMappings(profileID: profile.id)
        XCTAssertEqual(EPGMatcher.matches(
            channels: restoredChannels, epgChannels: restoredGuide,
            manualMappingsByChannelID: mappings
        )[playlistChannel.id], .matched(xmltvChannelID: "chosen", method: .manual))
    }

    func testMappingMirrorFollowsUpdatesRemovalsAndDeletedSourcesAcrossRepeatedPurges() async throws {
        let defaults = try mirrorDefaults()
        let (_, store) = try Helpers.makeMirroringStore(defaults: defaults)
        let kept = try await store.createProfile(Helpers.input(name: "Kept"), now: Helpers.date(10))
        let deleted = try await store.createProfile(Helpers.input(name: "Deleted"), now: Helpers.date(20))
        for profile in [kept, deleted] {
            try await store.setManualMapping(profileID: profile.id, channelID: "keep", xmltvChannelID: "old")
            try await store.setManualMapping(profileID: profile.id, channelID: "clear", xmltvChannelID: "old")
        }
        try await store.setManualMapping(profileID: kept.id, channelID: "keep", xmltvChannelID: "updated")
        try await store.setManualMapping(profileID: kept.id, channelID: "clear", xmltvChannelID: nil)
        try await store.deleteProfile(id: deleted.id)

        let (container, restored) = try Helpers.makeMirroringStore(defaults: defaults)
        _ = try await restored.synchronizeProfileMirror()
        let mappings = try await restored.manualMappings(profileID: kept.id)
        XCTAssertEqual(mappings, ["keep": "updated"])
        let records = try ModelContext(container).fetch(FetchDescriptor<ManualEPGMappingRecord>())
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.sourceProfileID, kept.id)
        try await restored.deleteProfile(id: kept.id)
        let (emptyContainer, empty) = try Helpers.makeMirroringStore(defaults: defaults)
        let count = try await empty.synchronizeProfileMirror()
        XCTAssertEqual(count, 0)
        XCTAssertTrue(try ModelContext(emptyContainer).fetch(FetchDescriptor<ManualEPGMappingRecord>()).isEmpty)
    }

    func testRecoveryBudgetRejectsMappingGrowthWithoutLosingPreviousMappingOrSelection() async throws {
        let defaults = try mirrorDefaults()
        let (_, store) = try Helpers.makeMirroringStore(defaults: defaults)
        let first = try await store.createProfile(Helpers.input(name: "First"), now: Helpers.date(10))
        let second = try await store.createProfile(Helpers.input(name: "Second"), now: Helpers.date(20))
        try await store.setActiveProfile(id: second.id)
        try await store.setManualMapping(profileID: first.id, channelID: "live", xmltvChannelID: "old")
        let previousData = try XCTUnwrap(defaults.data(forKey: SourceProfileMirror.storageKey))
        XCTAssertLessThanOrEqual(previousData.count, 256 * 1_024)
        do {
            try await store.setManualMapping(
                profileID: first.id, channelID: "live", xmltvChannelID: String(repeating: "x", count: 300_000)
            )
            XCTFail("An oversized override must fail before either persistence copy changes")
        } catch {
            XCTAssertEqual(error as? LibraryRepositoryError, .recoveryDataTooLarge(limit: 256 * 1_024))
        }
        let mapping = try await store.manualMapping(profileID: first.id, channelID: "live")
        let active = try await store.activeProfile()
        XCTAssertEqual(mapping?.xmltvChannelID, "old")
        XCTAssertEqual(active?.id, second.id)
        XCTAssertEqual(defaults.data(forKey: SourceProfileMirror.storageKey), previousData)
        let (_, afterPurge) = try Helpers.makeMirroringStore(defaults: defaults)
        _ = try await afterPurge.synchronizeProfileMirror()
        let recovered = try await afterPurge.manualMapping(profileID: first.id, channelID: "live")
        let recoveredSelection = try await afterPurge.activeProfile()
        XCTAssertEqual(recovered?.xmltvChannelID, "old")
        XCTAssertEqual(recoveredSelection?.id, second.id)
    }

    func testManualMappingSaveFailureLeavesRecoveryMirrorUnchanged() async throws {
        let defaults = try mirrorDefaults()
        let (container, writer) = try Helpers.makeMirroringStore(defaults: defaults)
        let profile = try await writer.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        try await writer.setManualMapping(profileID: profile.id, channelID: "live", xmltvChannelID: "old")
        let previousData = defaults.data(forKey: SourceProfileMirror.storageKey)
        let failing = SwiftDataLibraryStore(
            modelContainer: container, profileMirror: SourceProfileMirror(defaults: defaults)
        ) { phase in
            if phase == .manualMapping { throw InjectedSaveError.expected }
        }
        for replacement in [String?.some("new"), nil] {
            do {
                try await failing.setManualMapping(profileID: profile.id, channelID: "live", xmltvChannelID: replacement)
                XCTFail("Expected injected save failure")
            } catch {
                XCTAssertTrue(error is InjectedSaveError)
            }
            let mapping = try await failing.manualMapping(profileID: profile.id, channelID: "live")
            XCTAssertEqual(mapping?.xmltvChannelID, "old")
            XCTAssertEqual(defaults.data(forKey: SourceProfileMirror.storageKey), previousData)
        }
        let (_, restored) = try Helpers.makeMirroringStore(defaults: defaults)
        _ = try await restored.synchronizeProfileMirror()
        let mapping = try await restored.manualMapping(profileID: profile.id, channelID: "live")
        XCTAssertEqual(mapping?.xmltvChannelID, "old")
    }

    func testRecoveryBudgetRollsBackOversizedInitialProfileAndActiveSelection() async throws {
        let defaults = try mirrorDefaults()
        let (_, store) = try Helpers.makeMirroringStore(defaults: defaults)
        do {
            _ = try await store.createProfile(Helpers.input(name: String(repeating: "x", count: 300_000)), now: Helpers.date(10))
            XCTFail("An oversized profile must not commit or become active")
        } catch {
            XCTAssertEqual(error as? LibraryRepositoryError, .recoveryDataTooLarge(limit: 256 * 1_024))
        }
        let profiles = try await store.profiles()
        let active = try await store.activeProfile()
        XCTAssertTrue(profiles.isEmpty)
        XCTAssertNil(active)
        XCTAssertNil(defaults.data(forKey: SourceProfileMirror.storageKey))
    }

    func testUnmirroredLegacyMegabyteOfMappingsNeverWritesOversizedDefaultsAndCanShrink() async throws {
        let defaults = try mirrorDefaults()
        let (container, legacy) = try Helpers.makeStore()
        let profile = try await legacy.createProfile(Helpers.input(name: "Legacy"), now: Helpers.date(10))
        let longID = String(repeating: "x", count: 145_000)
        for index in 0..<8 {
            try await legacy.setManualMapping(profileID: profile.id, channelID: "channel-\(index)", xmltvChannelID: longID)
        }
        let upgrading = SwiftDataLibraryStore(modelContainer: container, profileMirror: SourceProfileMirror(defaults: defaults))
        _ = try await upgrading.synchronizeProfileMirror()
        let status = await upgrading.recoveryStatus()
        let allMappings = try await upgrading.manualMappings(profileID: profile.id)
        XCTAssertEqual(status, .capacityExceeded(limit: 256 * 1_024))
        XCTAssertEqual(allMappings.count, 8)
        XCTAssertNil(defaults.data(forKey: SourceProfileMirror.storageKey))
        do {
            try await upgrading.setManualMapping(profileID: profile.id, channelID: "new", xmltvChannelID: "new")
            XCTFail("An oversized legacy store must not grow")
        } catch {
            XCTAssertEqual(error as? LibraryRepositoryError, .recoveryDataTooLarge(limit: 256 * 1_024))
        }
        for index in 0..<6 {
            try await upgrading.setManualMapping(profileID: profile.id, channelID: "channel-\(index)", xmltvChannelID: nil)
            XCTAssertNil(defaults.data(forKey: SourceProfileMirror.storageKey))
        }
        try await upgrading.setManualMapping(profileID: profile.id, channelID: "channel-6", xmltvChannelID: nil)
        let recoveredStatus = await upgrading.recoveryStatus()
        XCTAssertEqual(recoveredStatus, .current)
        let bounded = try XCTUnwrap(defaults.data(forKey: SourceProfileMirror.storageKey))
        XCTAssertLessThanOrEqual(bounded.count, 256 * 1_024)
        let (_, restored) = try Helpers.makeMirroringStore(defaults: defaults)
        _ = try await restored.synchronizeProfileMirror()
        let retained = try await restored.manualMappings(profileID: profile.id)
        XCTAssertEqual(retained, ["channel-7": longID])
        try await restored.deleteProfile(id: profile.id)
        let (_, empty) = try Helpers.makeMirroringStore(defaults: defaults)
        let emptyCount = try await empty.synchronizeProfileMirror()
        XCTAssertEqual(emptyCount, 0)
    }

    func testOversizedLegacyMigrationKeepsPreviousMirrorAndReportsIncompleteRecovery() async throws {
        let defaults = try mirrorDefaults()
        let (container, original) = try Helpers.makeMirroringStore(defaults: defaults)
        let profile = try await original.createProfile(Helpers.input(name: "Legacy"), now: Helpers.date(10))
        let previousData = defaults.data(forKey: SourceProfileMirror.storageKey)
        let legacy = SwiftDataLibraryStore(modelContainer: container)
        for index in 0..<8 {
            try await legacy.setManualMapping(
                profileID: profile.id, channelID: "channel-\(index)",
                xmltvChannelID: String(repeating: "x", count: 145_000)
            )
        }
        let upgrading = SwiftDataLibraryStore(modelContainer: container, profileMirror: SourceProfileMirror(defaults: defaults))
        _ = try await upgrading.synchronizeProfileMirror()
        let status = await upgrading.recoveryStatus()
        let mappings = try await upgrading.manualMappings(profileID: profile.id)
        XCTAssertEqual(status, .capacityExceeded(limit: 256 * 1_024))
        XCTAssertEqual(mappings.count, 8)
        XCTAssertEqual(defaults.data(forKey: SourceProfileMirror.storageKey), previousData)
        try await upgrading.deleteProfile(id: profile.id)
        let clearedStatus = await upgrading.recoveryStatus()
        XCTAssertEqual(clearedStatus, .current)
        let (_, empty) = try Helpers.makeMirroringStore(defaults: defaults)
        let count = try await empty.synchronizeProfileMirror()
        XCTAssertEqual(count, 0)
    }

    func testMirrorWriteBoundaryRejectsOversizedBytesWithoutReplacingPreviousValue() throws {
        let defaults = try mirrorDefaults()
        let previous = Data("previous recovery data".utf8)
        defaults.set(previous, forKey: SourceProfileMirror.storageKey)
        let mirror = SourceProfileMirror(defaults: defaults)
        XCTAssertThrowsError(try mirror.save(encoded: Data(repeating: 0, count: 256 * 1_024 + 1))) {
            XCTAssertEqual($0 as? LibraryRepositoryError, .recoveryDataTooLarge(limit: 256 * 1_024))
        }
        XCTAssertEqual(defaults.data(forKey: SourceProfileMirror.storageKey), previous)
    }

    func testIntactStoreKeepsItsProfilesAndIsNotDuplicatedByTheMirror() async throws {
        let defaults = try mirrorDefaults()
        let (container, store) = try Helpers.makeMirroringStore(defaults: defaults)
        let first = try await store.createProfile(Helpers.input(name: "First"), now: Helpers.date(10))
        let second = try await store.createProfile(Helpers.input(name: "Second"), now: Helpers.date(20))
        try await store.setActiveProfile(id: second.id)
        try await store.installPlaylist(
            profileID: first.id,
            channels: [Helpers.channel(profileID: first.id, name: "Live", path: "live")],
            fetchedAt: Helpers.date(30)
        )

        let restoredCount = try await store.synchronizeProfileMirror()

        let profiles = try await store.profiles()
        let active = try await store.activeProfile()
        XCTAssertEqual(restoredCount, 0)
        XCTAssertEqual(profiles.map(\.id), [first.id, second.id])
        XCTAssertEqual(active?.id, second.id)
        // Restoring on top of a live store would double every row rather than
        // report a count, so count the records instead of trusting the API.
        XCTAssertEqual(
            try ModelContext(container).fetch(FetchDescriptor<SourceProfileRecord>()).count,
            2
        )
        let channels = try await store.channels(profileID: first.id)
        XCTAssertEqual(channels.map(\.displayName), ["Live"])
    }

    func testMirrorFollowsProfileEditsSoAPurgeCannotResurrectDeletedProfiles() async throws {
        let defaults = try mirrorDefaults()
        let (_, original) = try Helpers.makeMirroringStore(defaults: defaults)
        let kept = try await original.createProfile(Helpers.input(name: "Kept"), now: Helpers.date(10))
        let removed = try await original.createProfile(Helpers.input(name: "Removed"), now: Helpers.date(20))
        try await original.setActiveProfile(id: removed.id)
        try await original.updateProfile(id: kept.id, input: Helpers.input(name: "Renamed"), now: Helpers.date(30))
        try await original.deleteProfile(id: removed.id)

        let (_, afterPurge) = try Helpers.makeMirroringStore(defaults: defaults)
        let restoredCount = try await afterPurge.synchronizeProfileMirror()

        let restored = try await afterPurge.profiles()
        let active = try await afterPurge.activeProfile()
        XCTAssertEqual(restoredCount, 1)
        XCTAssertEqual(restored.map(\.name), ["Renamed"])
        XCTAssertEqual(restored.map(\.m3uURL.absoluteString), [
            "https://playlist.example/Renamed.m3u",
        ])
        // Deleting the active profile hands the selection to the survivor, and
        // the mirror has to have recorded that rather than the deleted id.
        XCTAssertEqual(active?.id, kept.id)
    }

    func testStoreWrittenBeforeMirroringExistedIsBackfilledOnFirstSynchronize() async throws {
        let defaults = try mirrorDefaults()
        let container = try VPlayerModelContainer.make(inMemory: true)
        let unmirrored = SwiftDataLibraryStore(modelContainer: container)
        let first = try await unmirrored.createProfile(Helpers.input(name: "First"), now: Helpers.date(10))
        let second = try await unmirrored.createProfile(Helpers.input(name: "Second"), now: Helpers.date(20))
        try await unmirrored.setActiveProfile(id: second.id)
        XCTAssertNil(defaults.data(forKey: SourceProfileMirror.storageKey))

        let mirroring = SwiftDataLibraryStore(
            modelContainer: container,
            profileMirror: SourceProfileMirror(defaults: defaults)
        )
        let backfilledCount = try await mirroring.synchronizeProfileMirror()
        XCTAssertEqual(backfilledCount, 0)

        let (_, afterPurge) = try Helpers.makeMirroringStore(defaults: defaults)
        let restoredCount = try await afterPurge.synchronizeProfileMirror()
        let restored = try await afterPurge.profiles()
        let active = try await afterPurge.activeProfile()
        XCTAssertEqual(restoredCount, 2)
        XCTAssertEqual(restored.map(\.id), [first.id, second.id])
        XCTAssertEqual(active?.id, second.id)
    }

    func testUnrestorableMirrorEntriesAreDroppedWithoutLosingTheRest() async throws {
        let defaults = try mirrorDefaults()
        let unusableID = UUID()
        let usableID = UUID()
        // Written by hand because no store mutation can produce a profile whose
        // URL never parses, while a hand-edited or truncated defaults plist can.
        defaults.set(Data("""
        {
          "profiles": [
            {
              "id": "\(unusableID.uuidString)",
              "name": "Unusable",
              "m3uURLString": "not a url",
              "epgURLString": "https://epg.example/Unusable.xml",
              "m3uRefreshIntervalRaw": 21600,
              "epgRefreshIntervalRaw": 86400,
              "createdAt": 10,
              "updatedAt": 10
            },
            {
              "id": "\(usableID.uuidString)",
              "name": "Usable",
              "m3uURLString": "https://playlist.example/Usable.m3u",
              "epgURLString": "https://epg.example/Usable.xml",
              "m3uRefreshIntervalRaw": 21600,
              "epgRefreshIntervalRaw": 86400,
              "createdAt": 20,
              "updatedAt": 20
            }
          ],
          "activeProfileID": "\(unusableID.uuidString)"
        }
        """.utf8), forKey: SourceProfileMirror.storageKey)

        let (_, store) = try Helpers.makeMirroringStore(defaults: defaults)
        let restoredCount = try await store.synchronizeProfileMirror()

        let restored = try await store.profiles()
        let active = try await store.activeProfile()
        XCTAssertEqual(restoredCount, 1)
        // One unusable entry must not take `profiles()` down with it, and the
        // selection has to fall back to something that actually came back.
        XCTAssertEqual(restored.map(\.id), [usableID])
        XCTAssertEqual(restored.map(\.name), ["Usable"])
        XCTAssertEqual(active?.id, usableID)

        // The rewritten mirror no longer carries the entry that was dropped.
        let (_, reopened) = try Helpers.makeMirroringStore(defaults: defaults)
        let reopenedCount = try await reopened.synchronizeProfileMirror()
        let reopenedProfiles = try await reopened.profiles()
        XCTAssertEqual(reopenedCount, 1)
        XCTAssertEqual(reopenedProfiles.map(\.id), [usableID])
    }

    func testOversizedProfileOnlyLegacyMirrorRetainsProfilesAndRestoresMissingSelection() async throws {
        let defaults = try mirrorDefaults()
        let profileID = UUID()
        let longName = String(repeating: "x", count: 270_000)
        let legacy: [String: Any] = [
            "profiles": [[
                "id": profileID.uuidString,
                "name": longName,
                "m3uURLString": "https://playlist.example/legacy.m3u",
                "epgURLString": "https://epg.example/legacy.xml",
                "m3uRefreshIntervalRaw": 21_600,
                "epgRefreshIntervalRaw": 86_400,
                "createdAt": 10,
                "updatedAt": 10
            ]]
        ]
        let originalBytes = try JSONSerialization.data(withJSONObject: legacy)
        defaults.set(originalBytes, forKey: SourceProfileMirror.storageKey)
        let (_, restored) = try Helpers.makeMirroringStore(defaults: defaults)
        let count = try await restored.synchronizeProfileMirror()
        let profiles = try await restored.profiles()
        let active = try await restored.activeProfile()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(profiles.first?.name, longName)
        XCTAssertEqual(active?.id, profileID)
        let status = await restored.recoveryStatus()
        XCTAssertEqual(status, .capacityExceeded(limit: 256 * 1_024))
        XCTAssertEqual(defaults.data(forKey: SourceProfileMirror.storageKey), originalBytes)
        try await restored.deleteProfile(id: profileID)
        let (_, empty) = try Helpers.makeMirroringStore(defaults: defaults)
        let emptyCount = try await empty.synchronizeProfileMirror()
        XCTAssertEqual(emptyCount, 0)
    }

    func testStoreWithoutMirrorDefaultsNeverTouchesTheMirror() async throws {
        let standardMirrorBefore = UserDefaults.standard.data(forKey: SourceProfileMirror.storageKey)
        let defaults = try mirrorDefaults()
        let (_, unmirrored) = try Helpers.makeStore()
        _ = try await unmirrored.createProfile(Helpers.input(name: "Fixture"), now: Helpers.date(10))

        let restoredCount = try await unmirrored.synchronizeProfileMirror()
        XCTAssertEqual(restoredCount, 0)
        XCTAssertNil(defaults.data(forKey: SourceProfileMirror.storageKey))
        XCTAssertEqual(
            UserDefaults.standard.data(forKey: SourceProfileMirror.storageKey),
            standardMirrorBefore
        )
    }

    /// A suite of its own per test, so the mirror never reads or writes the
    /// defaults the running simulator's app shares.
    private func mirrorDefaults() throws -> UserDefaults {
        let suiteName = "SourceProfileMirrorTests.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        return try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }
}
