// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import SwiftData
import XCTest
@testable import VPlayerCore

@MainActor
final class SwiftDataLibraryStoreCRUDTests: XCTestCase {
    private typealias Helpers = SwiftDataStoreTestHelpers

    func testStartupRecoversInterruptedRefreshOnceWithoutLosingCachedChannels() async throws {
        let (container, writer) = try Helpers.makeStore()
        let profile = try await writer.createProfile(Helpers.input(name: "手动源"), now: Helpers.date(10))
        let cached = Helpers.channel(profileID: profile.id, name: "已有频道", path: "cached")
        try await writer.installPlaylist(profileID: profile.id, channels: [cached], fetchedAt: Helpers.date(20))
        let context = RefreshSourceContext(source: SourceURLIdentity(url: profile.m3uURL), attemptID: UUID())
        let started = try await writer.beginRefresh(profileID: profile.id, resource: .playlist, context: context, at: Helpers.date(30))
        XCTAssertTrue(started)
        let restarted = SwiftDataLibraryStore(modelContainer: container)
        try await restarted.recoverInterruptedRefreshes()
        let profiles = try await restarted.profiles()
        let channels = try await restarted.channels(profileID: profile.id)
        XCTAssertEqual(profiles.first?.m3uStatus.state, .failed)
        XCTAssertNil(profiles.first?.m3uStatus.attemptID)
        XCTAssertEqual(channels, [cached])
        let retry = try await restarted.beginRefresh(profileID: profile.id, resource: .playlist, context: context, at: Helpers.date(40))
        XCTAssertTrue(retry)
        try await restarted.recoverInterruptedRefreshes()
        let retryProfiles = try await restarted.profiles()
        XCTAssertEqual(retryProfiles.first?.m3uStatus.state, .refreshing, "再次准备不能取消本进程的新刷新")
    }

    func testChannelQueryPreservesOrderAndStableIdentityAcrossReadBatches() async throws {
        let (container, writer) = try Helpers.makeStore()
        let profile = try await writer.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let expected = (0..<513).map { index in
            Channel(
                sourceProfileID: profile.id,
                displayName: "频道 \(index)",
                streamURL: URL(string: "https://stream.example/batched/\(index)")!,
                tvgID: "guide-\(index)",
                tvgName: nil,
                logoURL: nil,
                groupTitle: "分组 \(index % 3)",
                attributes: ["number": "\(index)"],
                order: index % 7
            )
        }.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
        try await writer.installPlaylist(
            profileID: profile.id,
            channels: Array(expected.reversed()),
            fetchedAt: Helpers.date(20)
        )
        let other = try await writer.createProfile(Helpers.input(name: "Other"), now: Helpers.date(30))
        try await writer.installPlaylist(
            profileID: other.id,
            channels: [Helpers.channel(profileID: other.id, name: "其他源", path: "other")],
            fetchedAt: Helpers.date(40)
        )

        // 使用全新读取上下文，避免安装时已注册的模型掩盖读取行为。
        let reader = SwiftDataLibraryStore(modelContainer: container)
        let actual = try await reader.channels(profileID: profile.id)

        XCTAssertEqual(actual, expected, "跨读取批次不能漏行、重复或改变同序号频道的稳定顺序")
    }

    func testEPGQueriesPreserveLexicalIDsOverlapAndPerChannelOrderAcrossReadBatches() async throws {
        let (container, writer) = try Helpers.makeStore()
        let profile = try await writer.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let snapshotID = UUID()
        let otherSnapshotID = UUID()
        let context = ModelContext(container)
        let profileID = profile.id
        let profileRecord = try XCTUnwrap(try context.fetch(
            FetchDescriptor<SourceProfileRecord>(predicate: #Predicate { $0.id == profileID })
        ).first)
        profileRecord.epgSnapshotID = snapshotID
        let identifiers = ["10", "2", "A", "a", "ä", "中"]
            + (0..<513).map { "guide-\($0)" }
        for identifier in identifiers.reversed() {
            context.insert(EPGChannelRecord(
                snapshotID: snapshotID,
                xmltvID: identifier,
                displayNames: ["名称 \(identifier)"],
                iconURLString: nil
            ))
        }
        context.insert(EPGChannelRecord(
            snapshotID: otherSnapshotID,
            xmltvID: "其他快照",
            displayNames: ["其他快照"],
            iconURLString: nil
        ))
        let channelIDs = ["guide-2", "guide-10"]
        for channelID in channelIDs {
            for index in (0..<513).reversed() {
                let stableID = String(format: "%04d", index) + "-" + channelID
                context.insert(ProgrammeRecord(
                    snapshotID: snapshotID,
                    stableID: stableID,
                    xmltvChannelID: channelID,
                    start: Helpers.date(100 + Double(index / 3)),
                    stop: Helpers.date(102 + Double(index / 3)),
                    title: "节目 \(index)",
                    subtitle: "副标题 \(index)",
                    programmeDescription: "说明 \(index)",
                    categories: ["类别"]
                ))
            }
        }
        let excluded: [(UUID, String, String, TimeInterval, TimeInterval)] = [
            (snapshotID, "end-at-lower", "guide-2", 90, 100),
            (snapshotID, "start-at-upper", "guide-2", 1_000, 1_001),
            (snapshotID, "unrequested-channel", "unrequested", 100, 101),
            (otherSnapshotID, "other-snapshot", "guide-2", 100, 101)
        ]
        for (id, stableID, channelID, start, stop) in excluded {
            context.insert(ProgrammeRecord(
                snapshotID: id,
                stableID: stableID,
                xmltvChannelID: channelID,
                start: Helpers.date(start),
                stop: Helpers.date(stop),
                title: "不应读取",
                subtitle: nil,
                programmeDescription: nil,
                categories: []
            ))
        }
        try context.save()
        let reader = SwiftDataLibraryStore(modelContainer: container)

        let channels = try await reader.epgChannels(profileID: profile.id)
        XCTAssertEqual(channels.map(\.id), identifiers.sorted(), "XMLTV ID 保留字典序，不能变为自然排序")
        let window = Helpers.date(100)..<Helpers.date(1_000)
        let grouped = try await reader.programmes(
            profileID: profile.id,
            xmltvChannelIDs: Set(channelIDs + ["missing"]),
            overlapping: window
        )
        XCTAssertEqual(Set(grouped.keys), Set(channelIDs), "没有节目的请求频道不新增空字典项")
        for channelID in channelIDs {
            let expectedIDs = (0..<513).map { String(format: "%04d", $0) + "-" + channelID }
            let programmes = try XCTUnwrap(grouped[channelID])
            XCTAssertEqual(programmes.map(\.id), expectedIDs)
            XCTAssertEqual(programmes[256].subtitle, "副标题 256")
            XCTAssertEqual(programmes[256].summary, "说明 256")
            XCTAssertEqual(programmes[256].categories, ["类别"])
            let single = try await reader.programmes(
                profileID: profile.id,
                xmltvChannelID: channelID,
                overlapping: window
            )
            XCTAssertEqual(single, programmes, "单频道和批量读取保留相同的半开区间及排序")
        }
        let empty = try await reader.programmes(
            profileID: profile.id,
            xmltvChannelIDs: [],
            overlapping: window
        )
        XCTAssertTrue(empty.isEmpty)
    }

    func testCorruptChannelAttributesPreserveDecodingCaseAndReason() async throws {
        let fixtures: [(String, String, String)] = [
            ("{", "dataCorrupted", "not valid JSON"),
            (#"{"tvg-id":42}"#, "typeMismatch", "Expected to decode String"),
            (#"{"tvg-id":null}"#, "valueNotFound", "null value")
        ]
        for (json, expectedCase, expectedReason) in fixtures {
            let (container, store) = try Helpers.makeStore()
            let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
            try await store.installPlaylist(
                profileID: profile.id,
                channels: [Helpers.channel(profileID: profile.id, name: "Live", path: "live")],
                fetchedAt: Helpers.date(20)
            )
            let context = ModelContext(container)
            let record = try XCTUnwrap(try context.fetch(FetchDescriptor<ChannelRecord>()).first)
            record.attributesJSON = Data(json.utf8)
            try context.save()
            let reopened = SwiftDataLibraryStore(modelContainer: container)

            do {
                _ = try await reopened.channels(profileID: profile.id)
                XCTFail("损坏的频道属性应读取失败")
            } catch {
                let shown = String(reflecting: error)
                XCTAssertTrue(shown.contains("attributesJSON"), shown)
                XCTAssertTrue(shown.contains("DecodingError"), shown)
                XCTAssertTrue(shown.contains(expectedCase), shown)
                XCTAssertTrue(shown.localizedCaseInsensitiveContains(expectedReason), shown)
            }
        }
    }

    func testCorruptProfileFieldsIdentifyTheInvalidField() async throws {
        let mutations: [(String, (SourceProfileRecord) -> Void)] = [
            ("m3uURLString", { $0.m3uURLString = "http://[" }),
            ("epgURLString", { $0.epgURLString = "http://[" }),
            ("m3uRefreshIntervalRaw", { $0.m3uRefreshIntervalRaw = -1 }),
            ("epgRefreshIntervalRaw", { $0.epgRefreshIntervalRaw = -1 }),
            ("m3uStateRaw", { $0.m3uStateRaw = "unknown" }),
            ("epgStateRaw", { $0.epgStateRaw = "unknown" })
        ]
        for (field, mutate) in mutations {
            let (container, store) = try Helpers.makeStore()
            _ = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
            let context = ModelContext(container)
            let record = try XCTUnwrap(try context.fetch(FetchDescriptor<SourceProfileRecord>()).first)
            mutate(record)
            try context.save()
            let reopened = SwiftDataLibraryStore(modelContainer: container)

            do {
                _ = try await reopened.profiles()
                XCTFail("损坏的源配置应读取失败")
            } catch {
                let shown = String(reflecting: error)
                XCTAssertTrue(shown.contains(field), shown)
                XCTAssertFalse(shown.contains("http://["), shown)
            }
        }
    }

    func testCorruptChannelURLIdentifiesTheInvalidField() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [Helpers.channel(profileID: profile.id, name: "Live", path: "live")],
            fetchedAt: Helpers.date(20)
        )
        let context = ModelContext(container)
        let record = try XCTUnwrap(try context.fetch(FetchDescriptor<ChannelRecord>()).first)
        record.streamURLString = "http://["
        try context.save()
        let reopened = SwiftDataLibraryStore(modelContainer: container)

        do {
            _ = try await reopened.channels(profileID: profile.id)
            XCTFail("损坏的频道地址应读取失败")
        } catch {
            let shown = String(reflecting: error)
            XCTAssertTrue(shown.contains("streamURLString"), shown)
            XCTAssertFalse(shown.contains("http://["), shown)
        }
    }

    func testCreatingProfilesSelectsFirstAndKeepsProfileChannelsIsolated() async throws {
        let (_, store) = try Helpers.makeStore()
        let first = try await store.createProfile(Helpers.input(name: "First"), now: Helpers.date(10))
        let second = try await store.createProfile(Helpers.input(name: "Second"), now: Helpers.date(20))

        let initiallyActive = try await store.activeProfile()
        XCTAssertEqual(initiallyActive?.id, first.id)

        try await store.installPlaylist(
            profileID: first.id,
            channels: [Helpers.channel(profileID: first.id, name: "First channel", path: "first")],
            fetchedAt: Helpers.date(30)
        )
        try await store.installPlaylist(
            profileID: second.id,
            channels: [Helpers.channel(profileID: second.id, name: "Second channel", path: "second")],
            fetchedAt: Helpers.date(40)
        )
        try await store.setActiveProfile(id: second.id)

        let active = try await store.activeProfile()
        let firstChannels = try await store.channels(profileID: first.id)
        let secondChannels = try await store.channels(profileID: second.id)
        XCTAssertEqual(active?.id, second.id)
        XCTAssertEqual(firstChannels.map(\.displayName), ["First channel"])
        XCTAssertEqual(secondChannels.map(\.displayName), ["Second channel"])
    }

    func testPlaylistReplacementReturnsOnlyNewSnapshotAndPreservesManualMapping() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let firstChannel = Helpers.channel(profileID: profile.id, name: "Old name", path: "stable")
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [firstChannel, Helpers.channel(profileID: profile.id, name: "Removed", path: "removed")],
            fetchedAt: Helpers.date(20)
        )
        try await store.setManualMapping(
            profileID: profile.id,
            channelID: firstChannel.id,
            xmltvChannelID: "xmltv-stable"
        )

        let replacement = Helpers.channel(profileID: profile.id, name: "New name", path: "stable")
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [replacement],
            fetchedAt: Helpers.date(30)
        )

        let installedChannels = try await store.channels(profileID: profile.id)
        let mapping = try await store.manualMapping(profileID: profile.id, channelID: replacement.id)
        XCTAssertEqual(installedChannels, [replacement])
        XCTAssertEqual(
            mapping,
            ManualEPGMapping(
                sourceProfileID: profile.id,
                channelID: replacement.id,
                xmltvChannelID: "xmltv-stable"
            )
        )
    }

    func testConditionalManualMappingRejectsInactiveProfile() async throws {
        let (_, store) = try Helpers.makeStore()
        _ = try await store.createProfile(Helpers.input(name: "Active"), now: Helpers.date(10))
        let inactive = try await store.createProfile(Helpers.input(name: "Inactive"), now: Helpers.date(20))
        let inactiveChannel = Helpers.channel(profileID: inactive.id, name: "Inactive", path: "inactive")
        try await store.installPlaylist(
            profileID: inactive.id,
            channels: [inactiveChannel],
            fetchedAt: Helpers.date(30)
        )

        let persisted = try await store.setManualMappingIfCurrentChannel(
            profileID: inactive.id,
            channelID: inactiveChannel.id,
            xmltvChannelID: "inactive-epg"
        )
        let mapping = try await store.manualMapping(
            profileID: inactive.id,
            channelID: inactiveChannel.id
        )

        XCTAssertFalse(persisted)
        XCTAssertNil(mapping)
    }

    func testConditionalManualMappingRejectsAbsentAndOldSnapshotChannels() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let oldChannel = Helpers.channel(profileID: profile.id, name: "Old", path: "old")
        let currentChannel = Helpers.channel(profileID: profile.id, name: "Current", path: "current")
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [oldChannel],
            fetchedAt: Helpers.date(20)
        )
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [currentChannel],
            fetchedAt: Helpers.date(30)
        )

        let oldPersisted = try await store.setManualMappingIfCurrentChannel(
            profileID: profile.id,
            channelID: oldChannel.id,
            xmltvChannelID: "old-epg"
        )
        let absentPersisted = try await store.setManualMappingIfCurrentChannel(
            profileID: profile.id,
            channelID: "missing-channel",
            xmltvChannelID: "missing-epg"
        )
        let oldMapping = try await store.manualMapping(
            profileID: profile.id,
            channelID: oldChannel.id
        )
        let absentMapping = try await store.manualMapping(
            profileID: profile.id,
            channelID: "missing-channel"
        )

        XCTAssertFalse(oldPersisted)
        XCTAssertFalse(absentPersisted)
        XCTAssertNil(oldMapping)
        XCTAssertNil(absentMapping)
    }

    func testConditionalManualMappingSetsAndClearsCurrentChannel() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let currentChannel = Helpers.channel(profileID: profile.id, name: "Current", path: "current")
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [currentChannel],
            fetchedAt: Helpers.date(20)
        )

        let setPersisted = try await store.setManualMappingIfCurrentChannel(
            profileID: profile.id,
            channelID: currentChannel.id,
            xmltvChannelID: "current-epg"
        )
        let setMapping = try await store.manualMapping(
            profileID: profile.id,
            channelID: currentChannel.id
        )
        let clearPersisted = try await store.setManualMappingIfCurrentChannel(
            profileID: profile.id,
            channelID: currentChannel.id,
            xmltvChannelID: nil
        )
        let clearedMapping = try await store.manualMapping(
            profileID: profile.id,
            channelID: currentChannel.id
        )

        XCTAssertTrue(setPersisted)
        XCTAssertEqual(setMapping?.xmltvChannelID, "current-epg")
        XCTAssertTrue(clearPersisted)
        XCTAssertNil(clearedMapping)
    }

    func testConditionalManualMappingSaveFailureRollsBackSetAndClear() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let currentChannel = Helpers.channel(profileID: profile.id, name: "Current", path: "current")
        try await initialStore.installPlaylist(
            profileID: profile.id,
            channels: [currentChannel],
            fetchedAt: Helpers.date(20)
        )
        try await initialStore.setManualMapping(
            profileID: profile.id,
            channelID: currentChannel.id,
            xmltvChannelID: "original-epg"
        )
        let failingStore = Helpers.makeStore(container: container, failingSave: .manualMapping)

        let setError = await XCTAssertThrowsErrorAsync {
            _ = try await failingStore.setManualMappingIfCurrentChannel(
                profileID: profile.id,
                channelID: currentChannel.id,
                xmltvChannelID: "replacement-epg"
            )
        }
        let clearError = await XCTAssertThrowsErrorAsync {
            _ = try await failingStore.setManualMappingIfCurrentChannel(
                profileID: profile.id,
                channelID: currentChannel.id,
                xmltvChannelID: nil
            )
        }
        let verificationStore = SwiftDataLibraryStore(modelContainer: container)
        let mapping = try await verificationStore.manualMapping(
            profileID: profile.id,
            channelID: currentChannel.id
        )

        XCTAssertEqual(setError as? InjectedSaveError, .expected)
        XCTAssertEqual(clearError as? InjectedSaveError, .expected)
        XCTAssertEqual(mapping?.xmltvChannelID, "original-epg")
    }

    func testFailedPlaylistStagingLeavesPreviousSnapshotQueryable() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let original = Helpers.channel(profileID: profile.id, name: "Original", path: "original")
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [original],
            fetchedAt: Helpers.date(20)
        )
        let duplicate = Helpers.channel(profileID: profile.id, name: "Duplicate", path: "duplicate")

        _ = await XCTAssertThrowsErrorAsync {
            try await store.installPlaylist(
                profileID: profile.id,
                channels: [duplicate, duplicate],
                fetchedAt: Helpers.date(30)
            )
        }

        let installedChannels = try await store.channels(profileID: profile.id)
        XCTAssertEqual(installedChannels, [original])
    }

    func testFailedProfileUpdateRollsBackBeforeUnrelatedSave() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let first = try await initialStore.createProfile(Helpers.input(name: "First"), now: Helpers.date(10))
        let second = try await initialStore.createProfile(Helpers.input(name: "Second"), now: Helpers.date(20))
        let failingStore = Helpers.makeStore(container: container, failingSave: .profileUpdate)

        let error = await XCTAssertThrowsErrorAsync {
            try await failingStore.updateProfile(
                id: first.id,
                input: try Helpers.input(name: "Leaked update"),
                now: Helpers.date(30)
            )
        }
        XCTAssertEqual(error as? InjectedSaveError, .expected)

        let afterFailure = try await failingStore.profiles()
        XCTAssertEqual(afterFailure.map(\.name), ["First", "Second"])

        try await failingStore.recordAttempt(profileID: second.id, resource: .epg, at: Helpers.date(40))
        let verificationStore = SwiftDataLibraryStore(modelContainer: container)
        let afterUnrelatedSave = try await verificationStore.profiles()
        XCTAssertEqual(afterUnrelatedSave.map(\.name), ["First", "Second"])
        XCTAssertEqual(afterUnrelatedSave[1].epgStatus.state, .refreshing)
    }

    func testNameAndIntervalEditPreservesBothSnapshotsStatusesAndManualMapping() async throws {
        let fixture = try await Helpers.seededRetargetFixture()
        let originalProfiles = try await fixture.store.profiles()
        let originalProfile = try XCTUnwrap(originalProfiles.first)
        let originalPointers = try Helpers.snapshotPointers(
            fixture.container,
            profileID: fixture.profile.id
        )
        let originalInventory = try Helpers.snapshotInventory(fixture.container)

        try await fixture.store.updateProfile(
            id: fixture.profile.id,
            input: try Helpers.editedInput(
                originalProfile,
                name: "Renamed",
                m3uRefreshInterval: .hourly,
                epgRefreshInterval: .sixHours
            ),
            now: Helpers.date(50)
        )

        let updatedProfiles = try await fixture.store.profiles()
        let updated = try XCTUnwrap(updatedProfiles.first)
        let channels = try await fixture.store.channels(profileID: fixture.profile.id)
        let epgChannels = try await fixture.store.epgChannels(profileID: fixture.profile.id)
        let mapping = try await fixture.store.manualMapping(
            profileID: fixture.profile.id,
            channelID: fixture.playlistChannel.id
        )
        XCTAssertEqual(updated.name, "Renamed")
        XCTAssertEqual(updated.m3uURL, originalProfile.m3uURL)
        XCTAssertEqual(updated.epgURL, originalProfile.epgURL)
        XCTAssertEqual(updated.m3uRefreshInterval, .hourly)
        XCTAssertEqual(updated.epgRefreshInterval, .sixHours)
        XCTAssertEqual(updated.m3uStatus, originalProfile.m3uStatus)
        XCTAssertEqual(updated.epgStatus, originalProfile.epgStatus)
        XCTAssertEqual(
            try Helpers.snapshotPointers(fixture.container, profileID: fixture.profile.id).playlist,
            originalPointers.playlist
        )
        XCTAssertEqual(
            try Helpers.snapshotPointers(fixture.container, profileID: fixture.profile.id).epg,
            originalPointers.epg
        )
        Helpers.assertInventory(try Helpers.snapshotInventory(fixture.container), equals: originalInventory)
        XCTAssertEqual(channels, [fixture.playlistChannel])
        XCTAssertEqual(epgChannels.map(\.id), ["guide"])
        XCTAssertEqual(mapping?.xmltvChannelID, "manual-guide")
    }

    func testM3UURLRetargetInvalidatesOnlyPlaylistAndCleansOldSnapshot() async throws {
        let fixture = try await Helpers.seededRetargetFixture()
        let playlistAttemptID = UUID()
        try await fixture.store.recordFailure(
            profileID: fixture.profile.id,
            resource: .playlist,
            summary: "stale playlist failure",
            at: Helpers.date(50),
            attemptID: playlistAttemptID
        )
        let profilesBeforeUpdate = try await fixture.store.profiles()
        let before = try XCTUnwrap(profilesBeforeUpdate.first)
        let oldPointers = try Helpers.snapshotPointers(fixture.container, profileID: fixture.profile.id)
        let oldPlaylistID = try XCTUnwrap(oldPointers.playlist)
        let oldEPGID = try XCTUnwrap(oldPointers.epg)
        XCTAssertNotNil(before.m3uStatus.lastAttemptAt)
        XCTAssertNotNil(before.m3uStatus.lastSuccessAt)
        XCTAssertEqual(before.m3uStatus.state, .failed)
        XCTAssertNotNil(before.m3uStatus.errorSummary)
        XCTAssertEqual(before.m3uStatus.attemptID, playlistAttemptID)

        let replacementURL = URL(
            string: "https://User:Pass@EXAMPLE.test:443/a%2Fb?sig=A%2BB#x"
        )!
        try await fixture.store.updateProfile(
            id: fixture.profile.id,
            input: try Helpers.editedInput(before, m3uURL: replacementURL),
            now: Helpers.date(60)
        )

        let profilesAfterUpdate = try await fixture.store.profiles()
        let updated = try XCTUnwrap(profilesAfterUpdate.first)
        let pointers = try Helpers.snapshotPointers(fixture.container, profileID: fixture.profile.id)
        let inventory = try Helpers.snapshotInventory(fixture.container)
        let channels = try await fixture.store.channels(profileID: fixture.profile.id)
        let epgChannels = try await fixture.store.epgChannels(profileID: fixture.profile.id)
        let mapping = try await fixture.store.manualMapping(
            profileID: fixture.profile.id,
            channelID: fixture.playlistChannel.id
        )
        XCTAssertEqual(updated.m3uURL.absoluteString, replacementURL.absoluteString)
        XCTAssertEqual(updated.m3uStatus, ResourceRefreshStatus())
        XCTAssertEqual(updated.epgStatus, before.epgStatus)
        XCTAssertNil(pointers.playlist)
        XCTAssertEqual(pointers.epg, oldEPGID)
        XCTAssertEqual(channels, [])
        XCTAssertEqual(epgChannels.map(\.id), ["guide"])
        XCTAssertEqual(mapping?.xmltvChannelID, "manual-guide")
        XCTAssertFalse(inventory.playlistHeaderIDs.contains(oldPlaylistID))
        XCTAssertFalse(inventory.channels.contains { $0.snapshotID == oldPlaylistID })
        XCTAssertEqual(inventory.epgHeaderIDs, [oldEPGID])
        XCTAssertTrue(inventory.epgChannels.allSatisfy { $0.snapshotID == oldEPGID })
        XCTAssertTrue(inventory.programmes.allSatisfy { $0.snapshotID == oldEPGID })
    }

    func testEPGURLRetargetInvalidatesOnlyEPGAndCleansOldSnapshot() async throws {
        let fixture = try await Helpers.seededRetargetFixture()
        let epgAttemptID = UUID()
        try await fixture.store.recordFailure(
            profileID: fixture.profile.id,
            resource: .epg,
            summary: "stale EPG failure",
            at: Helpers.date(50),
            attemptID: epgAttemptID
        )
        let profilesBeforeUpdate = try await fixture.store.profiles()
        let before = try XCTUnwrap(profilesBeforeUpdate.first)
        let oldPointers = try Helpers.snapshotPointers(fixture.container, profileID: fixture.profile.id)
        let oldPlaylistID = try XCTUnwrap(oldPointers.playlist)
        let oldEPGID = try XCTUnwrap(oldPointers.epg)
        XCTAssertNotNil(before.epgStatus.lastAttemptAt)
        XCTAssertNotNil(before.epgStatus.lastSuccessAt)
        XCTAssertEqual(before.epgStatus.state, .failed)
        XCTAssertNotNil(before.epgStatus.errorSummary)
        XCTAssertEqual(before.epgStatus.attemptID, epgAttemptID)

        let replacementURL = URL(string: "https://epg.example/replacement.xml")!
        try await fixture.store.updateProfile(
            id: fixture.profile.id,
            input: try Helpers.editedInput(before, epgURL: replacementURL),
            now: Helpers.date(60)
        )
        await fixture.store.waitForPendingBackgroundCleanup()

        let profilesAfterUpdate = try await fixture.store.profiles()
        let updated = try XCTUnwrap(profilesAfterUpdate.first)
        let pointers = try Helpers.snapshotPointers(fixture.container, profileID: fixture.profile.id)
        let inventory = try Helpers.snapshotInventory(fixture.container)
        let channels = try await fixture.store.channels(profileID: fixture.profile.id)
        let epgChannels = try await fixture.store.epgChannels(profileID: fixture.profile.id)
        let epgProgrammeCount = try await fixture.store.epgProgrammeCount(
            profileID: fixture.profile.id
        )
        let mapping = try await fixture.store.manualMapping(
            profileID: fixture.profile.id,
            channelID: fixture.playlistChannel.id
        )
        XCTAssertEqual(updated.epgURL.absoluteString, replacementURL.absoluteString)
        XCTAssertEqual(updated.epgStatus, ResourceRefreshStatus())
        XCTAssertEqual(updated.m3uStatus, before.m3uStatus)
        XCTAssertEqual(pointers.playlist, oldPlaylistID)
        XCTAssertNil(pointers.epg)
        XCTAssertEqual(channels, [fixture.playlistChannel])
        XCTAssertEqual(epgChannels, [])
        XCTAssertEqual(epgProgrammeCount, 0)
        XCTAssertEqual(mapping?.xmltvChannelID, "manual-guide")
        XCTAssertEqual(inventory.playlistHeaderIDs, [oldPlaylistID])
        XCTAssertTrue(inventory.channels.allSatisfy { $0.snapshotID == oldPlaylistID })
        XCTAssertFalse(inventory.epgHeaderIDs.contains(oldEPGID))
        XCTAssertFalse(inventory.epgChannels.contains { $0.snapshotID == oldEPGID })
        XCTAssertFalse(inventory.programmes.contains { $0.snapshotID == oldEPGID })
    }

    func testPlaylistPointerSaveFailurePreservesOldPointerAndRemovesAllStagingRows() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let original = Helpers.channel(profileID: profile.id, name: "Original", path: "original")
        let replacement = Helpers.channel(profileID: profile.id, name: "Replacement", path: "replacement")
        let originalEPGURL = try Helpers.temporaryXML(
            Helpers.singleProgrammeXMLTV(channelID: "original-epg", title: "Original EPG")
        )
        defer { try? FileManager.default.removeItem(at: originalEPGURL) }
        try await initialStore.installPlaylist(
            profileID: profile.id,
            channels: [original],
            fetchedAt: Helpers.date(20)
        )
        _ = try await initialStore.installEPG(
            profileID: profile.id,
            fileURL: originalEPGURL,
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
        let originalPlaylist = try await initialStore.channels(profileID: profile.id)
        let originalEPGChannels = try await initialStore.epgChannels(profileID: profile.id)
        let originalProgrammes = try await initialStore.programmes(
            profileID: profile.id,
            xmltvChannelID: "original-epg",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        let originalInventory = try Helpers.snapshotInventory(container)
        let failingStore = Helpers.makeStore(container: container, failingSave: .playlistPointer)

        let error = await XCTAssertThrowsErrorAsync {
            try await failingStore.installPlaylist(
                profileID: profile.id,
                channels: [replacement],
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
            xmltvChannelID: "original-epg",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        XCTAssertEqual(pointersAfterFailure.playlist, originalPointers.playlist)
        XCTAssertEqual(pointersAfterFailure.epg, originalPointers.epg)
        XCTAssertEqual(profileAfterFailure.m3uStatus, originalProfile.m3uStatus)
        XCTAssertEqual(profileAfterFailure.epgStatus, originalProfile.epgStatus)
        XCTAssertEqual(playlistAfterFailure, originalPlaylist)
        XCTAssertEqual(epgChannelsAfterFailure, originalEPGChannels)
        XCTAssertEqual(programmesAfterFailure, originalProgrammes)
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: originalInventory)
    }

    func testPlaylistCleanupSaveFailureStillReportsInstallSuccessAndDefersPurge() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let initialStore = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await initialStore.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let original = Helpers.channel(profileID: profile.id, name: "Original", path: "original")
        let replacement = Helpers.channel(profileID: profile.id, name: "Replacement", path: "replacement")
        try await initialStore.installPlaylist(
            profileID: profile.id,
            channels: [original],
            fetchedAt: Helpers.date(20)
        )
        try await initialStore.recordSuccess(profileID: profile.id, resource: .playlist, at: Helpers.date(25))
        let failingStore = Helpers.makeStore(container: container, failingSave: .playlistCleanup)

        try await failingStore.installPlaylist(
            profileID: profile.id,
            channels: [replacement],
            fetchedAt: Helpers.date(30)
        )

        let installedChannels = try await failingStore.channels(profileID: profile.id)
        let profiles = try await failingStore.profiles()
        XCTAssertEqual(installedChannels, [replacement])
        XCTAssertEqual(profiles.first?.m3uStatus.state, .succeeded)
        try await failingStore.setManualMapping(
            profileID: profile.id,
            channelID: replacement.id,
            xmltvChannelID: "unrelated-save"
        )
        XCTAssertEqual(
            try ModelContext(container).fetch(FetchDescriptor<PlaylistSnapshotRecord>()).count,
            2
        )

        try await failingStore.purgeUnreferencedSnapshots()

        let remainingHeaders = try ModelContext(container).fetch(FetchDescriptor<PlaylistSnapshotRecord>())
        let channelsAfterPurge = try await failingStore.channels(profileID: profile.id)
        XCTAssertEqual(remainingHeaders.count, 1)
        XCTAssertEqual(remainingHeaders.first?.channelCount, 1)
        XCTAssertEqual(channelsAfterPurge, [replacement])
    }

    func testDeletingActiveProfileSelectsOldestRemainingThenNil() async throws {
        let (_, store) = try Helpers.makeStore()
        let first = try await store.createProfile(Helpers.input(name: "First"), now: Helpers.date(10))
        let oldestRemaining = try await store.createProfile(Helpers.input(name: "Second"), now: Helpers.date(20))
        let newest = try await store.createProfile(Helpers.input(name: "Third"), now: Helpers.date(30))
        try await store.setActiveProfile(id: newest.id)

        try await store.deleteProfile(id: newest.id)
        let activeAfterNewestDeletion = try await store.activeProfile()
        XCTAssertEqual(activeAfterNewestDeletion?.id, first.id)
        try await store.deleteProfile(id: first.id)
        let activeAfterFirstDeletion = try await store.activeProfile()
        XCTAssertEqual(activeAfterFirstDeletion?.id, oldestRemaining.id)
        try await store.deleteProfile(id: oldestRemaining.id)
        let activeAfterAllDeleted = try await store.activeProfile()
        XCTAssertNil(activeAfterAllDeleted)
    }

    func testStartupMaintenancePurgesOnlyUnreferencedSnapshots() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [Helpers.channel(profileID: profile.id, name: "Live", path: "live")],
            fetchedAt: Helpers.date(20)
        )
        let validURL = try Helpers.temporaryXML(
            "<tv><channel id=\"news\"><display-name>News</display-name></channel></tv>"
        )
        defer { try? FileManager.default.removeItem(at: validURL) }
        _ = try await store.installEPG(profileID: profile.id, fileURL: validURL, fetchedAt: Helpers.date(30))

        let context = ModelContext(container)
        let profileID = profile.id
        let profileRecord = try XCTUnwrap(try context.fetch(FetchDescriptor<SourceProfileRecord>(
            predicate: #Predicate { $0.id == profileID }
        )).first)
        let referencedPlaylistID = try XCTUnwrap(profileRecord.playlistSnapshotID)
        let referencedEPGID = try XCTUnwrap(profileRecord.epgSnapshotID)
        let abandonedPlaylistID = UUID()
        let abandonedEPGID = UUID()
        context.insert(PlaylistSnapshotRecord(
            id: abandonedPlaylistID,
            sourceProfileID: profile.id,
            fetchedAt: Helpers.date(40),
            channelCount: 1
        ))
        context.insert(ChannelRecord(
            snapshotID: abandonedPlaylistID,
            sourceProfileID: profile.id,
            stableID: "abandoned-channel",
            displayName: "Abandoned",
            streamURLString: "https://stream.example/abandoned",
            tvgID: nil,
            tvgName: nil,
            logoURLString: nil,
            groupTitle: nil,
            attributesJSON: Data("{}".utf8),
            order: 0
        ))
        context.insert(EPGSnapshotRecord(
            id: abandonedEPGID,
            sourceProfileID: profile.id,
            fetchedAt: Helpers.date(40),
            channelCount: 1,
            programmeCount: 0
        ))
        context.insert(EPGChannelRecord(
            snapshotID: abandonedEPGID,
            xmltvID: "abandoned-epg",
            displayNames: ["Abandoned"],
            iconURLString: nil
        ))
        try context.save()

        try await store.purgeUnreferencedSnapshots()

        let verificationContext = ModelContext(container)
        XCTAssertEqual(
            Set(try verificationContext.fetch(FetchDescriptor<PlaylistSnapshotRecord>()).map(\.id)),
            [referencedPlaylistID]
        )
        XCTAssertEqual(
            Set(try verificationContext.fetch(FetchDescriptor<EPGSnapshotRecord>()).map(\.id)),
            [referencedEPGID]
        )
        let channels = try await store.channels(profileID: profile.id)
        let epgChannels = try await store.epgChannels(profileID: profile.id)
        XCTAssertEqual(channels.map(\.displayName), ["Live"])
        XCTAssertEqual(epgChannels.map(\.id), ["news"])
    }

    func testDeleteProfileUsesPostCommitBatchDeletesForPlaylistAndEPGSnapshots() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let contextProbe = SaveContextObservationProbe()
        let store = SwiftDataLibraryStore(
            modelContainer: container,
            saveContextObserver: { contextProbe.record($0) }
        ) { _ in }

        let deleted = try await store.createProfile(Helpers.input(name: "Deleted"), now: Helpers.date(10))
        let kept = try await store.createProfile(Helpers.input(name: "Kept"), now: Helpers.date(20))

        let deletedChannels = (0..<12).map {
            Helpers.channel(profileID: deleted.id, name: "Deleted \($0)", path: "deleted-\($0)")
        }
        let keptChannel = Helpers.channel(profileID: kept.id, name: "Kept", path: "kept")
        try await store.installPlaylist(profileID: deleted.id, channels: deletedChannels, fetchedAt: Helpers.date(30))
        try await store.installPlaylist(profileID: kept.id, channels: [keptChannel], fetchedAt: Helpers.date(31))

        let deletedEPGURL = try Helpers.temporaryXML(Helpers.batchedXMLTV(programmeCount: 25))
        let keptEPGURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "kept-guide", title: "Kept Show"))
        defer {
            try? FileManager.default.removeItem(at: deletedEPGURL)
            try? FileManager.default.removeItem(at: keptEPGURL)
        }
        _ = try await store.installEPG(profileID: deleted.id, fileURL: deletedEPGURL, fetchedAt: Helpers.date(40))
        _ = try await store.installEPG(profileID: kept.id, fileURL: keptEPGURL, fetchedAt: Helpers.date(41))
        try await store.setManualMapping(profileID: deleted.id, channelID: deletedChannels[0].id, xmltvChannelID: "guide")
        try await store.setManualMapping(profileID: kept.id, channelID: keptChannel.id, xmltvChannelID: "kept-guide")

        let keptPointers = try Helpers.snapshotPointers(container, profileID: kept.id)
        try await store.deleteProfile(id: deleted.id)
        await store.waitForPendingBackgroundCleanup()

        let remainingProfiles = try await store.profiles()
        XCTAssertEqual(remainingProfiles.map(\.id), [kept.id])
        let inventory = try Helpers.snapshotInventory(container)
        XCTAssertEqual(inventory.playlistHeaderIDs, [try XCTUnwrap(keptPointers.playlist)])
        XCTAssertEqual(inventory.channels.map(\.valueID), [keptChannel.id])
        XCTAssertEqual(inventory.epgHeaderIDs, [try XCTUnwrap(keptPointers.epg)])
        XCTAssertEqual(inventory.epgChannels.map(\.valueID), ["kept-guide"])
        XCTAssertEqual(inventory.programmes.count, 1)
        let keptMapping = try await store.manualMapping(profileID: kept.id, channelID: keptChannel.id)
        XCTAssertEqual(keptMapping?.xmltvChannelID, "kept-guide")
        XCTAssertEqual(
            try ModelContext(container).fetch(FetchDescriptor<ManualEPGMappingRecord>()).count,
            1
        )

        let deletePhases = contextProbe.recorded.filter {
            $0.phase == .profileDelete || $0.phase == .playlistCleanup || $0.phase == .epgCleanup
        }
        XCTAssertEqual(
            deletePhases.map(\.phase),
            [.profileDelete, .playlistCleanup, .epgCleanup]
        )
        let profileDeleteObservation = try XCTUnwrap(deletePhases.first { $0.phase == .profileDelete })
        XCTAssertEqual(
            profileDeleteObservation.deletedModelCount,
            2,
            "profileDelete 事务只删除配置与手动映射，不应逐行加载频道与节目单"
        )
        let playlistCleanupObservation = try XCTUnwrap(deletePhases.first { $0.phase == .playlistCleanup })
        let epgCleanupObservation = try XCTUnwrap(deletePhases.first { $0.phase == .epgCleanup })
        XCTAssertEqual(playlistCleanupObservation.deletedModelCount, 0)
        XCTAssertEqual(epgCleanupObservation.deletedModelCount, 0)
    }
}
