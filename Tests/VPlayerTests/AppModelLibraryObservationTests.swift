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
final class AppModelLibraryObservationTests: XCTestCase, AppModelTestHelpers {
    func testEPGRefreshCannotSupersedeUnappliedPlaylistReload() async throws {
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        let fixture = try await makeLoadedActiveBoundFixture(additionalProfiles: [], now: date)
        let signal = LibraryChangeSignal()
        let processed = expectation(description: "增量更新已完成")
        let model = AppModel(repository: fixture.repository, refresh: { _, _, _ in [] },
            libraryChanges: signal, libraryChangeProcessed: { _ in processed.fulfill() }, now: { date })
        _ = await model.reload()
        await fixture.repository.replaceChannels(profileID: fixture.activeProfile.id, channels: [fixture.manualChannel])
        await fixture.repository.gateNextChannelRead()
        let old = Task { await model.reload() }
        await fixture.repository.waitUntilChannelReadIsBlocked()
        signal.notify(profileID: fixture.activeProfile.id, resource: .epg)
        await fulfillment(of: [processed], timeout: 3)
        await fixture.repository.releaseChannelRead()
        _ = await old.value
        XCTAssertEqual(model.channels, [fixture.manualChannel], "EPG 重载必须携带尚未应用的频道更新")
    }

    func testAutomaticRefreshStartSignalUpdatesStatusWithoutReloadingLibrary() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        profile.m3uStatus = ResourceRefreshStatus(
            lastAttemptAt: now.addingTimeInterval(-600),
            lastSuccessAt: now.addingTimeInterval(-3_600),
            state: .failed,
            errorSummary: "playlist failure"
        )
        profile.epgStatus = ResourceRefreshStatus(
            lastAttemptAt: now.addingTimeInterval(-600),
            lastSuccessAt: now.addingTimeInterval(-3_600),
            state: .succeeded
        )
        let repository = RepositorySpy(profiles: [profile])
        let changes = LibraryChangeSignal()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            now: { now }
        )

        await model.reload()
        let profileReadsBeforeStart = await repository.snapshot().profileLookupCount

        changes.notifyRefreshStarted(profileID: profile.id, resource: .epg)
        for _ in 0..<100 {
            await Task.yield()
        }

        XCTAssertEqual(model.profiles.first?.m3uStatus, profile.m3uStatus)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .refreshing)
        XCTAssertEqual(model.profiles.first?.epgStatus.lastAttemptAt, now)
        XCTAssertNil(model.profiles.first?.epgStatus.errorSummary)
        XCTAssertEqual(model.activeProfile?.epgStatus.state, .refreshing)
        XCTAssertEqual(changes.generation, 0)
        let profileReadsAfterStart = await repository.snapshot().profileLookupCount
        XCTAssertEqual(profileReadsAfterStart, profileReadsBeforeStart)
    }

    func testPersistenceTerminalSignalReloadsVisibleChannelsWithoutManualUIAction() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let oldChannel = makeChannel(profileID: profile.id, url: "https://example.test/old", tvgID: nil, order: 0)
        let refreshedChannel = makeChannel(profileID: profile.id, url: "https://example.test/new", tvgID: nil, order: 0)
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [oldChannel]]
        )
        let changes = LibraryChangeSignal()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            now: { now }
        )
        let downloader = AppModelRefreshDownloader(
            payload: Data("""
            #EXTM3U
            #EXTINF:-1,Refreshed
            https://example.test/new
            """.utf8)
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { now },
            onPersistedOutcome: { _, _ in
                await MainActor.run { changes.notify() }
            }
        )

        await model.reload()
        _ = await coordinator.refresh(profileID: profile.id, resources: [.playlist], trigger: .foreground)
        await eventually { model.channels.map(\.streamURL) == [refreshedChannel.streamURL] }

        XCTAssertEqual(model.channels.map(\.streamURL), [refreshedChannel.streamURL])
    }

    func testEPGPersistenceTerminalSignalUpdatesProgrammesWithoutRereadingChannels() async {
        let now = Date(timeIntervalSince1970: 1_787_486_400)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/live",
            tvgID: "epg",
            order: 0
        )
        let oldProgramme = Programme(
            id: "old",
            xmltvChannelID: "epg",
            start: now.addingTimeInterval(-600),
            stop: now.addingTimeInterval(600),
            title: "Old EPG",
            subtitle: nil,
            summary: nil,
            categories: []
        )
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [channel]],
            epgChannels: [
                profile.id: [
                    EPGChannel(id: "epg", displayNames: ["Channel"], iconURL: nil)
                ]
            ],
            programmes: [profile.id: [oldProgramme]]
        )
        let changes = LibraryChangeSignal()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            now: { now }
        )
        let downloader = AppModelRefreshDownloader(
            payload: Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <tv>
              <channel id="epg"><display-name>Channel</display-name></channel>
              <programme channel="epg" start="20260823110000 +0000" stop="20260823130000 +0000">
                <title>Refreshed EPG</title>
              </programme>
            </tv>
            """.utf8)
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { now },
            onPersistedOutcome: { profileID, outcome in
                await MainActor.run {
                    changes.notify(profileID: profileID, resource: outcome.resource)
                }
            }
        )

        await model.reload()
        let channelReadsBeforeRefresh = await repository.snapshot().channelLookupCount

        let outcomes = await coordinator.refresh(
            profileID: profile.id,
            resources: [.epg],
            trigger: .foreground
        )
        await eventually {
            model.programmesByChannelID[channel.id]?.first?.title == "Refreshed EPG"
        }

        let snapshot = await repository.snapshot()
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes.first?.resource, .epg)
        XCTAssertEqual(outcomes.first?.succeeded, true)
        XCTAssertNil(outcomes.first?.message)
        XCTAssertNotNil(outcomes.first?.attemptID)
        XCTAssertEqual(snapshot.channelLookupCount, channelReadsBeforeRefresh)
        XCTAssertEqual(model.channels, [channel])
        XCTAssertEqual(model.programmesByChannelID[channel.id]?.map(\.title), ["Refreshed EPG"])
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .succeeded)
    }

    func testLargePersistedPlaylistRefreshPublishesTenThousandChannelsWithOneChannelRead() async {
        let now = Date(timeIntervalSince1970: 1_787_486_400)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        let oldChannel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/old",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [oldChannel]]
        )
        let changes = LibraryChangeSignal()
        let (processedChanges, processedChangeContinuation) = AsyncStream.makeStream(
            of: AppModel.ProcessedLibraryChange.self,
            bufferingPolicy: .unbounded
        )
        defer { processedChangeContinuation.finish() }
        var processedChangeIterator = processedChanges.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            libraryChangeProcessed: { processing in
                processedChangeContinuation.yield(processing)
            },
            now: { now }
        )

        let channelCount = 10_000
        var playlistLines = ["#EXTM3U"]
        playlistLines.reserveCapacity(channelCount * 2 + 1)
        for index in 0..<channelCount {
            playlistLines.append(
                "#EXTINF:-1 tvg-id=\"epg-\(index)\" group-title=\"Group \(index % 100)\",Channel \(index)"
            )
            playlistLines.append("https://example.test/live/\(index)")
        }
        let downloader = AppModelRefreshDownloader(
            payload: Data(playlistLines.joined(separator: "\n").utf8)
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { now },
            onPersistedOutcome: { profileID, outcome in
                await MainActor.run {
                    changes.notify(profileID: profileID, resource: outcome.resource)
                }
            }
        )

        await model.reload()
        let channelReadsBeforeRefresh = await repository.snapshot().channelLookupCount

        let outcomes = await coordinator.refresh(
            profileID: profile.id,
            resources: [.playlist],
            trigger: .foreground
        )
        let processing = await processedChangeIterator.next()

        let snapshot = await repository.snapshot()
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes.first?.resource, .playlist)
        XCTAssertEqual(outcomes.first?.succeeded, true)
        XCTAssertEqual(processing?.generation, changes.generation)
        XCTAssertEqual(processing?.reloadApplied, true)
        XCTAssertEqual(snapshot.playlistInstallCount, 1)
        XCTAssertEqual(snapshot.channelLookupCount, channelReadsBeforeRefresh + 1)
        XCTAssertEqual(model.channels.count, channelCount)
        XCTAssertEqual(model.channels.first?.displayName, "Channel 0")
        XCTAssertEqual(model.channels.first?.order, 0)
        XCTAssertEqual(model.channels.last?.displayName, "Channel 9999")
        XCTAssertEqual(model.channels.last?.order, channelCount - 1)
    }

    func testPersistenceTerminalSignalReloadsVisibleFailureStatus() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let changes = LibraryChangeSignal()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            now: { now }
        )
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: AppModelRefreshDownloader(error: .cannotConnectToHost),
            now: { now },
            onPersistedOutcome: { _, _ in
                await MainActor.run { changes.notify() }
            }
        )

        await model.reload()
        _ = await coordinator.refresh(profileID: profile.id, resources: [.playlist], trigger: .background)
        await eventually { model.profiles.first?.m3uStatus.state == .failed }

        XCTAssertNotNil(model.profiles.first?.m3uStatus.errorSummary)
    }

    func testCancelledManualRefreshAutomaticallyReconcilesTerminalNotificationStartedBeforeOverlay() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let scenarios: [(name: String, payload: Data?, error: URLError.Code?, state: RefreshState)] = [
            (
                "success",
                Data("""
                #EXTM3U
                #EXTINF:-1,Refreshed
                https://example.test/refreshed
                """.utf8),
                nil,
                .succeeded
            ),
            ("failure", nil, .cannotConnectToHost, .failed),
        ]

        for scenario in scenarios {
            let profile = makeProfile(
                id: "00000000-0000-0000-0000-000000000001",
                name: "Source",
                now: now
            )
            let repository = RepositorySpy(profiles: [profile])
            let changes = LibraryChangeSignal()
            let persistedOutcomeGate = AppModelPersistedOutcomeGate()
            let downloader = AppModelRefreshDownloader(
                payload: scenario.payload,
                error: scenario.error,
                gatesCompletion: true
            )
            let coordinator = RefreshCoordinator(
                repository: repository,
                downloader: downloader,
                now: { now },
                onPersistedOutcome: { _, _ in
                    await MainActor.run { changes.notify() }
                    await persistedOutcomeGate.suspend()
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
                libraryChanges: changes,
                now: { now }
            )

            await model.reload()
            let manualRefresh = Task {
                await model.refresh(profileID: profile.id, resource: .playlist)
            }
            await downloader.waitUntilStarted()
            await repository.gateNextProfileRead()
            await downloader.releaseCompletion()
            await persistedOutcomeGate.waitUntilSuspended()
            await repository.waitUntilProfileReadIsBlocked()
            manualRefresh.cancel()
            await manualRefresh.value
            let persistedTerminal = await repository.snapshot().profiles.first?.m3uStatus
            XCTAssertNotNil(model.profiles.first?.m3uStatus.attemptID, scenario.name)
            XCTAssertEqual(
                model.profiles.first?.m3uStatus.attemptID,
                persistedTerminal?.attemptID,
                scenario.name
            )

            await persistedOutcomeGate.release()
            await repository.releaseProfileRead()
            await eventually {
                model.profiles.first?.m3uStatus.state == scenario.state
                    && model.profiles.first?.m3uStatus.errorSummary != "刷新已取消。"
            }
            XCTAssertEqual(model.profiles.first?.m3uStatus.state, scenario.state, scenario.name)
            XCTAssertEqual(model.activeProfile?.m3uStatus.state, scenario.state, scenario.name)
            let snapshot = await repository.snapshot()
            XCTAssertEqual(snapshot.profiles.first?.m3uStatus.state, scenario.state, scenario.name)
        }
    }

    func testCancelledLifecycleReloadOccursOnlyAfterTerminalFailureIsPersisted() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let repository = RepositorySpy(profiles: [profile])
        let changes = LibraryChangeSignal()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            now: { now }
        )
        let downloader = AppModelRefreshDownloader(gatesCancellation: true)
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { now },
            onPersistedOutcome: { _, _ in
                await MainActor.run { changes.notify() }
            }
        )

        await model.reload()
        let lifecycleTask = Task {
            await coordinator.refresh(profileID: profile.id, resources: [.playlist], trigger: .background)
        }
        await downloader.waitUntilStarted()
        lifecycleTask.cancel()
        let promptOutcomes = await lifecycleTask.value
        let promptOutcome = try XCTUnwrap(promptOutcomes.first)
        XCTAssertEqual(promptOutcome.message, "刷新已取消。")
        await downloader.waitUntilCancellationIsBlocked()

        XCTAssertEqual(changes.generation, 0)
        XCTAssertNotEqual(model.profiles.first?.m3uStatus.state, .refreshing)

        await downloader.releaseCancellation()
        await eventually { model.profiles.first?.m3uStatus.state == .failed }

        XCTAssertEqual(model.profiles.first?.m3uStatus.errorSummary, "刷新已取消。")
        let snapshot = await repository.snapshot()
        XCTAssertFalse(snapshot.profileReadPlaylistStates.contains(.refreshing))
    }

    func testLibraryChangeObservationDoesNotRetainModelAndStaleReloadCannotOverwriteNewerState() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let oldChannel = makeChannel(profileID: profile.id, url: "https://example.test/old", tvgID: nil, order: 0)
        let newestChannel = makeChannel(profileID: profile.id, url: "https://example.test/newest", tvgID: nil, order: 0)
        let repository = RepositorySpy(profiles: [profile], channels: [profile.id: [oldChannel]])
        let changes = LibraryChangeSignal()
        var model: AppModel? = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            now: { now }
        )
        weak let weakModel = model

        await model?.reload()
        await repository.gateNextChannelRead()
        changes.notify()
        await repository.waitUntilChannelReadIsBlocked()
        await repository.replaceChannels(profileID: profile.id, channels: [newestChannel])
        await model?.reload()
        await repository.releaseChannelRead()
        await eventually { model?.channels == [newestChannel] && model?.isLoading == false }
        XCTAssertEqual(model?.channels, [newestChannel])

        model = nil
        await eventually { weakModel == nil }
        XCTAssertNil(weakModel)
    }

    func testInitialLoadSettleWaitsForWinningReloadAfterCallerIsSuperseded() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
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
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextChannelRead()
        let supersededReload = Task { await model.reload() }
        await repository.waitUntilChannelReadIsBlocked()

        await repository.gateNextProfileRead()
        let winningReload = Task { await model.reload() }
        await repository.waitUntilProfileReadIsBlocked()
        await repository.releaseChannelRead()
        let supersededReloadApplied = await supersededReload.value
        XCTAssertFalse(supersededReloadApplied)

        let settleProbe = LibraryReloadSettleProbe()
        let settle = Task {
            await model.waitForLibraryReloadsToSettle()
            await settleProbe.recordCompletion()
        }
        for _ in 0..<100 {
            await Task.yield()
        }
        let settledBeforeWinningReload = await settleProbe.isComplete
        XCTAssertFalse(settledBeforeWinningReload)

        await repository.releaseProfileRead()
        let winningReloadApplied = await winningReload.value
        XCTAssertTrue(winningReloadApplied)
        await settle.value
        let settledAfterWinningReload = await settleProbe.isComplete
        XCTAssertTrue(settledAfterWinningReload)
    }

    func testLibraryChangeNotificationsDuringReloadCoalesceToOneLatestFollowUp() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let channel = makeChannel(profileID: profile.id, url: "https://example.test/live", tvgID: nil, order: 0)
        let repository = RepositorySpy(profiles: [profile], channels: [profile.id: [channel]])
        let changes = LibraryChangeSignal()
        let (processedChanges, processedChangeContinuation) = AsyncStream.makeStream(
            of: AppModel.ProcessedLibraryChange.self,
            bufferingPolicy: .unbounded
        )
        defer { processedChangeContinuation.finish() }
        var processedChangeIterator = processedChanges.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            libraryChanges: changes,
            libraryChangeProcessed: { processing in
                processedChangeContinuation.yield(processing)
            },
            now: { now }
        )

        await model.reload()
        await repository.gateNextChannelRead()
        changes.notify()
        await repository.waitUntilChannelReadIsBlocked()

        await repository.gateNextChannelRead()
        for _ in 0..<1_000 {
            changes.notify()
        }
        let newestGeneration = changes.generation
        await repository.releaseChannelRead()
        await repository.waitUntilChannelReadIsBlocked()

        var snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileLookupCount, 3)

        await repository.releaseChannelRead()
        var newestProcessing: AppModel.ProcessedLibraryChange?
        while let processing = await processedChangeIterator.next() {
            if processing.generation == newestGeneration {
                newestProcessing = processing
                break
            }
        }
        XCTAssertEqual(newestProcessing?.generation, newestGeneration)
        XCTAssertEqual(newestProcessing?.reloadApplied, true)
        snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileLookupCount, 3)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.channels, [channel])
    }

    func testLibraryChangeStreamCatchesUpAndBuffersOnlyNewestGeneration() async {
        let changes = LibraryChangeSignal()
        changes.notify()
        let stream = changes.changes(after: 0)
        var iterator = stream.makeAsyncIterator()

        let catchUpGeneration = await iterator.next()
        XCTAssertEqual(catchUpGeneration, 1)

        for _ in 0..<1_000 {
            changes.notify()
        }
        let newestGeneration = await iterator.next()
        XCTAssertEqual(newestGeneration, changes.generation)
        XCTAssertEqual(newestGeneration, 1_001)
    }

    func testBufferedRefreshSignalsPreserveEveryResourceSinceLastProcessedGeneration() async {
        let profileID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let changes = LibraryChangeSignal()
        let stream = changes.changes(after: 0)
        var iterator = stream.makeAsyncIterator()

        changes.notify(profileID: profileID, resource: .epg)
        changes.notify(profileID: profileID, resource: .playlist)

        let newestGeneration = await iterator.next()
        XCTAssertEqual(newestGeneration, 2)
        XCTAssertEqual(
            changes.reloadScope(after: 0),
            .refreshes([profileID: [.playlist, .epg]])
        )
        XCTAssertEqual(
            changes.reloadScope(after: 1),
            .refreshes([profileID: [.playlist]])
        )
    }

    func testPersistedRefreshClaimCoalescesPendingResourcesOrDiscardsThemAfterLocalReload() {
        let profileID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let changes = LibraryChangeSignal()
        let publishedClaim = changes.claimPersistedRefreshes(
            profileID: profileID,
            resources: [.playlist, .epg]
        )

        changes.notify(profileID: profileID, resource: .epg)
        changes.notify(profileID: profileID, resource: .playlist)
        XCTAssertEqual(changes.generation, 0)

        changes.releasePersistedRefreshes(
            publishedClaim,
            publishesPendingChanges: true
        )
        XCTAssertEqual(changes.generation, 1)
        XCTAssertEqual(
            changes.reloadScope(after: 0),
            .refreshes([profileID: [.playlist, .epg]])
        )

        let discardedClaim = changes.claimPersistedRefreshes(
            profileID: profileID,
            resources: [.epg]
        )
        changes.notify(profileID: profileID, resource: .epg)
        changes.releasePersistedRefreshes(
            discardedClaim,
            publishesPendingChanges: false
        )
        XCTAssertEqual(changes.generation, 1)
    }

    func testStatusOnlyCommittedChangeKeepsPresentationScopeProfilesOnlyUntilSnapshotUpdates() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let container = try VPlayerModelContainer.make(inMemory: true)
        let store = SwiftDataLibraryStore(modelContainer: container)
        let profile = try await store.createProfile(
            try SourceProfileInput(
                name: "Scoped",
                m3uURLString: "https://playlist.example/list.m3u",
                epgURLString: "https://epg.example/epg.xml",
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated(),
            now: now
        )
        let changes = LibraryChangeSignal()
        try await changes.observeCommittedChanges(in: store)
        let initialGen = changes.generation

        let playlistContext = RefreshSourceContext(
            source: SourceURLIdentity(url: profile.m3uURL),
            attemptID: UUID()
        )
        let began = try await store.beginRefresh(
            profileID: profile.id,
            resource: .playlist,
            context: playlistContext,
            at: now.addingTimeInterval(10)
        )
        XCTAssertTrue(began)
        _ = await changes.flushCommittedChanges(in: store)
        XCTAssertGreaterThan(changes.generation, initialGen)
        XCTAssertEqual(
            changes.reloadScope(after: initialGen),
            .refreshes([profile.id: [.playlist]])
        )
        XCTAssertEqual(
            changes.presentationReloadScope(after: initialGen),
            .refreshes([:])
        )

        let afterStatusGen = changes.generation
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://stream.example/live",
            tvgID: nil,
            order: 0
        )
        try await store.commitPlaylistRefresh(
            profileID: profile.id,
            channels: [channel],
            fetchedAt: now.addingTimeInterval(20),
            context: playlistContext
        )
        _ = await changes.flushCommittedChanges(in: store)
        XCTAssertEqual(
            changes.presentationReloadScope(after: afterStatusGen),
            .refreshes([profile.id: [.playlist]])
        )
    }

    func testCreatedProfileAutomaticBatchConsumesPersistedSignalsAndReloadsChannelsOnce() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let changes = LibraryChangeSignal()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                if resources.contains(.playlist) {
                    await repository.replaceChannels(
                        profileID: profileID,
                        channels: [
                            Channel(
                                sourceProfileID: profileID,
                                displayName: "Refreshed",
                                streamURL: URL(string: "https://example.test/refreshed")!,
                                tvgID: nil,
                                tvgName: nil,
                                logoURL: nil,
                                groupTitle: nil,
                                attributes: [:],
                                order: 0
                            )
                        ]
                    )
                }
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
                        changes.notify(profileID: profileID, resource: resource)
                    }
                }
                return outcomes
            },
            libraryChanges: changes,
            now: { now }
        )
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )

        let created = await model.create(input: input, attemptID: UUID())
        XCTAssertTrue(created)
        await eventually {
            model.channels.map(\.displayName) == ["Refreshed"]
        }
        await model.waitForLibraryReloadsToSettle()

        let snapshot = await repository.snapshot()
        XCTAssertEqual(changes.generation, 0)
        XCTAssertEqual(snapshot.channelLookupCount, 2)
        XCTAssertEqual(model.channels.map(\.displayName), ["Refreshed"])
        XCTAssertEqual(model.profiles.first?.m3uStatus.state, .succeeded)
        XCTAssertEqual(model.profiles.first?.epgStatus.state, .succeeded)
    }

    func testForegroundCompletionDuringAutomaticBatchReloadIsNotConsumedByFinishedClaim() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let changes = LibraryChangeSignal()
        let automaticRefreshGate = AppModelAsyncGate()
        await automaticRefreshGate.arm()
        let model = AppModel(
            repository: repository,
            refresh: { profileID, resources, _ in
                await repository.replaceChannels(
                    profileID: profileID,
                    channels: [
                        Channel(
                            sourceProfileID: profileID,
                            displayName: "Automatic batch",
                            streamURL: URL(string: "https://example.test/automatic-batch")!,
                            tvgID: nil,
                            tvgName: nil,
                            logoURL: nil,
                            groupTitle: nil,
                            attributes: [:],
                            order: 0
                        )
                    ]
                )
                var outcomes: [RefreshOutcome] = []
                for resource in resources {
                    let outcome = RefreshOutcome(
                        resource: resource,
                        succeeded: true,
                        message: nil,
                        attemptID: UUID()
                    )
                    outcomes.append(outcome)
                    await MainActor.run {
                        changes.notify(profileID: profileID, resource: resource)
                    }
                }
                await automaticRefreshGate.suspendIfArmed()
                return outcomes
            },
            libraryChanges: changes,
            now: { now }
        )
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )

        let created = await model.create(input: input, attemptID: UUID())
        XCTAssertTrue(created)
        let profileID = try XCTUnwrap(model.profiles.first?.id)
        await automaticRefreshGate.waitUntilSuspended()
        await repository.gateNextChannelRead()
        await automaticRefreshGate.release()
        await repository.waitUntilChannelReadIsBlocked()

        let foregroundChannel = Channel(
            sourceProfileID: profileID,
            displayName: "Foreground completion",
            streamURL: URL(string: "https://example.test/foreground-completion")!,
            tvgID: nil,
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 0
        )
        await repository.replaceChannels(
            profileID: profileID,
            channels: [foregroundChannel]
        )
        changes.notify(profileID: profileID, resource: .playlist)
        XCTAssertEqual(changes.generation, 1)

        await repository.releaseChannelRead()
        await eventually {
            model.channels == [foregroundChannel]
        }
        await model.waitForLibraryReloadsToSettle()

        XCTAssertEqual(model.channels, [foregroundChannel])
        let snapshot = await repository.snapshot()
        XCTAssertGreaterThanOrEqual(snapshot.channelLookupCount, 3)
    }

    func testAutomaticBatchDoesNotRetainModelAndReleasesClaimWhenRefreshIgnoresCancellation() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let repository = RepositorySpy(profiles: [])
        let changes = LibraryChangeSignal()
        let refreshGate = AppModelAsyncGate()
        await refreshGate.arm()
        var model: AppModel? = AppModel(
            repository: repository,
            refresh: { _, resources, _ in
                await refreshGate.suspendIfArmed()
                return resources.map {
                    RefreshOutcome(resource: $0, succeeded: true, message: nil)
                }
            },
            libraryChanges: changes,
            now: { now }
        )
        let input = SourceProfileInput(
            name: "Created",
            m3uURLString: "https://example.test/playlist.m3u",
            epgURLString: "https://example.test/epg.xml",
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )

        let created = await model?.create(input: input, attemptID: UUID())
        XCTAssertEqual(created, true)
        let profileID = try XCTUnwrap(model?.profiles.first?.id)
        await refreshGate.waitUntilSuspended()
        weak let weakModel = model
        model = nil
        for _ in 0..<100 {
            await Task.yield()
        }

        XCTAssertNil(weakModel)
        changes.notify(profileID: profileID, resource: .playlist)
        XCTAssertEqual(changes.generation, 1)
        await refreshGate.release()
    }
}
