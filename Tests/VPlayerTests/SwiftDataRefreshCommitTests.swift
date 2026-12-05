// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import SwiftData
import XCTest
@testable import VPlayerCore

@MainActor
final class SwiftDataRefreshCommitTests: XCTestCase {
    private typealias Helpers = SwiftDataStoreTestHelpers

    func testAtomicPlaylistRefreshCommitSaveFailureRollsBackPointerAndSuccessStatus() async throws {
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
        try await initialStore.recordSuccess(
            profileID: profile.id,
            resource: .playlist,
            at: Helpers.date(30)
        )
        let attemptID = UUID(uuidString: "00000000-0000-0000-0000-000000000951")!
        let refreshContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.m3uURL),
            attemptID: attemptID
        )
        try await initialStore.recordAttempt(
            profileID: profile.id,
            resource: .playlist,
            at: Helpers.date(40),
            attemptID: attemptID
        )
        let originalPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let originalInventory = try Helpers.snapshotInventory(container)
        let failingStore = Helpers.makeStore(container: container, failingSave: .playlistPointer)

        let error = await XCTAssertThrowsErrorAsync {
            try await failingStore.commitPlaylistRefresh(
                profileID: profile.id,
                channels: [replacement],
                fetchedAt: Helpers.date(50),
                context: refreshContext
            )
        }

        XCTAssertEqual(error as? InjectedSaveError, .expected)
        XCTAssertEqual(try Helpers.snapshotPointers(container, profileID: profile.id).playlist, originalPointers.playlist)
        let activeChannels = try await failingStore.channels(profileID: profile.id)
        let profiles = try await failingStore.profiles()
        let currentProfile = try XCTUnwrap(profiles.first)
        XCTAssertEqual(activeChannels, [original])
        XCTAssertEqual(currentProfile.m3uStatus.state, .refreshing)
        XCTAssertEqual(currentProfile.m3uStatus.lastAttemptAt, Helpers.date(40))
        XCTAssertEqual(currentProfile.m3uStatus.lastSuccessAt, Helpers.date(30))
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: originalInventory)
    }

    func testAtomicEPGRefreshCommitSaveFailureRollsBackPointerAndSuccessStatus() async throws {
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
        try await initialStore.recordSuccess(
            profileID: profile.id,
            resource: .epg,
            at: Helpers.date(30)
        )
        let attemptID = UUID(uuidString: "00000000-0000-0000-0000-000000000952")!
        let refreshContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.epgURL),
            attemptID: attemptID
        )
        try await initialStore.recordAttempt(
            profileID: profile.id,
            resource: .epg,
            at: Helpers.date(40),
            attemptID: attemptID
        )
        let originalPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let originalInventory = try Helpers.snapshotInventory(container)
        let failingStore = Helpers.makeStore(container: container, failingSave: .epgPointer)

        let error = await XCTAssertThrowsErrorAsync {
            _ = try await failingStore.commitEPGRefresh(
                profileID: profile.id,
                fileURL: replacementURL,
                fetchedAt: Helpers.date(50),
                context: refreshContext
            )
        }

        XCTAssertEqual(error as? InjectedSaveError, .expected)
        XCTAssertEqual(try Helpers.snapshotPointers(container, profileID: profile.id).epg, originalPointers.epg)
        let activeChannels = try await failingStore.epgChannels(profileID: profile.id)
        let profiles = try await failingStore.profiles()
        let currentProfile = try XCTUnwrap(profiles.first)
        XCTAssertEqual(activeChannels.map(\.id), ["original"])
        XCTAssertEqual(currentProfile.epgStatus.state, .refreshing)
        XCTAssertEqual(currentProfile.epgStatus.lastAttemptAt, Helpers.date(40))
        XCTAssertEqual(currentProfile.epgStatus.lastSuccessAt, Helpers.date(30))
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: originalInventory)
    }

    func testStatusUpdatesAffectOnlyRequestedResourceAndTruncateFailureSummary() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))

        try await store.recordAttempt(profileID: profile.id, resource: .epg, at: Helpers.date(20))
        try await store.recordSuccess(profileID: profile.id, resource: .epg, at: Helpers.date(30))
        try await store.recordAttempt(profileID: profile.id, resource: .playlist, at: Helpers.date(40))
        try await store.recordFailure(
            profileID: profile.id,
            resource: .playlist,
            summary: String(repeating: "x", count: 300),
            at: Helpers.date(50)
        )

        let profiles = try await store.profiles()
        let updated = try XCTUnwrap(profiles.first)
        XCTAssertEqual(updated.m3uStatus.lastAttemptAt, Helpers.date(40))
        XCTAssertNil(updated.m3uStatus.lastSuccessAt)
        XCTAssertEqual(updated.m3uStatus.state, .failed)
        XCTAssertEqual(updated.m3uStatus.errorSummary?.count, 240)
        XCTAssertEqual(updated.epgStatus.lastAttemptAt, Helpers.date(20))
        XCTAssertEqual(updated.epgStatus.lastSuccessAt, Helpers.date(30))
        XCTAssertEqual(updated.epgStatus.state, .succeeded)
        XCTAssertNil(updated.epgStatus.errorSummary)
    }

    func testConditionalBeginRejectsRetargetWithoutChangingStatusOrUpdatedAt() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let oldContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.m3uURL),
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000911")!
        )

        let beganOldSource = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: oldContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganOldSource)
        let startedProfiles = try await store.profiles()
        let started = try XCTUnwrap(startedProfiles.first)
        XCTAssertEqual(started.m3uStatus.state, .refreshing)
        XCTAssertEqual(started.m3uStatus.attemptID, oldContext.attemptID)

        let replacementURL = URL(string: "https://playlist.example/replacement.m3u")!
        try await store.updateProfile(
            id: profile.id,
            input: try Helpers.editedInput(started, m3uURL: replacementURL),
            now: Helpers.date(30)
        )
        let beganRetargetedSource = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: oldContext,
            at: Helpers.date(40)
        )
        XCTAssertFalse(beganRetargetedSource)

        let rejectedProfiles = try await store.profiles()
        let rejected = try XCTUnwrap(rejectedProfiles.first)
        XCTAssertEqual(rejected.m3uStatus, ResourceRefreshStatus())
        XCTAssertEqual(rejected.updatedAt, Helpers.date(30))
    }

    func testConditionalFailureRequiresCurrentSourceAndStoredAttempt() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let source = SourceURLIdentity(url: profile.epgURL)
        let oldContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000921")!
        )
        let currentContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000922")!
        )
        let beganOldAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: oldContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganOldAttempt)
        let beganCurrentAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: currentContext,
            at: Helpers.date(30)
        )
        XCTAssertTrue(beganCurrentAttempt)

        let persistedOldFailure = try await store.recordRefreshFailure(
            profileID: profile.id,
            resource: .epg,
            context: oldContext,
            summary: "obsolete failure",
            at: Helpers.date(40)
        )
        XCTAssertFalse(persistedOldFailure)

        let afterRejectedProfiles = try await store.profiles()
        let afterRejectedFailure = try XCTUnwrap(afterRejectedProfiles.first)
        XCTAssertEqual(afterRejectedFailure.epgStatus.state, .refreshing)
        XCTAssertEqual(afterRejectedFailure.epgStatus.attemptID, currentContext.attemptID)
        XCTAssertNil(afterRejectedFailure.epgStatus.errorSummary)
        XCTAssertEqual(afterRejectedFailure.updatedAt, Helpers.date(30))

        let persistedCurrentFailure = try await store.recordRefreshFailure(
            profileID: profile.id,
            resource: .epg,
            context: currentContext,
            summary: String(repeating: "x", count: 300),
            at: Helpers.date(50)
        )
        XCTAssertTrue(persistedCurrentFailure)
        let failedProfiles = try await store.profiles()
        let failed = try XCTUnwrap(failedProfiles.first)
        XCTAssertEqual(failed.epgStatus.state, .failed)
        XCTAssertEqual(failed.epgStatus.attemptID, currentContext.attemptID)
        XCTAssertEqual(failed.epgStatus.errorSummary?.count, 240)
        XCTAssertEqual(failed.updatedAt, Helpers.date(50))
    }

    func testOldSourceFailureWithStoredAttemptIsRejectedWithoutChangingStatus() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let attemptID = UUID(uuidString: "00000000-0000-0000-0000-000000000923")!
        let oldContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.m3uURL),
            attemptID: attemptID
        )
        let beganOldSource = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: oldContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganOldSource)
        let replacementURL = URL(string: "https://playlist.example/replacement.m3u")!
        try await store.updateProfile(
            id: profile.id,
            input: try Helpers.editedInput(profile, m3uURL: replacementURL),
            now: Helpers.date(30)
        )
        let currentContext = RefreshSourceContext(
            source: SourceURLIdentity(url: replacementURL),
            attemptID: attemptID
        )
        let beganCurrentSource = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: currentContext,
            at: Helpers.date(40)
        )
        XCTAssertTrue(beganCurrentSource)

        let persistedOldSourceFailure = try await store.recordRefreshFailure(
            profileID: profile.id,
            resource: .playlist,
            context: oldContext,
            summary: "obsolete",
            at: Helpers.date(50)
        )

        XCTAssertFalse(persistedOldSourceFailure)
        let profiles = try await store.profiles()
        let unchanged = try XCTUnwrap(profiles.first)
        XCTAssertEqual(unchanged.m3uStatus.state, .refreshing)
        XCTAssertEqual(unchanged.m3uStatus.attemptID, attemptID)
        XCTAssertNil(unchanged.m3uStatus.errorSummary)
        XCTAssertEqual(unchanged.updatedAt, Helpers.date(40))
    }

    func testOldAttemptFailureForSameSourceReturnsFalseWithoutAttemptingStatusSave() async throws {
        let container = try VPlayerModelContainer.make(inMemory: true)
        let store = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let source = SourceURLIdentity(url: profile.m3uURL)
        let oldContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000924")!
        )
        let currentContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000925")!
        )
        let beganOldAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: oldContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganOldAttempt)
        let beganCurrentAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: currentContext,
            at: Helpers.date(30)
        )
        XCTAssertTrue(beganCurrentAttempt)
        let phaseRecorder = SavePhaseRecorder(failingAt: .status)
        let failingStore = SwiftDataLibraryStore(modelContainer: container) { phase in
            try phaseRecorder.record(phase)
        }

        let persistedOldFailure = try await failingStore.recordRefreshFailure(
            profileID: profile.id,
            resource: .playlist,
            context: oldContext,
            summary: "obsolete",
            at: Helpers.date(40)
        )

        XCTAssertFalse(persistedOldFailure)
        XCTAssertEqual(phaseRecorder.recorded, [])
        let profiles = try await failingStore.profiles()
        let unchanged = try XCTUnwrap(profiles.first)
        XCTAssertEqual(unchanged.m3uStatus.state, .refreshing)
        XCTAssertEqual(unchanged.m3uStatus.attemptID, currentContext.attemptID)
        XCTAssertNil(unchanged.m3uStatus.errorSummary)
        XCTAssertEqual(unchanged.updatedAt, Helpers.date(30))
    }

    func testOldPlaylistAttemptCannotCommitAfterNewAttemptBeginsForSameSource() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let source = SourceURLIdentity(url: profile.m3uURL)
        let oldContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000926")!
        )
        let currentContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000927")!
        )
        let beganOldAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: oldContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganOldAttempt)
        let beganCurrentAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: currentContext,
            at: Helpers.date(30)
        )
        XCTAssertTrue(beganCurrentAttempt)
        let current = Helpers.channel(profileID: profile.id, name: "Current", path: "current")
        try await store.commitPlaylistRefresh(
            profileID: profile.id,
            channels: [current],
            fetchedAt: Helpers.date(40),
            context: currentContext
        )
        let currentPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let currentInventory = try Helpers.snapshotInventory(container)

        let error = await XCTAssertThrowsErrorAsync {
            try await store.commitPlaylistRefresh(
                profileID: profile.id,
                channels: [Helpers.channel(profileID: profile.id, name: "Obsolete", path: "obsolete")],
                fetchedAt: Helpers.date(50),
                context: oldContext
            )
        }

        XCTAssertEqual(error as? LibraryRepositoryError, .sourceConfigurationChanged)
        XCTAssertEqual(
            try Helpers.snapshotPointers(container, profileID: profile.id).playlist,
            currentPointers.playlist
        )
        let activeChannels = try await store.channels(profileID: profile.id)
        XCTAssertEqual(activeChannels, [current])
        let profiles = try await store.profiles()
        let unchanged = try XCTUnwrap(profiles.first)
        XCTAssertEqual(unchanged.m3uStatus.state, .succeeded)
        XCTAssertEqual(unchanged.m3uStatus.attemptID, currentContext.attemptID)
        XCTAssertEqual(unchanged.m3uStatus.lastSuccessAt, Helpers.date(40))
        XCTAssertEqual(unchanged.updatedAt, Helpers.date(40))
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: currentInventory)
    }

    func testOldEPGAttemptCannotCommitAfterNewAttemptBeginsForSameSource() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let source = SourceURLIdentity(url: profile.epgURL)
        let oldContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000928")!
        )
        let currentContext = RefreshSourceContext(
            source: source,
            attemptID: UUID(uuidString: "00000000-0000-0000-0000-000000000929")!
        )
        let beganOldAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: oldContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganOldAttempt)
        let beganCurrentAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: currentContext,
            at: Helpers.date(30)
        )
        XCTAssertTrue(beganCurrentAttempt)
        let currentURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "current", title: "Current"))
        let obsoleteURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "obsolete", title: "Obsolete"))
        defer {
            try? FileManager.default.removeItem(at: currentURL)
            try? FileManager.default.removeItem(at: obsoleteURL)
        }
        _ = try await store.commitEPGRefresh(
            profileID: profile.id,
            fileURL: currentURL,
            fetchedAt: Helpers.date(40),
            context: currentContext
        )
        let currentPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let currentInventory = try Helpers.snapshotInventory(container)

        let error = await XCTAssertThrowsErrorAsync {
            _ = try await store.commitEPGRefresh(
                profileID: profile.id,
                fileURL: obsoleteURL,
                fetchedAt: Helpers.date(50),
                context: oldContext
            )
        }

        XCTAssertEqual(error as? LibraryRepositoryError, .sourceConfigurationChanged)
        XCTAssertEqual(
            try Helpers.snapshotPointers(container, profileID: profile.id).epg,
            currentPointers.epg
        )
        let activeChannels = try await store.epgChannels(profileID: profile.id)
        XCTAssertEqual(activeChannels.map(\.id), ["current"])
        let programmes = try await store.programmes(
            profileID: profile.id,
            xmltvChannelID: "current",
            overlapping: Helpers.date(0)..<Helpers.date(2_000_000_000)
        )
        XCTAssertEqual(programmes.map(\.title), ["Current"])
        let profiles = try await store.profiles()
        let unchanged = try XCTUnwrap(profiles.first)
        XCTAssertEqual(unchanged.epgStatus.state, .succeeded)
        XCTAssertEqual(unchanged.epgStatus.attemptID, currentContext.attemptID)
        XCTAssertEqual(unchanged.epgStatus.lastSuccessAt, Helpers.date(40))
        XCTAssertEqual(unchanged.updatedAt, Helpers.date(40))
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: currentInventory)
    }

    func testOldSourcePlaylistCommitCleansStagingAndPreservesCurrentPointerAndStatus() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let attemptID = UUID(uuidString: "00000000-0000-0000-0000-000000000931")!
        let staleContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.m3uURL),
            attemptID: attemptID
        )
        let beganStaleAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: staleContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganStaleAttempt)
        let replacementURL = URL(string: "https://playlist.example/current.m3u")!
        try await store.updateProfile(
            id: profile.id,
            input: try Helpers.editedInput(profile, m3uURL: replacementURL),
            now: Helpers.date(30)
        )
        let currentContext = RefreshSourceContext(
            source: SourceURLIdentity(url: replacementURL),
            attemptID: attemptID
        )
        let beganCurrentAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: currentContext,
            at: Helpers.date(40)
        )
        XCTAssertTrue(beganCurrentAttempt)
        let current = Helpers.channel(profileID: profile.id, name: "Current", path: "current")
        try await store.commitPlaylistRefresh(
            profileID: profile.id,
            channels: [current],
            fetchedAt: Helpers.date(40),
            context: currentContext
        )
        let currentPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let currentInventory = try Helpers.snapshotInventory(container)

        let error = await XCTAssertThrowsErrorAsync {
            try await store.commitPlaylistRefresh(
                profileID: profile.id,
                channels: [Helpers.channel(profileID: profile.id, name: "Stale", path: "stale")],
                fetchedAt: Helpers.date(50),
                context: staleContext
            )
        }

        XCTAssertEqual(error as? LibraryRepositoryError, .sourceConfigurationChanged)
        XCTAssertEqual(try Helpers.snapshotPointers(container, profileID: profile.id).playlist, currentPointers.playlist)
        let activeChannels = try await store.channels(profileID: profile.id)
        XCTAssertEqual(activeChannels, [current])
        let afterProfiles = try await store.profiles()
        let after = try XCTUnwrap(afterProfiles.first)
        XCTAssertEqual(after.m3uStatus.state, .succeeded)
        XCTAssertEqual(after.m3uStatus.attemptID, currentContext.attemptID)
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: currentInventory)
    }

    func testOldSourceEPGCommitCleansStagingAndPreservesCurrentPointerAndStatus() async throws {
        let (container, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let attemptID = UUID(uuidString: "00000000-0000-0000-0000-000000000941")!
        let staleContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.epgURL),
            attemptID: attemptID
        )
        let beganStaleAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: staleContext,
            at: Helpers.date(20)
        )
        XCTAssertTrue(beganStaleAttempt)
        let replacementURL = URL(string: "https://epg.example/current.xml")!
        try await store.updateProfile(
            id: profile.id,
            input: try Helpers.editedInput(profile, epgURL: replacementURL),
            now: Helpers.date(30)
        )
        let currentContext = RefreshSourceContext(
            source: SourceURLIdentity(url: replacementURL),
            attemptID: attemptID
        )
        let beganCurrentAttempt = try await store.beginRefresh(
            profileID: profile.id,
            resource: .epg,
            context: currentContext,
            at: Helpers.date(40)
        )
        XCTAssertTrue(beganCurrentAttempt)
        let currentURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "current", title: "Current"))
        let staleURL = try Helpers.temporaryXML(Helpers.singleProgrammeXMLTV(channelID: "stale", title: "Stale"))
        defer {
            try? FileManager.default.removeItem(at: currentURL)
            try? FileManager.default.removeItem(at: staleURL)
        }
        _ = try await store.commitEPGRefresh(
            profileID: profile.id,
            fileURL: currentURL,
            fetchedAt: Helpers.date(40),
            context: currentContext
        )
        let currentPointers = try Helpers.snapshotPointers(container, profileID: profile.id)
        let currentInventory = try Helpers.snapshotInventory(container)

        let error = await XCTAssertThrowsErrorAsync {
            _ = try await store.commitEPGRefresh(
                profileID: profile.id,
                fileURL: staleURL,
                fetchedAt: Helpers.date(50),
                context: staleContext
            )
        }

        XCTAssertEqual(error as? LibraryRepositoryError, .sourceConfigurationChanged)
        XCTAssertEqual(try Helpers.snapshotPointers(container, profileID: profile.id).epg, currentPointers.epg)
        let activeChannels = try await store.epgChannels(profileID: profile.id)
        XCTAssertEqual(activeChannels.map(\.id), ["current"])
        let afterProfiles = try await store.profiles()
        let after = try XCTUnwrap(afterProfiles.first)
        XCTAssertEqual(after.epgStatus.state, .succeeded)
        XCTAssertEqual(after.epgStatus.attemptID, currentContext.attemptID)
        Helpers.assertInventory(try Helpers.snapshotInventory(container), equals: currentInventory)
    }

    func testRefreshAttemptIdentityPersistsThroughTerminalStatusAndAtomicSnapshotSuccess() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Home"), now: Helpers.date(10))
        let failedAttemptID = UUID(uuidString: "00000000-0000-0000-0000-000000000901")!
        let successfulAttemptID = UUID(uuidString: "00000000-0000-0000-0000-000000000902")!

        try await store.recordAttempt(
            profileID: profile.id,
            resource: .playlist,
            at: Helpers.date(20),
            attemptID: failedAttemptID
        )
        try await store.recordFailure(
            profileID: profile.id,
            resource: .playlist,
            summary: "failed",
            at: Helpers.date(20),
            attemptID: failedAttemptID
        )
        var profiles = try await store.profiles()
        var updated = try XCTUnwrap(profiles.first)
        XCTAssertEqual(updated.m3uStatus.state, .failed)
        XCTAssertEqual(updated.m3uStatus.attemptID, failedAttemptID)
        XCTAssertNil(updated.epgStatus.attemptID)

        try await store.recordAttempt(
            profileID: profile.id,
            resource: .playlist,
            at: Helpers.date(30),
            attemptID: successfulAttemptID
        )
        try await store.commitPlaylistRefresh(
            profileID: profile.id,
            channels: [Helpers.channel(profileID: profile.id, name: "Current", path: "current")],
            fetchedAt: Helpers.date(30),
            context: RefreshSourceContext(
                source: SourceURLIdentity(url: profile.m3uURL),
                attemptID: successfulAttemptID
            )
        )
        profiles = try await store.profiles()
        updated = try XCTUnwrap(profiles.first)
        XCTAssertEqual(updated.m3uStatus.state, .succeeded)
        XCTAssertEqual(updated.m3uStatus.attemptID, successfulAttemptID)
    }

    func testFailureCountIncrementsAndResetsOnSuccessAndURLRetarget() async throws {
        let (_, store) = try Helpers.makeStore()
        let profile = try await store.createProfile(Helpers.input(name: "Retry"), now: Helpers.date(10))
        let playlistSource = SourceURLIdentity(url: profile.m3uURL)

        let firstAttempt = RefreshSourceContext(source: playlistSource, attemptID: UUID())
        let beganFirst = try await store.beginRefresh(
            profileID: profile.id, resource: .playlist, context: firstAttempt, at: Helpers.date(20)
        )
        XCTAssertTrue(beganFirst)
        let recordedFirst = try await store.recordRefreshFailure(
            profileID: profile.id, resource: .playlist, context: firstAttempt, summary: "err 1", at: Helpers.date(21)
        )
        XCTAssertTrue(recordedFirst)
        var profiles = try await store.profiles()
        var current = try XCTUnwrap(profiles.first)
        XCTAssertEqual(current.m3uStatus.consecutiveFailureCount, 1)

        let secondAttempt = RefreshSourceContext(source: playlistSource, attemptID: UUID())
        let beganSecond = try await store.beginRefresh(
            profileID: profile.id, resource: .playlist, context: secondAttempt, at: Helpers.date(30)
        )
        XCTAssertTrue(beganSecond)
        let recordedSecond = try await store.recordRefreshFailure(
            profileID: profile.id, resource: .playlist, context: secondAttempt, summary: "err 2", at: Helpers.date(31)
        )
        XCTAssertTrue(recordedSecond)
        profiles = try await store.profiles()
        current = try XCTUnwrap(profiles.first)
        XCTAssertEqual(current.m3uStatus.consecutiveFailureCount, 2)

        try await store.recordSuccess(
            profileID: profile.id, resource: .playlist, at: Helpers.date(40), attemptID: secondAttempt.attemptID
        )
        profiles = try await store.profiles()
        current = try XCTUnwrap(profiles.first)
        XCTAssertEqual(current.m3uStatus.consecutiveFailureCount, 0)

        try await store.recordFailure(
            profileID: profile.id, resource: .epg, summary: "epg err", at: Helpers.date(50)
        )
        profiles = try await store.profiles()
        current = try XCTUnwrap(profiles.first)
        XCTAssertEqual(current.epgStatus.consecutiveFailureCount, 1)

        try await store.updateProfile(
            id: profile.id,
            input: try Helpers.editedInput(current, epgURL: URL(string: "https://epg.example/new.xml")!),
            now: Helpers.date(60)
        )
        profiles = try await store.profiles()
        current = try XCTUnwrap(profiles.first)
        XCTAssertEqual(current.epgStatus.consecutiveFailureCount, 0)
    }
}
