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
final class AppModelRefreshOverlayTests: XCTestCase, AppModelTestHelpers {
    func testManualRefreshDispatchesOnlyRequestedResource() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let probe = RefreshCallProbe()
        let model = AppModel(
            repository: RepositorySpy(profiles: [profile]),
            refresh: { profileID, resources, trigger in
                await probe.record(profileID: profileID, resources: resources, trigger: trigger)
                return resources.map { RefreshOutcome(resource: $0, succeeded: true, message: nil) }
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .epg)

        let calls = await probe.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.profileID, profile.id)
        XCTAssertEqual(calls.first?.resources, [.epg])
        guard case .manual? = calls.first?.trigger else {
            return XCTFail("Expected a manual refresh")
        }
    }

    func testEmptyManualRefreshOutcomeSynthesizesGenericFailureOverlay() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { profileID, _, _ in
                try? await repository.recordAttempt(
                    profileID: profileID,
                    resource: .playlist,
                    at: now
                )
                return []
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        _ = await model.reload()

        let repositorySnapshot = await repository.snapshot()
        XCTAssertEqual(repositorySnapshot.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新未完成，请稍后重试。")
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .failed)
    }

    func testWrongResourceManualRefreshOutcomeSynthesizesRequestedResourceFailureOverlay() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { profileID, _, _ in
                try? await repository.recordAttempt(
                    profileID: profileID,
                    resource: .playlist,
                    at: now
                )
                return [RefreshOutcome(resource: .epg, succeeded: true, message: nil)]
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        _ = await model.reload()

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新未完成，请稍后重试。")
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .never)
    }

    func testOlderManualRefreshFailureCannotOverrideBlockedNewerAttempt() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: now
                )
            },
            now: { now }
        )

        await model.reload()
        let older = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 1)
        let newer = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 2)

        await gate.release(resource: .playlist, ordinal: 1, result: .failure("older failure"))
        await older.value
        _ = await model.reload()

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)

        await gate.release(resource: .playlist, ordinal: 2, result: .success)
        await newer.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)

        try await repository.recordFailure(
            profileID: profile.id,
            resource: .playlist,
            summary: "later terminal truth",
            at: now.addingTimeInterval(60)
        )
        _ = await model.reload()
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "later terminal truth")
    }

    func testCancelledOlderManualRefreshCannotOverrideBlockedNewerAttempt() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: now
                )
            },
            now: { now }
        )

        await model.reload()
        let older = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 1)
        let newer = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 2)

        older.cancel()
        await gate.release(resource: .playlist, ordinal: 1, result: .cancellation)
        await older.value
        _ = await model.reload()

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)

        await gate.release(resource: .playlist, ordinal: 2, result: .success)
        await newer.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
    }

    func testOlderEmptyAndWrongResourceResultsCannotOverrideNewerAttempts() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: now
                )
            },
            now: { now }
        )

        await model.reload()
        for (resource, staleResult) in [
            (RefreshResource.playlist, AppModelConcurrentRefreshGate.Result.empty),
            (RefreshResource.epg, AppModelConcurrentRefreshGate.Result.wrongResource),
        ] {
            let older = Task { await model.refresh(profileID: profile.id, resource: resource) }
            await gate.waitUntilStarted(resource: resource, ordinal: 1)
            let newer = Task { await model.refresh(profileID: profile.id, resource: resource) }
            await gate.waitUntilStarted(resource: resource, ordinal: 2)

            await gate.release(resource: resource, ordinal: 1, result: staleResult)
            await older.value
            _ = await model.reload()

            let state = resource == .playlist
                ? model.profiles.first?.m3uStatus.state
                : model.profiles.first?.epgStatus.state
            XCTAssertEqual(state, .refreshing)

            await gate.release(resource: resource, ordinal: 2, result: .success)
            await newer.value
        }
    }

    func testProfileDisappearanceRevokesSuspendedManualRefreshAttempt() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: now
                )
            },
            now: { now }
        )

        await model.reload()
        let suspended = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 1)
        try await repository.deleteProfile(id: profile.id)
        _ = await model.reload()

        var reappeared = profile
        reappeared.m3uStatus = ResourceRefreshStatus(lastAttemptAt: now, state: .refreshing)
        await repository.replaceProfiles([reappeared], activeProfileID: profile.id)
        _ = await model.reload()

        await gate.release(resource: .playlist, ordinal: 1, result: .failure("revoked failure"))
        await suspended.value

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)
    }

    func testManualRefreshAttemptGenerationsAreIndependentAcrossResources() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: now
                )
            },
            now: { now }
        )

        await model.reload()
        let oldPlaylist = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 1)
        let epg = Task { await model.refresh(profileID: profile.id, resource: .epg) }
        await gate.waitUntilStarted(resource: .epg, ordinal: 1)
        let newPlaylist = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 2)

        await gate.release(resource: .epg, ordinal: 1, result: .failure("epg failure"))
        await epg.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .failed)

        await gate.release(resource: .playlist, ordinal: 1, result: .failure("old playlist failure"))
        await oldPlaylist.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .failed)

        await gate.release(resource: .playlist, ordinal: 2, result: .success)
        await newPlaylist.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .failed)
    }

    func testReloadCapturedBeforeSameResourceAttemptPreservesActiveRefreshingMetadata() async {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let oldAttemptAt = startedAt.addingTimeInterval(-300)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: startedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: oldAttemptAt,
            state: .failed,
            errorSummary: "old playlist failure"
        )
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/live",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [channel]]
        )
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: startedAt
                )
            },
            now: { startedAt }
        )

        await model.reload()
        await repository.gateNextChannelRead()
        let staleReload = Task { await model.reload() }
        await repository.waitUntilChannelReadIsBlocked()
        let refresh = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 1)

        await repository.releaseChannelRead()
        let staleReloadSucceeded = await staleReload.value

        XCTAssertTrue(staleReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertEqual(model.activeProfile?.m3uStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .refreshing)

        await gate.release(resource: .playlist, ordinal: 1, result: .success)
        await refresh.value
    }

    func testReloadPreservesCrossResourceAttemptWhileAcceptingOtherResourceSnapshot() async throws {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let playlistSuccessAt = startedAt.addingTimeInterval(-60)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: startedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: startedAt.addingTimeInterval(-600),
            state: .failed,
            errorSummary: "old playlist failure"
        )
        profile.epgStatus = ResourceRefreshStatus(
            lastAttemptAt: startedAt.addingTimeInterval(-300),
            state: .failed,
            errorSummary: "old epg failure"
        )
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/live",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [channel]]
        )
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: startedAt
                )
            },
            now: { startedAt }
        )

        await model.reload()
        try await repository.recordSuccess(
            profileID: profile.id,
            resource: .playlist,
            at: playlistSuccessAt
        )
        await repository.gateNextChannelRead()
        let capturedReload = Task { await model.reload() }
        await repository.waitUntilChannelReadIsBlocked()
        let epgRefresh = Task { await model.refresh(profileID: profile.id, resource: .epg) }
        await gate.waitUntilStarted(resource: .epg, ordinal: 1)

        await repository.releaseChannelRead()
        let capturedReloadSucceeded = await capturedReload.value

        XCTAssertTrue(capturedReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastSuccessAt, playlistSuccessAt)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertEqual(model.profiles.first?.epgStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.epgStatus.errorSummary)

        await gate.release(resource: .epg, ordinal: 1, result: .success)
        await epgRefresh.value
    }

    func testReloadStartedBeforeCancellationOverlayCannotClearOrOverwriteIt() async throws {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: startedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: startedAt.addingTimeInterval(-300),
            state: .failed,
            errorSummary: "stale terminal failure"
        )
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/live",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [channel]]
        )
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: startedAt
                )
            },
            now: { startedAt }
        )

        await model.reload()
        await repository.gateNextChannelRead()
        let staleReload = Task { await model.reload() }
        await repository.waitUntilChannelReadIsBlocked()
        let cancelledRefresh = Task {
            await model.refresh(profileID: profile.id, resource: .playlist)
        }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 1)
        cancelledRefresh.cancel()
        await gate.release(resource: .playlist, ordinal: 1, result: .cancellation)
        await cancelledRefresh.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新已取消。")

        await repository.releaseChannelRead()
        let staleReloadSucceeded = await staleReload.value

        XCTAssertTrue(staleReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新已取消。")
        XCTAssertEqual(model.activeProfile?.m3uStatus.errorSummary, "刷新已取消。")

        try await repository.recordFailure(
            profileID: profile.id,
            resource: .playlist,
            summary: "persisted terminal truth",
            at: startedAt.addingTimeInterval(60)
        )
        _ = await model.reload()

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "persisted terminal truth")
        XCTAssertEqual(model.activeProfile?.m3uStatus.errorSummary, "persisted terminal truth")
    }

    func testManualRefreshKeepsReturnedFailureTerminalWhenFailurePersistenceFails() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(
            profiles: [profile],
            failsRecordFailure: true
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { now }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await coordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)

        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertNotNil(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .failed)

        let laterReloadSucceeded = await model.reload()
        XCTAssertTrue(laterReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertNotNil(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .failed)
    }

    func testRealCoordinatorFailureOverlaySurvivesOldTerminalRepositoryTruth() async {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let priorAt = startedAt.addingTimeInterval(-600)
        let scenarios: [(name: String, status: ResourceRefreshStatus)] = [
            (
                "succeeded",
                ResourceRefreshStatus(
                    lastAttemptAt: priorAt,
                    lastSuccessAt: priorAt,
                    state: .succeeded
                )
            ),
            (
                "failed",
                ResourceRefreshStatus(
                    lastAttemptAt: priorAt,
                    state: .failed,
                    errorSummary: "prior terminal failure"
                )
            )
        ]

        for scenario in scenarios {
            let clock = AppModelTestClock(startedAt)
            var profile = makeProfile(
                id: "00000000-0000-0000-0000-000000000001",
                name: "Source",
                now: startedAt
            )
            profile.m3uStatus = scenario.status
            let repository = RepositorySpy(
                profiles: [profile],
                failsRecordAttempt: true,
                failsRecordFailure: true
            )
            let coordinator = RefreshCoordinator(
                repository: repository,
                downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
                now: { clock.value }
            )
            let model = AppModel(
                repository: repository,
                refresh: { profileID, resources, trigger in
                    await coordinator.refresh(
                        profileID: profileID,
                        resources: resources,
                        trigger: trigger
                    )
                },
                now: { clock.value }
            )

            await model.reload()
            await model.refresh(profileID: profile.id, resource: .playlist)
            let currentFailure = model.profiles.first?.m3uStatus.errorSummary

            let snapshot = await repository.snapshot()
            XCTAssertEqual(snapshot.profiles.first?.m3uStatus, scenario.status, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed, scenario.name)
            XCTAssertNotNil(currentFailure, scenario.name)
            XCTAssertNotEqual(currentFailure, scenario.status.errorSummary, scenario.name)

            clock.value = startedAt.addingTimeInterval(3_600)
            let firstLaterReloadSucceeded = await model.reload()
            let secondLaterReloadSucceeded = await model.reload()
            XCTAssertTrue(firstLaterReloadSucceeded, scenario.name)
            XCTAssertTrue(secondLaterReloadSucceeded, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, currentFailure, scenario.name)
            XCTAssertEqual(model.activeProfile?.m3uStatus.lastAttemptAt, startedAt, scenario.name)
        }
    }

    func testNewerPlaylistLifecycleSuccessAutomaticallySupersedesFaultedManualOverlay() async throws {
        let firstStartedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let secondStartedAt = firstStartedAt.addingTimeInterval(60)
        let persistedAttemptID = UUID()
        let clock = AppModelTestClock(firstStartedAt)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: firstStartedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: firstStartedAt,
            state: .failed,
            errorSummary: "persisted P",
            attemptID: persistedAttemptID
        )
        let oldChannel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/old",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [oldChannel]],
            failsRecordAttempt: true,
            failsRecordFailure: true
        )
        let changes = LibraryChangeSignal()
        let presentationGate = AppModelAsyncGate()
        let firstCoordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { clock.value }
        )
        let secondDownloader = AppModelRefreshDownloader(
            payload: Data("""
            #EXTM3U
            #EXTINF:-1,New lifecycle
            https://example.test/new-lifecycle
            """.utf8),
            gatesCompletion: true
        )
        let secondCoordinator = RefreshCoordinator(
            repository: repository,
            downloader: secondDownloader,
            now: { clock.value },
            onPersistedOutcome: { _, _ in
                await MainActor.run { changes.notify() }
            }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await firstCoordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            libraryChanges: changes,
            beforeLibraryPresentationApply: { await presentationGate.suspendIfArmed() },
            now: { clock.value }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        let firstAttemptID = try XCTUnwrap(model.profiles.first?.m3uStatus.attemptID)
        let firstFailure = try XCTUnwrap(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertNotEqual(firstAttemptID, persistedAttemptID)
        XCTAssertNotEqual(firstFailure, "persisted P")
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, firstStartedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        var snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus, profile.m3uStatus)

        let oldTruthReloaded = await model.reload()
        XCTAssertTrue(oldTruthReloaded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.attemptID, firstAttemptID)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, firstFailure)

        await repository.setRefreshPersistenceFaults(
            recordAttempt: false,
            recordFailure: false
        )
        clock.value = secondStartedAt
        let secondRefresh = Task {
            await secondCoordinator.refresh(
                profileID: profile.id,
                resources: [.playlist],
                trigger: .foreground
            )
        }
        await secondDownloader.waitUntilStarted()
        snapshot = await repository.snapshot()
        let secondAttemptID = try XCTUnwrap(snapshot.profiles.first?.m3uStatus.attemptID)
        XCTAssertNotEqual(secondAttemptID, firstAttemptID)
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus.lastAttemptAt, secondStartedAt)
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus.state, .refreshing)

        await presentationGate.arm()
        let automaticReload = expectation(description: "newer playlist truth is applied automatically")
        withObservationTracking {
            _ = model.profiles.first?.m3uStatus
        } onChange: {
            automaticReload.fulfill()
        }
        await secondDownloader.releaseCompletion()
        let secondOutcomes = await secondRefresh.value
        await presentationGate.waitUntilSuspended()
        XCTAssertEqual(model.profiles.first?.m3uStatus.attemptID, firstAttemptID)
        await presentationGate.release()
        await fulfillment(of: [automaticReload], timeout: 2)

        XCTAssertEqual(secondOutcomes.first?.attemptID, secondAttemptID)
        XCTAssertEqual(secondOutcomes.first?.succeeded, true)
        XCTAssertEqual(model.profiles.first?.m3uStatus.attemptID, secondAttemptID)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, secondStartedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastSuccessAt, secondStartedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertEqual(model.activeProfile?.m3uStatus, model.profiles.first?.m3uStatus)
        XCTAssertEqual(
            model.channels.map(\.streamURL),
            [URL(string: "https://example.test/new-lifecycle")!]
        )
        snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus, model.profiles.first?.m3uStatus)
        XCTAssertEqual(snapshot.playlistInstallCount, 1)
        XCTAssertEqual(
            snapshot.events.filter { $0 == .success(profile.id, .playlist) }.count,
            1
        )

        let explicitReloaded = await model.reload()
        XCTAssertTrue(explicitReloaded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.attemptID, secondAttemptID)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertEqual(
            model.channels.map(\.streamURL),
            [URL(string: "https://example.test/new-lifecycle")!]
        )
    }

    func testNewerEPGLifecycleFailureAutomaticallySupersedesOnlyMatchingOverlay() async throws {
        let firstStartedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let secondStartedAt = firstStartedAt.addingTimeInterval(60)
        let clock = AppModelTestClock(firstStartedAt)
        var active = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Active",
            now: firstStartedAt
        )
        var inactive = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Inactive",
            now: firstStartedAt
        )
        inactive.epgURL = URL(string: "https://example.test/inactive-epg.xml")!
        active.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: firstStartedAt.addingTimeInterval(-300),
            state: .failed,
            errorSummary: "active old playlist",
            attemptID: UUID()
        )
        active.epgStatus = ResourceRefreshStatus(
            lastAttemptAt: firstStartedAt.addingTimeInterval(-300),
            state: .failed,
            errorSummary: "active old EPG",
            attemptID: UUID()
        )
        inactive.epgStatus = ResourceRefreshStatus(
            lastAttemptAt: firstStartedAt.addingTimeInterval(-300),
            state: .failed,
            errorSummary: "inactive old EPG",
            attemptID: UUID()
        )
        let repository = RepositorySpy(
            profiles: [active, inactive],
            activeProfileID: active.id,
            failsRecordAttempt: true,
            failsRecordFailure: true
        )
        let changes = LibraryChangeSignal()
        let firstCoordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { clock.value }
        )
        let secondDownloader = AppModelRefreshDownloader(
            error: .cannotConnectToHost,
            gatesCompletion: true
        )
        let secondCoordinator = RefreshCoordinator(
            repository: repository,
            downloader: secondDownloader,
            now: { clock.value },
            onPersistedOutcome: { _, _ in
                await MainActor.run { changes.notify() }
            }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await firstCoordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            libraryChanges: changes,
            now: { clock.value }
        )

        await model.reload()
        await model.refresh(profileID: active.id, resource: .epg)
        await model.refresh(profileID: active.id, resource: .playlist)
        await model.refresh(profileID: inactive.id, resource: .epg)
        let activeEPGOverlay = try XCTUnwrap(
            model.profiles.first { $0.id == active.id }?.epgStatus
        )
        let activePlaylistOverlay = try XCTUnwrap(
            model.profiles.first { $0.id == active.id }?.m3uStatus
        )
        let inactiveEPGOverlay = try XCTUnwrap(
            model.profiles.first { $0.id == inactive.id }?.epgStatus
        )
        XCTAssertEqual(activeEPGOverlay.lastAttemptAt, firstStartedAt)
        XCTAssertEqual(activePlaylistOverlay.lastAttemptAt, firstStartedAt)
        XCTAssertEqual(inactiveEPGOverlay.lastAttemptAt, firstStartedAt)
        XCTAssertNotNil(activeEPGOverlay.attemptID)
        XCTAssertNotNil(activePlaylistOverlay.attemptID)
        XCTAssertNotNil(inactiveEPGOverlay.attemptID)

        var snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles.first { $0.id == active.id }?.epgStatus, active.epgStatus)
        XCTAssertEqual(snapshot.profiles.first { $0.id == active.id }?.m3uStatus, active.m3uStatus)
        XCTAssertEqual(snapshot.profiles.first { $0.id == inactive.id }?.epgStatus, inactive.epgStatus)

        await repository.setRefreshPersistenceFaults(
            recordAttempt: false,
            recordFailure: false
        )
        clock.value = secondStartedAt
        let secondRefresh = Task {
            await secondCoordinator.refresh(
                profileID: active.id,
                resources: [.epg],
                trigger: .background
            )
        }
        await secondDownloader.waitUntilStarted()
        snapshot = await repository.snapshot()
        let secondAttemptID = try XCTUnwrap(
            snapshot.profiles.first { $0.id == active.id }?.epgStatus.attemptID
        )
        XCTAssertNotEqual(secondAttemptID, activeEPGOverlay.attemptID)
        XCTAssertEqual(
            snapshot.profiles.first { $0.id == active.id }?.epgStatus.state,
            .refreshing
        )

        await repository.gateNextProfileRead()
        let automaticReload = expectation(description: "newer EPG truth is applied automatically")
        withObservationTracking {
            _ = model.profiles.first { $0.id == active.id }?.epgStatus
        } onChange: {
            automaticReload.fulfill()
        }
        await secondDownloader.releaseCompletion()
        let secondOutcomes = await secondRefresh.value
        await repository.waitUntilProfileReadIsBlocked()
        XCTAssertEqual(
            model.profiles.first { $0.id == active.id }?.epgStatus.attemptID,
            activeEPGOverlay.attemptID
        )
        await repository.releaseProfileRead()
        await fulfillment(of: [automaticReload], timeout: 2)

        let terminalMessage = try XCTUnwrap(secondOutcomes.first?.message)
        XCTAssertEqual(secondOutcomes.first?.attemptID, secondAttemptID)
        XCTAssertEqual(secondOutcomes.first?.succeeded, false)
        XCTAssertEqual(
            model.profiles.first { $0.id == active.id }?.epgStatus.attemptID,
            secondAttemptID
        )
        XCTAssertEqual(
            model.profiles.first { $0.id == active.id }?.epgStatus.lastAttemptAt,
            secondStartedAt
        )
        XCTAssertEqual(model.profiles.first { $0.id == active.id }?.epgStatus.state, .failed)
        XCTAssertEqual(
            model.profiles.first { $0.id == active.id }?.epgStatus.errorSummary,
            terminalMessage
        )
        XCTAssertEqual(model.activeProfile?.epgStatus.attemptID, secondAttemptID)
        XCTAssertEqual(
            model.profiles.first { $0.id == active.id }?.m3uStatus,
            activePlaylistOverlay
        )
        XCTAssertEqual(
            model.profiles.first { $0.id == inactive.id }?.epgStatus,
            inactiveEPGOverlay
        )
        snapshot = await repository.snapshot()
        XCTAssertEqual(
            snapshot.profiles.first { $0.id == active.id }?.epgStatus,
            model.profiles.first { $0.id == active.id }?.epgStatus
        )
        XCTAssertEqual(snapshot.profiles.first { $0.id == active.id }?.m3uStatus, active.m3uStatus)
        XCTAssertEqual(snapshot.profiles.first { $0.id == inactive.id }?.epgStatus, inactive.epgStatus)

        let explicitReloaded = await model.reload()
        XCTAssertTrue(explicitReloaded)
        XCTAssertEqual(model.profiles.first { $0.id == active.id }?.epgStatus.attemptID, secondAttemptID)
        XCTAssertEqual(
            model.profiles.first { $0.id == active.id }?.m3uStatus,
            activePlaylistOverlay
        )
        XCTAssertEqual(
            model.profiles.first { $0.id == inactive.id }?.epgStatus,
            inactiveEPGOverlay
        )
    }

    func testReloadLetsNewerDifferentFlightRefreshingSupersedeTerminalOverlay() async throws {
        let firstStartedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let secondStartedAt = firstStartedAt.addingTimeInterval(60)
        let clock = AppModelTestClock(firstStartedAt)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: firstStartedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: firstStartedAt.addingTimeInterval(-60),
            state: .failed,
            errorSummary: "old truth",
            attemptID: UUID()
        )
        let repository = RepositorySpy(
            profiles: [profile],
            failsRecordAttempt: true,
            failsRecordFailure: true
        )
        let firstCoordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { clock.value }
        )
        let secondDownloader = AppModelRefreshDownloader(
            payload: Data("""
            #EXTM3U
            #EXTINF:-1,Second flight
            https://example.test/second-flight
            """.utf8),
            gatesCompletion: true
        )
        let secondCoordinator = RefreshCoordinator(
            repository: repository,
            downloader: secondDownloader,
            now: { clock.value }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await firstCoordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            now: { clock.value }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        let firstAttemptID = try XCTUnwrap(model.profiles.first?.m3uStatus.attemptID)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)

        await repository.setRefreshPersistenceFaults(
            recordAttempt: false,
            recordFailure: false
        )
        clock.value = secondStartedAt
        let secondRefresh = Task {
            await secondCoordinator.refresh(
                profileID: profile.id,
                resources: [.playlist],
                trigger: .foreground
            )
        }
        await secondDownloader.waitUntilStarted()
        let refreshingSnapshot = await repository.snapshot()
        let secondAttemptID = try XCTUnwrap(refreshingSnapshot.profiles.first?.m3uStatus.attemptID)
        XCTAssertNotEqual(secondAttemptID, firstAttemptID)
        XCTAssertEqual(refreshingSnapshot.profiles.first?.m3uStatus.lastAttemptAt, secondStartedAt)
        XCTAssertEqual(refreshingSnapshot.profiles.first?.m3uStatus.state, .refreshing)

        let refreshingReloaded = await model.reload()

        XCTAssertTrue(refreshingReloaded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.attemptID, secondAttemptID)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, secondStartedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertEqual(model.activeProfile?.m3uStatus, model.profiles.first?.m3uStatus)

        await secondDownloader.releaseCompletion()
        let secondOutcomes = await secondRefresh.value
        XCTAssertEqual(secondOutcomes.first?.attemptID, secondAttemptID)
        XCTAssertEqual(secondOutcomes.first?.succeeded, true)
        let terminalReloaded = await model.reload()
        XCTAssertTrue(terminalReloaded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.attemptID, secondAttemptID)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
    }

    func testReloadKeepsTerminalOverlayOverSameFlightRefreshingTruth() async throws {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: startedAt
        )
        let repository = RepositorySpy(
            profiles: [profile],
            failsRecordFailure: true
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { startedAt }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await coordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            now: { startedAt }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        let overlayStatus = try XCTUnwrap(model.profiles.first?.m3uStatus)
        let snapshot = await repository.snapshot()
        XCTAssertNotNil(overlayStatus.attemptID)
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus.attemptID, overlayStatus.attemptID)
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertEqual(overlayStatus.state, .failed)
        XCTAssertNotNil(overlayStatus.errorSummary)

        let explicitReloaded = await model.reload()

        XCTAssertTrue(explicitReloaded)
        XCTAssertEqual(model.profiles.first?.m3uStatus, overlayStatus)
        XCTAssertEqual(model.activeProfile?.m3uStatus, overlayStatus)
    }

    func testBackToBackFaultedCoordinatorFlightsKeepTheSecondFailureOverlay() async {
        let firstStartedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let secondStartedAt = firstStartedAt.addingTimeInterval(60)
        let priorAt = firstStartedAt.addingTimeInterval(-600)
        let clock = AppModelTestClock(firstStartedAt)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: firstStartedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: priorAt,
            lastSuccessAt: priorAt,
            state: .succeeded
        )
        let repository = RepositorySpy(
            profiles: [profile],
            failsRecordAttempt: true,
            failsRecordFailure: true
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { clock.value }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await coordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            now: { clock.value }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        let firstFailure = model.profiles.first?.m3uStatus.errorSummary
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, firstStartedAt)
        XCTAssertNotNil(firstFailure)

        clock.value = secondStartedAt
        await model.refresh(profileID: profile.id, resource: .playlist)
        let secondFailure = model.profiles.first?.m3uStatus.errorSummary
        let laterReloadSucceeded = await model.reload()

        XCTAssertTrue(laterReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, secondStartedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertNotNil(secondFailure)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, secondFailure)
        XCTAssertEqual(model.activeProfile?.m3uStatus.lastAttemptAt, secondStartedAt)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus, profile.m3uStatus)
    }

    func testFaultedCoordinatorFlightKeepsOverlayWhenModelBaselineLagsRepositoryTerminal() async {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let priorAt = startedAt.addingTimeInterval(-600)
        var modelBaseline = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: startedAt
        )
        modelBaseline.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: priorAt.addingTimeInterval(-60),
            state: .failed,
            errorSummary: "model baseline"
        )
        var repositoryTerminal = modelBaseline
        repositoryTerminal.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: priorAt,
            lastSuccessAt: priorAt,
            state: .succeeded
        )
        let repository = RepositorySpy(
            profiles: [modelBaseline],
            failsRecordAttempt: true,
            failsRecordFailure: true
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { startedAt }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await coordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            now: { startedAt }
        )

        await model.reload()
        await repository.replaceProfiles([repositoryTerminal], activeProfileID: repositoryTerminal.id)
        await model.refresh(profileID: modelBaseline.id, resource: .playlist)
        let currentFailure = model.profiles.first?.m3uStatus.errorSummary
        let laterReloadSucceeded = await model.reload()

        XCTAssertTrue(laterReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertNotNil(currentFailure)
        XCTAssertNotEqual(currentFailure, modelBaseline.m3uStatus.errorSummary)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, currentFailure)
        XCTAssertEqual(model.activeProfile?.m3uStatus.lastAttemptAt, startedAt)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles.first?.m3uStatus, repositoryTerminal.m3uStatus)
    }

    func testSynthesizedFailureOverlaysSurviveOldTerminalRepositoryTruth() async {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let priorAt = startedAt.addingTimeInterval(-600)
        let scenarios: [(name: String, status: ResourceRefreshStatus, outcomes: [RefreshOutcome])] = [
            (
                "empty over succeeded",
                ResourceRefreshStatus(
                    lastAttemptAt: priorAt,
                    lastSuccessAt: priorAt,
                    state: .succeeded
                ),
                []
            ),
            (
                "wrong resource over failed",
                ResourceRefreshStatus(
                    lastAttemptAt: priorAt,
                    state: .failed,
                    errorSummary: "prior terminal failure"
                ),
                [RefreshOutcome(resource: .epg, succeeded: true, message: nil)]
            )
        ]

        for scenario in scenarios {
            var profile = makeProfile(
                id: "00000000-0000-0000-0000-000000000001",
                name: "Source",
                now: startedAt
            )
            profile.m3uStatus = scenario.status
            let repository = RepositorySpy(profiles: [profile])
            let model = AppModel(
                repository: repository,
                refresh: { _, _, _ in scenario.outcomes },
                now: { startedAt }
            )

            await model.reload()
            await model.refresh(profileID: profile.id, resource: .playlist)
            let laterReloadSucceeded = await model.reload()
            XCTAssertTrue(laterReloadSucceeded, scenario.name)

            XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed, scenario.name)
            XCTAssertEqual(
                model.profiles.first?.m3uStatus.errorSummary,
                "刷新未完成，请稍后重试。",
                scenario.name
            )
            XCTAssertEqual(model.activeProfile?.m3uStatus.lastAttemptAt, startedAt, scenario.name)
        }
    }

    func testCurrentCancellationOverlaySurvivesOldTerminalRepositoryTruth() async {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let priorAt = startedAt.addingTimeInterval(-600)
        let clock = AppModelTestClock(startedAt)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: startedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: priorAt,
            lastSuccessAt: priorAt,
            state: .succeeded
        )
        let repository = RepositorySpy(profiles: [profile])
        let gate = AppModelConcurrentRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await gate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: clock.value,
                    recordsAttempt: false
                )
            },
            now: { clock.value }
        )

        await model.reload()
        let refresh = Task { await model.refresh(profileID: profile.id, resource: .playlist) }
        await gate.waitUntilStarted(resource: .playlist, ordinal: 1)
        refresh.cancel()
        await gate.release(resource: .playlist, ordinal: 1, result: .cancellation)
        await refresh.value

        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新已取消。")
        clock.value = startedAt.addingTimeInterval(3_600)
        let firstLaterReloadSucceeded = await model.reload()
        let secondLaterReloadSucceeded = await model.reload()
        XCTAssertTrue(firstLaterReloadSucceeded)
        XCTAssertTrue(secondLaterReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, startedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新已取消。")
        XCTAssertEqual(model.activeProfile?.m3uStatus.lastAttemptAt, startedAt)
    }

    func testJoinedOlderFlightSuccessReplacesManualCancellationOverlay() async {
        let flightStartedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let manualStartedAt = flightStartedAt.addingTimeInterval(60)
        let priorAt = flightStartedAt.addingTimeInterval(-600)
        let scenarios: [(name: String, loadModelAfterFlightStarts: Bool)] = [
            ("refreshing baseline", true),
            ("prior terminal baseline", false)
        ]

        for scenario in scenarios {
            let clock = AppModelTestClock(flightStartedAt)
            var profile = makeProfile(
                id: "00000000-0000-0000-0000-000000000001",
                name: "Source",
                now: flightStartedAt
            )
            profile.m3uStatus = ResourceRefreshStatus(
                lastAttemptAt: priorAt,
                state: .failed,
                errorSummary: "prior terminal failure"
            )
            let repository = RepositorySpy(profiles: [profile])
            let downloader = AppModelRefreshDownloader(
                payload: Data("""
                #EXTM3U
                #EXTINF:-1,Joined flight
                https://example.test/joined
                """.utf8),
                gatesCompletion: true
            )
            let (waiterRegistrations, waiterRegistrationContinuation) = AsyncStream.makeStream(
                of: RefreshCoordinator.WaiterRegistration.self,
                bufferingPolicy: .unbounded
            )
            defer { waiterRegistrationContinuation.finish() }
            var waiterRegistrationIterator = waiterRegistrations.makeAsyncIterator()
            let coordinator = RefreshCoordinator(
                repository: repository,
                downloader: downloader,
                now: { clock.value },
                waiterRegistrationObserver: { registration in
                    waiterRegistrationContinuation.yield(registration)
                }
            )
            let model = AppModel(
                repository: repository,
                refresh: { profileID, resources, trigger in
                    await coordinator.refresh(
                        profileID: profileID,
                        resources: resources,
                        trigger: trigger
                    )
                },
                now: { clock.value }
            )

            if !scenario.loadModelAfterFlightStarts {
                await model.reload()
            }
            let originalWaiter = Task {
                await coordinator.refresh(
                    profileID: profile.id,
                    resources: [.playlist],
                    trigger: .foreground
                )
            }
            await downloader.waitUntilStarted()
            guard let originalRegistration = await waiterRegistrationIterator.next() else {
                XCTFail("Missing original waiter registration", file: #filePath, line: #line)
                return
            }
            XCTAssertEqual(originalRegistration.profileID, profile.id, scenario.name)
            XCTAssertEqual(originalRegistration.resource, .playlist, scenario.name)
            XCTAssertEqual(originalRegistration.waiterCount, 1, scenario.name)
            let inFlightSnapshot = await repository.snapshot()
            XCTAssertEqual(inFlightSnapshot.profiles.first?.m3uStatus.state, .refreshing, scenario.name)
            XCTAssertEqual(
                inFlightSnapshot.events.filter { $0 == .attempt(profile.id, .playlist) }.count,
                1,
                scenario.name
            )

            if scenario.loadModelAfterFlightStarts {
                await model.reload()
                XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing, scenario.name)
                XCTAssertEqual(
                    model.profiles.first?.m3uStatus.lastAttemptAt,
                    flightStartedAt,
                    scenario.name
                )
            } else {
                XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed, scenario.name)
            }

            clock.value = manualStartedAt
            let manualWaiter = Task {
                await model.refresh(profileID: profile.id, resource: .playlist)
            }
            await eventually {
                model.profiles.first?.m3uStatus.lastAttemptAt == manualStartedAt
                    && model.profiles.first?.m3uStatus.state == .refreshing
            }
            guard let joinedRegistration = await waiterRegistrationIterator.next() else {
                XCTFail("Missing joined waiter registration", file: #filePath, line: #line)
                return
            }
            XCTAssertEqual(joinedRegistration.profileID, profile.id, scenario.name)
            XCTAssertEqual(joinedRegistration.resource, .playlist, scenario.name)
            XCTAssertEqual(joinedRegistration.flightID, originalRegistration.flightID, scenario.name)
            XCTAssertEqual(joinedRegistration.waiterCount, 2, scenario.name)
            manualWaiter.cancel()
            await manualWaiter.value

            XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, manualStartedAt, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新已取消。", scenario.name)
            XCTAssertEqual(
                model.profiles.first?.m3uStatus.attemptID,
                originalRegistration.flightID,
                scenario.name
            )

            await downloader.releaseCompletion()
            let originalOutcomes = await originalWaiter.value
            XCTAssertEqual(originalOutcomes.first?.succeeded, true, scenario.name)
            XCTAssertEqual(originalOutcomes.first?.attemptID, originalRegistration.flightID, scenario.name)
            let successSnapshot = await repository.snapshot()
            XCTAssertEqual(successSnapshot.profiles.first?.m3uStatus.state, .succeeded, scenario.name)
            XCTAssertEqual(
                successSnapshot.profiles.first?.m3uStatus.lastSuccessAt,
                flightStartedAt,
                scenario.name
            )
            XCTAssertEqual(
                successSnapshot.events.filter { $0 == .attempt(profile.id, .playlist) }.count,
                1,
                scenario.name
            )
            XCTAssertEqual(
                successSnapshot.events.filter { $0 == .success(profile.id, .playlist) }.count,
                1,
                scenario.name
            )

            let firstReloadSucceeded = await model.reload()
            let secondReloadSucceeded = await model.reload()
            XCTAssertTrue(firstReloadSucceeded, scenario.name)
            XCTAssertTrue(secondReloadSucceeded, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded, scenario.name)
            XCTAssertEqual(model.profiles.first?.m3uStatus.lastSuccessAt, flightStartedAt, scenario.name)
            XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary, scenario.name)
            XCTAssertEqual(model.activeProfile?.m3uStatus.state, .succeeded, scenario.name)
        }
    }

    func testJoinedOlderFlightFailureReplacesManualCancellationOverlay() async {
        let flightStartedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let manualStartedAt = flightStartedAt.addingTimeInterval(60)
        let clock = AppModelTestClock(flightStartedAt)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: flightStartedAt
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: flightStartedAt.addingTimeInterval(-600),
            state: .failed,
            errorSummary: "prior terminal failure"
        )
        let repository = RepositorySpy(profiles: [profile])
        let downloader = AppModelRefreshDownloader(
            payload: Data("not an m3u".utf8),
            gatesCompletion: true
        )
        let (waiterRegistrations, waiterRegistrationContinuation) = AsyncStream.makeStream(
            of: RefreshCoordinator.WaiterRegistration.self,
            bufferingPolicy: .unbounded
        )
        defer { waiterRegistrationContinuation.finish() }
        var waiterRegistrationIterator = waiterRegistrations.makeAsyncIterator()
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { clock.value },
            waiterRegistrationObserver: { registration in
                waiterRegistrationContinuation.yield(registration)
            }
        )
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, trigger in
                await coordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            },
            now: { clock.value }
        )

        await model.reload()
        let originalWaiter = Task {
            await coordinator.refresh(
                profileID: profile.id,
                resources: [.playlist],
                trigger: .foreground
            )
        }
        await downloader.waitUntilStarted()
        guard let originalRegistration = await waiterRegistrationIterator.next() else {
            XCTFail("Missing original waiter registration", file: #filePath, line: #line)
            return
        }
        XCTAssertEqual(originalRegistration.profileID, profile.id)
        XCTAssertEqual(originalRegistration.resource, .playlist)
        XCTAssertEqual(originalRegistration.waiterCount, 1)
        clock.value = manualStartedAt
        let manualWaiter = Task {
            await model.refresh(profileID: profile.id, resource: .playlist)
        }
        await eventually {
            model.profiles.first?.m3uStatus.lastAttemptAt == manualStartedAt
                && model.profiles.first?.m3uStatus.state == .refreshing
        }
        guard let joinedRegistration = await waiterRegistrationIterator.next() else {
            XCTFail("Missing joined waiter registration", file: #filePath, line: #line)
            return
        }
        XCTAssertEqual(joinedRegistration.profileID, profile.id)
        XCTAssertEqual(joinedRegistration.resource, .playlist)
        XCTAssertEqual(joinedRegistration.flightID, originalRegistration.flightID)
        XCTAssertEqual(joinedRegistration.waiterCount, 2)
        manualWaiter.cancel()
        await manualWaiter.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新已取消。")
        XCTAssertEqual(model.profiles.first?.m3uStatus.attemptID, originalRegistration.flightID)

        await downloader.releaseCompletion()
        let originalOutcomes = await originalWaiter.value
        let terminalMessage = originalOutcomes.first?.message
        XCTAssertEqual(originalOutcomes.first?.succeeded, false)
        XCTAssertNotNil(terminalMessage)
        XCTAssertNotEqual(terminalMessage, "刷新已取消。")
        XCTAssertEqual(originalOutcomes.first?.attemptID, originalRegistration.flightID)

        let firstReloadSucceeded = await model.reload()
        let secondReloadSucceeded = await model.reload()
        XCTAssertTrue(firstReloadSucceeded)
        XCTAssertTrue(secondReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastAttemptAt, flightStartedAt)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, terminalMessage)
        XCTAssertEqual(model.activeProfile?.m3uStatus.errorSummary, terminalMessage)
    }

    func testManualRefreshTerminalOverlayKeepsOriginalCompletionTimeAcrossLaterReloads() async {
        let startedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = AppModelTestClock(startedAt)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: startedAt)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                try? await repository.recordAttempt(
                    profileID: profileID,
                    resource: .playlist,
                    at: clock.value
                )
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: true, message: nil)
                }
            },
            now: { clock.value }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        let originalCompletion = model.profiles.first?.m3uStatus.lastSuccessAt
        XCTAssertEqual(originalCompletion, startedAt)
        clock.value = startedAt.addingTimeInterval(3_600)

        let laterReloadSucceeded = await model.reload()

        XCTAssertTrue(laterReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastSuccessAt, originalCompletion)
        XCTAssertEqual(model.activeProfile?.m3uStatus.lastSuccessAt, originalCompletion)
    }

    func testWinningOverlappingReloadAppliesTerminalOverlayWhenRefreshReloadIsSuperseded() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                try? await repository.recordAttempt(
                    profileID: profileID,
                    resource: .playlist,
                    at: now
                )
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "returned failure")
                }
            },
            now: { now }
        )

        await model.reload()
        await repository.gateNextProfileRead()
        let refreshTask = Task {
            await model.refresh(profileID: profile.id, resource: .playlist)
        }
        await repository.waitUntilProfileReadIsBlocked()

        let winningReloadSucceeded = await model.reload()
        await repository.releaseProfileRead()
        await refreshTask.value

        XCTAssertTrue(winningReloadSucceeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "returned failure")
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .failed)
    }

    func testTerminalRepositoryTruthClearsRefreshOverlaysForBothResources() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let terminalAt = now.addingTimeInterval(60)
        let nextAttemptAt = terminalAt.addingTimeInterval(60)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                for resource in resources {
                    try? await repository.recordAttempt(
                        profileID: profileID,
                        resource: resource,
                        at: now
                    )
                }
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "overlay failure")
                }
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        await model.refresh(profileID: profile.id, resource: .epg)
        try await repository.recordSuccess(
            profileID: profile.id,
            resource: .playlist,
            at: terminalAt
        )
        try await repository.recordFailure(
            profileID: profile.id,
            resource: .epg,
            summary: "persisted failure",
            at: terminalAt
        )

        _ = await model.reload()
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertEqual(model.profiles.first?.m3uStatus.lastSuccessAt, terminalAt)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.epgStatus.errorSummary, "persisted failure")

        try await repository.recordAttempt(
            profileID: profile.id,
            resource: .playlist,
            at: nextAttemptAt
        )
        try await repository.recordAttempt(
            profileID: profile.id,
            resource: .epg,
            at: nextAttemptAt
        )
        _ = await model.reload()

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .refreshing)
    }

    func testMissingProfileClearsTerminalOverlayBeforeSameIdentityReappears() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                try? await repository.recordAttempt(
                    profileID: profileID,
                    resource: .playlist,
                    at: now
                )
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "overlay failure")
                }
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        try await repository.deleteProfile(id: profile.id)
        _ = await model.reload()
        XCTAssertTrue(model.profiles.isEmpty)

        var reappeared = profile
        reappeared.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: now.addingTimeInterval(60),
            state: .refreshing
        )
        await repository.replaceProfiles([reappeared], activeProfileID: profile.id)
        _ = await model.reload()

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)
    }

    func testNewManualAttemptClearsOlderTerminalOverlayBeforeItCompletes() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let refreshGate = AppModelManualRefreshGate()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await refreshGate.outcomes(
                    repository: repository,
                    profileID: profileID,
                    resources: resources,
                    now: now
                )
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)

        let secondRefresh = Task {
            await model.refresh(profileID: profile.id, resource: .playlist)
        }
        await refreshGate.waitUntilSecondAttemptStarts()
        _ = await model.reload()

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .refreshing)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)

        await refreshGate.releaseSecondAttempt()
        await secondRefresh.value
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
    }

    func testManualRefreshKeepsTerminalRepositoryTruthOverReturnedOutcome() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                try? await repository.recordSuccess(
                    profileID: profileID,
                    resource: .playlist,
                    at: now
                )
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "stale returned failure")
                }
            },
            now: { now }
        )

        await model.reload()
        await model.refresh(profileID: profile.id, resource: .playlist)

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertNil(model.profiles.first?.m3uStatus.errorSummary)
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .succeeded)
    }

    func testRefreshStatusPresentationUsesStateSpecificTimestampsAndExactChineseLabels() {
        let attempt = Date(timeIntervalSince1970: 2_000_000_000)
        let success = Date(timeIntervalSince1970: 1_900_000_000)
        let never = ResourceRefreshStatus(
            lastAttemptAt: attempt,
            lastSuccessAt: success,
            state: .never
        )
        let refreshing = ResourceRefreshStatus(
            lastAttemptAt: attempt,
            lastSuccessAt: success,
            state: .refreshing
        )
        let succeeded = ResourceRefreshStatus(
            lastAttemptAt: attempt,
            lastSuccessAt: success,
            state: .succeeded
        )
        let failed = ResourceRefreshStatus(
            lastAttemptAt: attempt,
            lastSuccessAt: success,
            state: .failed,
            errorSummary: "failed"
        )
        let attemptText = attempt.formatted(date: .abbreviated, time: .shortened)
        let successText = success.formatted(date: .abbreviated, time: .shortened)

        XCTAssertNil(ResourceRefreshStatusPresentation.timestamp(for: never))
        XCTAssertEqual(ResourceRefreshStatusPresentation.text(for: never), "尚未刷新")
        XCTAssertEqual(ResourceRefreshStatusPresentation.timestamp(for: refreshing), attempt)
        XCTAssertEqual(
            ResourceRefreshStatusPresentation.text(for: refreshing),
            "正在刷新 · \(attemptText)"
        )
        XCTAssertEqual(ResourceRefreshStatusPresentation.timestamp(for: succeeded), success)
        XCTAssertEqual(
            ResourceRefreshStatusPresentation.text(for: succeeded),
            "刷新成功 · \(successText)"
        )
        XCTAssertEqual(ResourceRefreshStatusPresentation.timestamp(for: failed), attempt)
        XCTAssertEqual(
            ResourceRefreshStatusPresentation.text(for: failed),
            "刷新失败 · \(attemptText)"
        )
        XCTAssertFalse(ResourceRefreshStatusPresentation.text(for: failed).contains(successText))
    }

    func testRefreshReconcilesOutcomeLocallyWhenRepositoryReloadFails() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let model = AppModel(
            repository: repository,
            refresh: { _, resources, _ in
                resources.map { RefreshOutcome(resource: $0, succeeded: false, message: "测试刷新失败。") }
            },
            now: { now }
        )

        await model.reload()
        await repository.setReadFailure(true)
        await model.refresh(profileID: profile.id, resource: .playlist)

        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .failed)
        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "测试刷新失败。")
        XCTAssertNotEqual(model.profiles.first?.m3uStatus.state, .refreshing)
    }

    func testManualRefreshDoesNotTriggerRedundantSecondReload() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/live",
            tvgID: "ch1",
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: [channel]]
        )
        let changes = LibraryChangeSignal()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                var outcomes: [RefreshOutcome] = []
                for resource in resources {
                    let attemptID = UUID()
                    try? await repository.recordSuccess(
                        profileID: profileID,
                        resource: resource,
                        at: now,
                        attemptID: attemptID
                    )
                    let outcome = RefreshOutcome(
                        resource: resource,
                        succeeded: true,
                        message: nil,
                        attemptID: attemptID
                    )
                    outcomes.append(outcome)
                    await MainActor.run {
                        changes.notify(
                            profileID: profileID,
                            resource: resource,
                            includesSnapshotData: outcome.succeeded
                        )
                    }
                }
                return outcomes
            },
            libraryChanges: changes,
            now: { now }
        )

        await model.reload()
        let baseline = await repository.snapshot()
        XCTAssertEqual(baseline.profileLookupCount, 1)
        XCTAssertEqual(baseline.channelLookupCount, 1)

        await model.refresh(profileID: profile.id, resource: .epg)
        for _ in 0..<20 { await Task.yield() }
        let afterEPG = await repository.snapshot()
        XCTAssertEqual(
            afterEPG.profileLookupCount,
            baseline.profileLookupCount + 1,
            "Manual EPG refresh must perform only one scoped reload"
        )
        XCTAssertEqual(
            afterEPG.channelLookupCount,
            baseline.channelLookupCount,
            "Manual EPG refresh must not re-read channels"
        )

        await model.refresh(profileID: profile.id, resource: .playlist)
        for _ in 0..<20 { await Task.yield() }
        let afterPlaylist = await repository.snapshot()
        XCTAssertEqual(
            afterPlaylist.profileLookupCount,
            afterEPG.profileLookupCount + 1,
            "Manual playlist refresh must perform only one reload without a redundant follow-up"
        )
        XCTAssertEqual(
            afterPlaylist.channelLookupCount,
            afterEPG.channelLookupCount + 1
        )
    }

    func testFailedRefreshNotificationOnlyReloadsProfilesWithoutRereadingChannels() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/live",
            tvgID: "ch1",
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: [channel]]
        )
        let changes = LibraryChangeSignal()
        let (processedChanges, processedContinuation) = AsyncStream.makeStream(
            of: AppModel.ProcessedLibraryChange.self
        )
        defer { processedContinuation.finish() }
        var processedIterator = processedChanges.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, resources, _ in
                resources.map {
                    RefreshOutcome(resource: $0, succeeded: false, message: "连接失败")
                }
            },
            libraryChanges: changes,
            libraryChangeProcessed: { processed in
                processedContinuation.yield(processed)
            },
            now: { now }
        )

        await model.reload()
        let baseline = await repository.snapshot()

        try? await repository.recordFailure(
            profileID: profile.id,
            resource: .playlist,
            summary: "连接失败",
            at: now,
            attemptID: UUID()
        )
        changes.notify(profileID: profile.id, resource: .playlist, includesSnapshotData: false)
        _ = await processedIterator.next()

        let afterFailure = await repository.snapshot()
        XCTAssertEqual(afterFailure.profileLookupCount, baseline.profileLookupCount + 1)
        XCTAssertEqual(
            afterFailure.channelLookupCount,
            baseline.channelLookupCount,
            "Failed refresh status notification must not reload channels"
        )
        XCTAssertEqual(model.activeProfile?.m3uStatus.state, .failed)
    }
}
