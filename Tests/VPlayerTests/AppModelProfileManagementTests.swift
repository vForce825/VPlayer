// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import Observation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class AppModelProfileManagementTests: XCTestCase, AppModelTestHelpers {
    func testCreateRetryIdentityUpdatesCommittedProfileWhenInputChanges() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )

        let attemptID = UUID()
        await repository.setReadFailure(true)
        let firstCreateSucceeded = await model.create(input: input, attemptID: attemptID)
        XCTAssertTrue(model.alertMessage?.contains("InjectedError") == true)
        XCTAssertTrue(model.alertMessage?.contains("read") == true)
        let changedInput = SourceProfileInput(
            name: "Changed while retrying",
            m3uURLString: "https://example.test/changed.m3u",
            epgURLString: input.epgURLString,
            m3uRefreshInterval: .hourly,
            epgRefreshInterval: .daily
        )
        let retryCreateSucceeded = await model.create(input: changedInput, attemptID: attemptID)
        XCTAssertFalse(firstCreateSucceeded)
        XCTAssertFalse(retryCreateSucceeded)
        var snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileCreateCount, 1)
        XCTAssertEqual(snapshot.profileUpdateCount, 1)
        XCTAssertEqual(snapshot.profiles.map(\.name), ["Changed while retrying"])
        XCTAssertEqual(model.profiles.map(\.name), ["Changed while retrying"])
        XCTAssertEqual(model.alertTitle, "操作失败")

        await repository.setReadFailure(false)
        let reconciledCreateSucceeded = await model.create(input: changedInput, attemptID: attemptID)
        XCTAssertTrue(reconciledCreateSucceeded)
        snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileCreateCount, 1)
        XCTAssertEqual(snapshot.profileUpdateCount, 2)
    }

    func testCreatedProfileFetchesBothResourcesWithoutWaitingForTheScheduler() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let probe = RefreshCallProbe()
        let model = AppModel(
            repository: RepositorySpy(profiles: []),
            refresh: { profileID, resources, trigger in
                await probe.record(profileID: profileID, resources: resources, trigger: trigger)
                return resources.map { RefreshOutcome(resource: $0, succeeded: true, message: nil) }
            },
            now: { now }
        )
        // 仅手动 is never due, so without the fetch that saving starts the
        // playlist would stay empty until the user pressed 立即刷新 twice.
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )

        let created = await model.create(input: input, attemptID: UUID())
        XCTAssertTrue(created)
        let createdID = try XCTUnwrap(model.profiles.first?.id)

        await probe.waitForCalls(count: 1)
        let calls = await probe.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.resources, [.playlist, .epg])
        XCTAssertTrue(calls.allSatisfy { $0.profileID == createdID })
    }

    func testEditedProfileRefetchesOnlyTheResourceWhoseAddressChanged() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let probe = RefreshCallProbe()
        let model = AppModel(
            repository: RepositorySpy(profiles: [profile], activeProfileID: profile.id),
            refresh: { profileID, resources, trigger in
                await probe.record(profileID: profileID, resources: resources, trigger: trigger)
                return resources.map { RefreshOutcome(resource: $0, succeeded: true, message: nil) }
            },
            now: { now }
        )
        func input(epgURLString: String) -> SourceProfileInput {
            SourceProfileInput(
                name: "Renamed",
                m3uURLString: profile.m3uURL.absoluteString,
                epgURLString: epgURLString,
                m3uRefreshInterval: .daily,
                epgRefreshInterval: .daily
            )
        }

        await model.reload()
        // Renaming and rescheduling leave the imported content valid; a new EPG
        // address does not, and its stored success timestamp would otherwise
        // keep the scheduler quiet for a whole day.
        let renamed = await model.update(
            profileID: profile.id,
            input: input(epgURLString: profile.epgURL.absoluteString)
        )
        XCTAssertTrue(renamed)
        let retargeted = await model.update(
            profileID: profile.id,
            input: input(epgURLString: "https://example.test/another-epg.xml")
        )
        XCTAssertTrue(retargeted)

        await probe.waitForCalls(count: 1)
        let calls = await probe.calls
        XCTAssertEqual(calls.map(\.resources), [[.epg]])
        XCTAssertEqual(calls.first?.profileID, profile.id)
    }

    func testPlaylistURLEditReloadsWithoutOldChannelsBeforeAutomaticRefreshCompletes() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let container = try VPlayerModelContainer.make(inMemory: true)
        let repository = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await repository.createProfile(
            try SourceProfileInput(
                name: "Source",
                m3uURLString: "https://playlist.example/original.m3u",
                epgURLString: "https://epg.example/original.xml",
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated(),
            now: now
        )
        let oldChannel = makeChannel(
            profileID: profile.id,
            url: "https://stream.example/old",
            tvgID: nil,
            order: 0
        )
        try await repository.installPlaylist(
            profileID: profile.id,
            channels: [oldChannel],
            fetchedAt: now
        )
        let automaticRefreshGate = AppModelAsyncGate()
        await automaticRefreshGate.arm()
        let model = AppModel(
            repository: repository,
            refresh: { _, resources, _ in
                await automaticRefreshGate.suspendIfArmed()
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: true, message: nil)
                }
            },
            now: { now }
        )

        let initialReloaded = await model.reload()
        XCTAssertTrue(initialReloaded)
        XCTAssertEqual(model.channels, [oldChannel])

        let updated = await model.update(
            profileID: profile.id,
            input: SourceProfileInput(
                name: "Source",
                m3uURLString: "https://playlist.example/replacement.m3u",
                epgURLString: profile.epgURL.absoluteString,
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            )
        )
        XCTAssertTrue(updated)
        await automaticRefreshGate.waitUntilSuspended()

        XCTAssertEqual(model.channels, [])
        let storedChannels = try await repository.channels(profileID: profile.id)
        XCTAssertEqual(storedChannels, [])

        await automaticRefreshGate.release()
        _ = await model.waitForLibraryReloadsToSettle()
    }

    func testCommittedPlaylistRetargetReadFailureInvalidatesOnlyPlaylistAndStartsAutomaticRefresh() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: now.addingTimeInterval(-300),
            lastSuccessAt: now.addingTimeInterval(-240),
            state: .succeeded,
            attemptID: UUID()
        )
        profile.epgStatus = ResourceRefreshStatus(
            lastAttemptAt: now.addingTimeInterval(-180),
            lastSuccessAt: now.addingTimeInterval(-120),
            state: .failed,
            errorSummary: "old EPG failure",
            attemptID: UUID()
        )
        let automaticChannel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/automatic",
            tvgID: "automatic",
            order: 0
        )
        let manualChannel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/manual",
            tvgID: "unmatched",
            order: 1
        )
        let epgChannels = [
            EPGChannel(id: "automatic", displayNames: ["Automatic"], iconURL: nil),
            EPGChannel(id: "manual", displayNames: ["Manual"], iconURL: nil),
        ]
        let programme = Programme(
            id: "stale-programme",
            xmltvChannelID: "manual",
            start: now.addingTimeInterval(-600),
            stop: now.addingTimeInterval(-60),
            title: "Stale programme",
            subtitle: nil,
            summary: nil,
            categories: []
        )
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: [automaticChannel, manualChannel]],
            epgChannels: [profile.id: epgChannels],
            programmes: [profile.id: [programme]],
            manualMappings: [profile.id: [manualChannel.id: "manual"]]
        )
        let refreshProbe = RefreshCallProbe()
        let refreshGate = AppModelAsyncGate()
        await refreshGate.arm()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await refreshProbe.record(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
                await refreshGate.suspendIfArmed()
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "test cleanup")
                }
            },
            now: { now }
        )

        let initiallyReloaded = await model.reload()
        XCTAssertTrue(initiallyReloaded)
        model.select(channel: manualChannel)
        XCTAssertEqual(model.staleEPGCoverageEnd, programme.stop)
        XCTAssertEqual(model.manualEPGChannelID(for: manualChannel), "manual")
        await repository.setReadFailure(true)

        let replacementURL = URL(string: "https://example.test/replacement.m3u")!
        let updated = await model.update(
            profileID: profile.id,
            input: SourceProfileInput(
                name: "Renamed",
                m3uURLString: replacementURL.absoluteString,
                epgURLString: profile.epgURL.absoluteString,
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            )
        )

        XCTAssertFalse(updated)
        let stored = await repository.snapshot()
        XCTAssertEqual(stored.profiles.first?.m3uURL, replacementURL)
        XCTAssertEqual(model.activeProfile?.m3uURL, replacementURL)
        XCTAssertEqual(model.channels, [])
        XCTAssertNil(model.matchedEPGChannelID(for: automaticChannel))
        XCTAssertNil(model.manualEPGChannelID(for: manualChannel))
        XCTAssertEqual(model.programmesByChannelID, [:])
        XCTAssertNil(model.presentedPlaybackRequest)
        XCTAssertEqual(model.epgChannels, epgChannels)
        XCTAssertEqual(model.epgProgrammeCount, 1)
        XCTAssertEqual(model.staleEPGCoverageEnd, programme.stop)
        XCTAssertEqual(model.activeProfile?.epgStatus, profile.epgStatus)
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .refreshing)
        XCTAssertEqual(model.activeProfile?.m3uStatus.lastAttemptAt, now)
        XCTAssertNil(model.activeProfile?.m3uStatus.lastSuccessAt)
        XCTAssertNil(model.activeProfile?.m3uStatus.errorSummary)
        XCTAssertNil(model.activeProfile?.m3uStatus.attemptID)

        let refreshStarted = await boundedEventually {
            await refreshProbe.calls.count == 1
        }
        XCTAssertTrue(refreshStarted)
        let refreshSuspended = await boundedEventually {
            await refreshGate.snapshotIsSuspended()
        }
        XCTAssertTrue(refreshSuspended)
        let calls = await refreshProbe.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.profileID, profile.id)
        XCTAssertEqual(calls.first?.resources, [.playlist])
        XCTAssertEqual(calls.first?.trigger, .manual)
        await refreshGate.cancel()
    }

    func testCommittedEPGRetargetReloadCancellationInvalidatesOnlyEPGAndStartsAutomaticRefresh() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: now.addingTimeInterval(-300),
            lastSuccessAt: now.addingTimeInterval(-240),
            state: .failed,
            errorSummary: "old playlist failure",
            attemptID: UUID()
        )
        profile.epgStatus = ResourceRefreshStatus(
            lastAttemptAt: now.addingTimeInterval(-180),
            lastSuccessAt: now.addingTimeInterval(-120),
            state: .succeeded,
            attemptID: UUID()
        )
        let automaticChannel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/automatic",
            tvgID: "automatic",
            order: 0
        )
        let manualChannel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/manual",
            tvgID: "unmatched",
            order: 1
        )
        let epgChannels = [
            EPGChannel(id: "automatic", displayNames: ["Automatic"], iconURL: nil),
            EPGChannel(id: "manual", displayNames: ["Manual"], iconURL: nil),
        ]
        let programme = Programme(
            id: "stale-programme",
            xmltvChannelID: "manual",
            start: now.addingTimeInterval(-600),
            stop: now.addingTimeInterval(-60),
            title: "Stale programme",
            subtitle: nil,
            summary: nil,
            categories: []
        )
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: [automaticChannel, manualChannel]],
            epgChannels: [profile.id: epgChannels],
            programmes: [profile.id: [programme]],
            manualMappings: [profile.id: [manualChannel.id: "manual"]]
        )
        let refreshProbe = RefreshCallProbe()
        let refreshGate = AppModelAsyncGate()
        await refreshGate.arm()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await refreshProbe.record(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
                await refreshGate.suspendIfArmed()
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "test cleanup")
                }
            },
            now: { now }
        )

        let initiallyReloaded = await model.reload()
        XCTAssertTrue(initiallyReloaded)
        model.select(channel: manualChannel)
        let playbackRequest = try XCTUnwrap(model.presentedPlaybackRequest)
        XCTAssertEqual(model.staleEPGCoverageEnd, programme.stop)
        await repository.gateNextProfileRead()
        let replacementURL = URL(string: "https://example.test/replacement.xml")!

        let update = Task {
            await model.update(
                profileID: profile.id,
                input: SourceProfileInput(
                    name: "Renamed",
                    m3uURLString: profile.m3uURL.absoluteString,
                    epgURLString: replacementURL.absoluteString,
                    m3uRefreshInterval: .manual,
                    epgRefreshInterval: .manual
                )
            )
        }
        await repository.waitUntilProfileReadIsBlocked()

        let storedWhileBlocked = await repository.snapshot()
        XCTAssertEqual(storedWhileBlocked.profiles.first?.epgURL, replacementURL)
        XCTAssertEqual(model.activeProfile?.epgURL, replacementURL)
        XCTAssertEqual(model.activeProfile?.epgStatus, ResourceRefreshStatus())
        XCTAssertEqual(model.activeProfile?.m3uStatus, profile.m3uStatus)
        XCTAssertEqual(model.channels, [automaticChannel, manualChannel])
        XCTAssertEqual(model.presentedPlaybackRequest, playbackRequest)
        XCTAssertEqual(model.manualEPGChannelID(for: manualChannel), "manual")
        XCTAssertNil(model.matchedEPGChannelID(for: automaticChannel))
        XCTAssertNil(model.matchedEPGChannelID(for: manualChannel))
        XCTAssertEqual(model.epgChannels, [])
        XCTAssertEqual(model.epgProgrammeCount, 0)
        XCTAssertNil(model.staleEPGCoverageEnd)
        XCTAssertEqual(model.programmesByChannelID, [:])

        update.cancel()
        await repository.releaseProfileRead()
        let updateSucceeded = await update.value
        XCTAssertFalse(updateSucceeded)
        let refreshStarted = await boundedEventually {
            await refreshProbe.calls.count == 1
        }
        XCTAssertTrue(refreshStarted)
        let refreshSuspended = await boundedEventually {
            await refreshGate.snapshotIsSuspended()
        }
        XCTAssertTrue(refreshSuspended)
        let calls = await refreshProbe.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.profileID, profile.id)
        XCTAssertEqual(calls.first?.resources, [.epg])
        XCTAssertEqual(calls.first?.trigger, .manual)
        XCTAssertEqual(model.activeProfile?.epgStatus.state, .refreshing)
        XCTAssertNil(model.activeProfile?.epgStatus.lastSuccessAt)
        XCTAssertEqual(model.activeProfile?.m3uStatus, profile.m3uStatus)
        XCTAssertEqual(model.channels, [automaticChannel, manualChannel])
        XCTAssertEqual(model.presentedPlaybackRequest, playbackRequest)
        XCTAssertEqual(model.manualEPGChannelID(for: manualChannel), "manual")
        await refreshGate.cancel()
    }

    func testSupersededUpdateCannotRestoreOlderProfileMetadata() async throws {
        let originalTime = Date(timeIntervalSince1970: 2_000_000_000)
        let olderTime = originalTime.addingTimeInterval(60)
        let newestTime = originalTime.addingTimeInterval(120)
        let clock = AppModelTestClock(olderTime)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Original",
            now: originalTime
        )
        let repository = RepositorySpy(profiles: [profile], activeProfileID: profile.id)
        let refreshBarrier = AppModelRefreshBarrier()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await refreshBarrier.block(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "test cleanup")
                }
            },
            now: { clock.value }
        )
        func input(
            name: String,
            playlistURL: String,
            playlistInterval: RefreshInterval,
            epgInterval: RefreshInterval
        ) -> SourceProfileInput {
            SourceProfileInput(
                name: name,
                m3uURLString: playlistURL,
                epgURLString: profile.epgURL.absoluteString,
                m3uRefreshInterval: playlistInterval,
                epgRefreshInterval: epgInterval
            )
        }

        let initiallyReloaded = await model.reload()
        XCTAssertTrue(initiallyReloaded)
        await repository.gateNextProfileRead()
        let olderURL = URL(string: "https://example.test/older.m3u")!
        let olderUpdate = Task {
            await model.update(
                profileID: profile.id,
                input: input(
                    name: "Older",
                    playlistURL: olderURL.absoluteString,
                    playlistInterval: .hourly,
                    epgInterval: .hourly
                )
            )
        }
        await repository.waitUntilProfileReadIsBlocked()

        clock.value = newestTime
        let newestURL = URL(string: "https://example.test/newest.m3u")!
        let newestUpdated = await model.update(
            profileID: profile.id,
            input: input(
                name: "Newest",
                playlistURL: newestURL.absoluteString,
                playlistInterval: .daily,
                epgInterval: .sixHours
            )
        )
        XCTAssertTrue(newestUpdated)
        let newestRefreshBlocked = await boundedEventually {
            await refreshBarrier.calls.count == 1
        }
        XCTAssertTrue(newestRefreshBlocked)

        await repository.releaseProfileRead()
        let olderUpdated = await olderUpdate.value
        XCTAssertFalse(olderUpdated)
        let olderRefreshBlocked = await boundedEventually {
            await refreshBarrier.calls.count == 2
        }
        XCTAssertTrue(olderRefreshBlocked)

        let storedSnapshot = await repository.snapshot()
        let storedProfile = try XCTUnwrap(storedSnapshot.profiles.first)
        XCTAssertEqual(storedProfile.name, "Newest")
        XCTAssertEqual(storedProfile.m3uURL, newestURL)
        XCTAssertEqual(storedProfile.m3uRefreshInterval, .daily)
        XCTAssertEqual(storedProfile.epgRefreshInterval, .sixHours)
        XCTAssertEqual(storedProfile.updatedAt, newestTime)
        XCTAssertEqual(model.profiles.first?.name, "Newest")
        XCTAssertEqual(model.profiles.first?.m3uURL, newestURL)
        XCTAssertEqual(model.profiles.first?.m3uRefreshInterval, .daily)
        XCTAssertEqual(model.profiles.first?.epgRefreshInterval, .sixHours)
        XCTAssertEqual(model.profiles.first?.updatedAt, newestTime)
        XCTAssertEqual(model.activeProfile?.name, "Newest")
        XCTAssertEqual(model.activeProfile?.m3uURL, newestURL)
        XCTAssertEqual(model.activeProfile?.m3uRefreshInterval, .daily)
        XCTAssertEqual(model.activeProfile?.epgRefreshInterval, .sixHours)
        XCTAssertEqual(model.activeProfile?.updatedAt, newestTime)
        let refreshCalls = await refreshBarrier.calls
        XCTAssertEqual(refreshCalls.count, 2)
        XCTAssertTrue(refreshCalls.allSatisfy { $0.profileID == profile.id })
        XCTAssertTrue(refreshCalls.allSatisfy { $0.resources == [.playlist] })
        XCTAssertTrue(refreshCalls.allSatisfy { $0.trigger == .manual })
        await refreshBarrier.releaseAll()
    }

    func testCancellingCreateAttemptAllowsIntentionalIdenticalCreationFromNewSheet() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )

        let firstAttemptID = UUID()
        await repository.setReadFailure(true)
        _ = await model.create(input: input, attemptID: firstAttemptID)
        model.cancelCreateAttempt(firstAttemptID)
        _ = await model.create(input: input, attemptID: UUID())

        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileCreateCount, 2)
        XCTAssertEqual(snapshot.profiles.count, 2)
        XCTAssertEqual(Set(snapshot.profiles.map(\.name)), ["Created"])
    }

    func testUpdateAndDeleteClearPendingCreateAttemptOwnership() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )
        let attemptID = UUID()

        await repository.setReadFailure(true)
        _ = await model.create(input: input, attemptID: attemptID)
        let firstID = try XCTUnwrap(model.profiles.first?.id)
        _ = await model.update(profileID: firstID, input: input)
        _ = await model.create(input: input, attemptID: attemptID)
        var snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileCreateCount, 2)

        let secondID = try XCTUnwrap(snapshot.profiles.last?.id)
        _ = await model.delete(profileID: secondID)
        _ = await model.create(input: input, attemptID: attemptID)
        snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileCreateCount, 3)
        XCTAssertFalse(snapshot.profiles.contains { $0.id == secondID })
    }

    func testExternalDeletionReconciledByReloadClearsPendingCreateAttempt() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )
        let attemptID = UUID()

        await repository.setReadFailure(true)
        _ = await model.create(input: input, attemptID: attemptID)
        let createdID = try XCTUnwrap(model.profiles.first?.id)
        try await repository.deleteProfile(id: createdID)
        await repository.setReadFailure(false)
        let reloadSucceeded = await model.reload()
        XCTAssertTrue(reloadSucceeded)

        await repository.setReadFailure(true)
        _ = await model.create(input: input, attemptID: attemptID)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileCreateCount, 2)
        XCTAssertEqual(snapshot.profiles.count, 1)
        XCTAssertNotEqual(snapshot.profiles.first?.id, createdID)
    }

    func testCreateDoesNotReportSuccessWhenCreatedProfileDisappearsDuringReload() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )

        await repository.gateNextProfileRead()
        let creation = Task { await model.create(input: input, attemptID: UUID()) }
        await repository.waitUntilProfileReadIsBlocked()
        let blockedSnapshot = await repository.snapshot()
        let createdID = try XCTUnwrap(blockedSnapshot.profiles.first?.id)
        try await repository.deleteProfile(id: createdID)
        await repository.releaseProfileRead()

        let creationSucceeded = await creation.value
        XCTAssertFalse(creationSucceeded)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertEqual(model.alertTitle, "操作失败")
    }

    func testDismissDuringSuspendedCreateCannotInstallPendingAttemptAfterward() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )
        let attemptID = UUID()

        await repository.gateNextCreate()
        let dismissedCreation = Task { await model.create(input: input, attemptID: attemptID) }
        await repository.waitUntilCreateIsBlocked()
        model.cancelCreateAttempt(attemptID)
        await repository.setReadFailure(true)
        await repository.releaseCreate()
        let dismissedCreationSucceeded = await dismissedCreation.value
        XCTAssertFalse(dismissedCreationSucceeded)

        await repository.setReadFailure(false)
        _ = await model.create(input: input, attemptID: attemptID)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileCreateCount, 2)
    }

    func testDeleteProfileCancelsAutomaticRefreshAndClearsManualRefreshState() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let changes = LibraryChangeSignal()
        let refreshGate = AppModelPersistedOutcomeGate()
        let model = AppModel(
            repository: repository,
            refresh: { _, resources, _ in
                await refreshGate.suspend()
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: true, message: nil)
                }
            },
            libraryChanges: changes,
            now: { now }
        )

        await model.reload()
        let created = await model.create(
            input: SourceProfileInput(
                name: "Transient",
                m3uURLString: "https://example.test/list.m3u",
                epgURLString: "https://example.test/epg.xml",
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ),
            attemptID: UUID()
        )
        XCTAssertTrue(created)
        let profileID = try XCTUnwrap(model.profiles.first?.id)
        await refreshGate.waitUntilSuspended()

        let deleted = await model.delete(profileID: profileID)
        XCTAssertTrue(deleted)
        XCTAssertTrue(model.profiles.isEmpty)

        await refreshGate.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertNil(model.activeProfile)
    }
}
