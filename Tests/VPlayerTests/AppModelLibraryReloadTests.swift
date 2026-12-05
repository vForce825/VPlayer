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
final class AppModelLibraryReloadTests: XCTestCase, AppModelTestHelpers {
    func testRecoveryCapacityWarningDoesNotBlockLibraryAndClearsAfterShrinking() async throws {
        let suite = "AppModelTests.recovery-capacity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try VPlayerModelContainer.make(inMemory: true)
        let legacy = SwiftDataLibraryStore(modelContainer: container)
        let input = try SourceProfileInput(
            name: "Legacy", m3uURLString: "https://example.test/list.m3u",
            epgURLString: "https://example.test/guide.xml",
            m3uRefreshInterval: .sixHours, epgRefreshInterval: .daily
        ).validated()
        let profile = try await legacy.createProfile(input, now: Date())
        for channelID in ["one", "two"] {
            try await legacy.setManualMapping(
                profileID: profile.id, channelID: channelID,
                xmltvChannelID: String(repeating: "x", count: 145_000)
            )
        }
        let repository = SwiftDataLibraryStore(modelContainer: container, profileMirror: SourceProfileMirror(defaults: defaults))
        _ = try await repository.synchronizeProfileMirror()
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] })
        let loaded = await model.reload()
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.activeProfile?.id, profile.id)
        XCTAssertNotNil(model.recoveryWarningMessage)
        XCTAssertNil(model.alertMessage)

        try await repository.setManualMapping(profileID: profile.id, channelID: "one", xmltvChannelID: nil)
        let reloaded = await model.reload()
        XCTAssertTrue(reloaded)
        XCTAssertNil(model.recoveryWarningMessage)
        XCTAssertNil(model.alertMessage)
    }

    func testReloadFailureShowsOriginalErrorTypeAndCase() async {
        let repository = RepositorySpy(profiles: [])
        await repository.setReadFailure(true)
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] })

        let succeeded = await model.reload()
        XCTAssertFalse(succeeded)
        XCTAssertTrue(model.alertMessage?.contains("InjectedError") == true)
        XCTAssertTrue(model.alertMessage?.contains("read") == true)
    }

    func testReloadIssuesOneProgrammeQueryRegardlessOfChannelCount() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let channelCount = 200
        let channels = (0..<channelCount).map { index in
            makeChannel(
                profileID: profile.id,
                url: "https://example.test/live/\(index)",
                tvgID: "epg-\(index)",
                order: index
            )
        }
        let epgChannels = (0..<channelCount).map { index in
            EPGChannel(id: "epg-\(index)", displayNames: ["Channel \(index)"], iconURL: nil)
        }
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: channels],
            epgChannels: [profile.id: epgChannels]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()

        let snapshot = await repository.snapshot()
        // The whole point of batching: query count must not scale with the
        // playlist size, which is what made large IPTV sources unusable.
        XCTAssertEqual(model.channels.count, channelCount)
        XCTAssertEqual(snapshot.programmeBatchRequests.count, 1)
        XCTAssertTrue(snapshot.programmeRequests.isEmpty)
        XCTAssertEqual(
            snapshot.programmeBatchRequests.first?.xmltvChannelIDs.count,
            channelCount
        )
    }

    func testLargeLibraryPresentationPreparationYieldsMainActorAndBuildsSnapshot() async throws {
        let now = Date(timeIntervalSince1970: 1_787_486_400)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Source",
            now: now
        )
        let channelCount = 10_000
        let channels = (0..<channelCount).reversed().map { index in
            makeChannel(
                profileID: profile.id,
                url: "https://example.test/live/\(index)",
                tvgID: "epg-\(index)",
                order: index
            )
        }
        let matches = Dictionary(uniqueKeysWithValues: channels.map { channel in
            (
                channel.id,
                EPGMatchResult.matched(
                    xmltvChannelID: channel.tvgID!,
                    method: .exactID
                )
            )
        })
        let programmesByXMLTVChannelID = Dictionary(uniqueKeysWithValues: (0..<channelCount).map {
            index in
            let programme = Programme(
                id: "programme-\(index)",
                xmltvChannelID: "epg-\(index)",
                start: now.addingTimeInterval(-600),
                stop: now.addingTimeInterval(600),
                title: "Programme \(index)",
                subtitle: nil,
                summary: nil,
                categories: []
            )
            return (programme.xmltvChannelID, [programme])
        })
        let playingChannel = channels[channelCount / 2]
        let playbackRequest = PlaybackRequest(
            sourceProfileID: profile.id,
            channelID: playingChannel.id,
            streamURL: playingChannel.streamURL,
            title: playingChannel.displayName
        )
        var mainActorHeartbeatRan = false
        Task { @MainActor in
            mainActorHeartbeatRan = true
        }

        let snapshot = try await AppModel.makeLibraryPresentationSnapshot(
            channels: channels,
            matches: matches,
            programmesByXMLTVChannelID: programmesByXMLTVChannelID,
            sortsChannels: true,
            indexesPlaybackChannels: true
        )

        XCTAssertTrue(mainActorHeartbeatRan)
        XCTAssertEqual(snapshot.channels.first?.order, 0)
        XCTAssertEqual(snapshot.channels.last?.order, channelCount - 1)
        XCTAssertEqual(snapshot.programmesByChannelID.count, channelCount)
        XCTAssertEqual(
            snapshot.programmesByChannelID[playingChannel.id]?.first?.title,
            "Programme \(playingChannel.order)"
        )
        XCTAssertEqual(
            snapshot.playbackChannelIdentities[playingChannel.id],
            AppModel.PlaybackChannelIdentity(
                sourceProfileID: playbackRequest.sourceProfileID,
                streamURL: playbackRequest.streamURL,
                title: playbackRequest.title
            )
        )
    }

    func testReloadReportsEPGWhoseProgrammesAllEndedAndClearsItOnceCoverageReachesNow() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let channel = makeChannel(profileID: profile.id, url: "https://active.test/live", tvgID: "epg", order: 0)
        let staleStop = now.addingTimeInterval(-3 * 24 * 3_600)
        let stale = Programme(
            id: "stale",
            xmltvChannelID: "epg",
            start: staleStop.addingTimeInterval(-1_800),
            stop: staleStop,
            title: "Ended three days ago",
            subtitle: nil,
            summary: nil,
            categories: []
        )
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: [channel]],
            epgChannels: [profile.id: [EPGChannel(id: "epg", displayNames: ["Channel 0"], iconURL: nil)]],
            programmes: [profile.id: [stale]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()

        // The window query returns nothing, so without coverage the screens
        // could only show empty schedules with no explanation.
        XCTAssertTrue(model.programmesByChannelID[channel.id, default: []].isEmpty)
        XCTAssertEqual(model.staleEPGCoverageEnd, staleStop)

        let current = Programme(
            id: "current",
            xmltvChannelID: "epg",
            start: now.addingTimeInterval(-900),
            stop: now.addingTimeInterval(900),
            title: "On air",
            subtitle: nil,
            summary: nil,
            categories: []
        )
        await repository.replaceProgrammes([stale, current], profileID: profile.id)
        await model.reload()

        XCTAssertEqual(model.programmesByChannelID[channel.id], [current])
        XCTAssertNil(model.staleEPGCoverageEnd)
    }

    func testReloadWithoutAnyEPGProgrammesReportsNoStaleCoverage() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let channel = makeChannel(profileID: profile.id, url: "https://active.test/live", tvgID: "epg", order: 0)
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: [channel]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()

        // "Never fetched" is already spelled out by the refresh status; a
        // staleness note on top of it would only be noise.
        XCTAssertEqual(model.epgProgrammeCount, 0)
        XCTAssertNil(model.staleEPGCoverageEnd)
    }

    func testReloadUsesOnlyActiveProfileAndLoadsMatchedProgrammesInRequiredWindow() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let inactive = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Inactive", now: now)
        let active = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Active", now: now)
        let inactiveChannel = makeChannel(profileID: inactive.id, url: "https://inactive.test/live", tvgID: "inactive", order: 0)
        let activeChannel = makeChannel(profileID: active.id, url: "https://active.test/rtp/239.1.1.1", tvgID: "active-epg", order: 0)
        let current = Programme(
            id: "current",
            xmltvChannelID: "active-epg",
            start: now.addingTimeInterval(-900),
            stop: now.addingTimeInterval(900),
            title: "Current",
            subtitle: nil,
            summary: nil,
            categories: []
        )
        let repository = RepositorySpy(
            profiles: [inactive, active],
            activeProfileID: active.id,
            channels: [inactive.id: [inactiveChannel], active.id: [activeChannel]],
            epgChannels: [active.id: [EPGChannel(id: "active-epg", displayNames: ["Active"], iconURL: nil)]],
            programmes: [active.id: [current]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()

        XCTAssertEqual(model.profiles, [inactive, active])
        XCTAssertEqual(model.activeProfile, active)
        XCTAssertEqual(model.channels, [activeChannel])
        XCTAssertEqual(model.epgProgrammeCount, 1)
        XCTAssertEqual(model.programmesByChannelID[activeChannel.id], [current])
        XCTAssertEqual(model.matchedEPGChannelID(for: activeChannel), "active-epg")
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.programmeBatchRequests, [
            .init(
                profileID: active.id,
                xmltvChannelIDs: ["active-epg"],
                overlapping: now.addingTimeInterval(-3_600)..<now.addingTimeInterval(24 * 3_600)
            )
        ])
        XCTAssertTrue(snapshot.programmeRequests.isEmpty)
        XCTAssertFalse(snapshot.programmeBatchRequests.contains { $0.profileID == inactive.id })
        XCTAssertFalse(model.isLoading)
    }

    func testSelectionRejectsUDPButAllowsHTTPRelayWhosePathContainsRTP() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let udp = makeChannel(profileID: profile.id, url: "udp://239.1.1.1:5000", tvgID: nil, order: 0)
        let relay = makeChannel(profileID: profile.id, url: "https://relay.test/rtp/239.1.1.1:5000", tvgID: nil, order: 1)
        let model = AppModel(
            repository: RepositorySpy(
                profiles: [profile],
                channels: [profile.id: [udp, relay]]
            ),
            refresh: { _, _, _ in [] },
            now: { now }
        )

        await model.reload()
        model.select(channel: udp)
        XCTAssertEqual(model.alertMessage, "首版暂不支持组播地址")
        XCTAssertNil(model.presentedPlaybackRequest)

        model.dismissAlert()
        model.select(channel: relay)
        XCTAssertNil(model.alertMessage)
        XCTAssertEqual(model.presentedPlaybackRequest?.streamURL, relay.streamURL)
        XCTAssertEqual(model.presentedPlaybackRequest?.channelID, relay.id)
    }

    func testSavingAndClearingManualMappingReloadsTheMatchedProgrammes() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let channel = makeChannel(profileID: profile.id, url: "https://example.test/live", tvgID: "automatic", order: 0)
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [channel]],
            epgChannels: [profile.id: [
                EPGChannel(id: "automatic", displayNames: ["Automatic"], iconURL: nil),
                EPGChannel(id: "manual", displayNames: ["Manual"], iconURL: nil),
            ]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()
        await model.saveMapping(channel: channel, xmltvChannelID: "manual")
        XCTAssertEqual(model.matchedEPGChannelID(for: channel), "manual")
        await model.saveMapping(channel: channel, xmltvChannelID: nil)
        XCTAssertEqual(model.matchedEPGChannelID(for: channel), "automatic")
        let snapshot = await repository.snapshot()
        XCTAssertNil(snapshot.manualMappings[profile.id]?[channel.id])
    }

    func testOrdinaryReloadKeepsMatchingPlaybackPresentedWhileReadIsGated() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [],
            now: now
        )
        let requestAtStart = try XCTUnwrap(fixture.model.presentedPlaybackRequest)

        await fixture.repository.gateNextChannelRead()
        let reload = Task { await fixture.model.reload() }
        await fixture.repository.waitUntilChannelReadIsBlocked()

        XCTAssertEqual(fixture.model.presentedPlaybackRequest, requestAtStart)
        XCTAssertEqual(fixture.model.presentedPlaybackRequest?.id, requestAtStart.id)

        await fixture.repository.releaseChannelRead()
        let reloadApplied = await reload.value
        XCTAssertTrue(reloadApplied)
        XCTAssertEqual(fixture.model.presentedPlaybackRequest, requestAtStart)
        XCTAssertEqual(fixture.model.presentedPlaybackRequest?.id, requestAtStart.id)
    }

    func testOrdinaryReloadKeepsLoadedChannelsAndProgrammesUsableWhileReadIsGated() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [],
            now: now
        )

        await fixture.repository.gateNextChannelRead()
        let reload = Task { await fixture.model.reload() }
        await fixture.repository.waitUntilChannelReadIsBlocked()

        XCTAssertFalse(fixture.model.isLoading)
        XCTAssertEqual(fixture.model.activeProfile, fixture.activeProfile)
        XCTAssertEqual(fixture.model.channels, fixture.channels)
        XCTAssertEqual(fixture.model.epgChannels, fixture.epgChannels)
        XCTAssertEqual(
            fixture.model.programmesByChannelID,
            fixture.programmesByChannelID
        )
        fixture.model.dismissPlayback()
        fixture.model.select(channel: fixture.automaticChannel)
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.channelID,
            fixture.automaticChannel.id
        )

        await fixture.repository.releaseChannelRead()
        let reloadApplied = await reload.value
        XCTAssertTrue(reloadApplied)
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.channelID,
            fixture.automaticChannel.id
        )
    }

    func testReloadKeepsPlaybackSelectedAfterPresentationPreparationWhenSnapshotContainsIt() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let presentationGate = AppModelAsyncGate()
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [],
            beforeLibraryPresentationApply: {
                await presentationGate.suspendIfArmed()
            },
            now: now
        )
        fixture.model.dismissPlayback()
        fixture.model.select(channel: fixture.automaticChannel)
        await fixture.repository.replaceChannels(
            profileID: fixture.activeProfile.id,
            channels: [fixture.manualChannel]
        )
        await presentationGate.arm()

        let reload = Task { await fixture.model.reload() }
        await presentationGate.waitUntilSuspended()
        fixture.model.dismissPlayback()
        fixture.model.select(channel: fixture.manualChannel)
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.channelID,
            fixture.manualChannel.id
        )
        await presentationGate.release()

        let reloadApplied = await reload.value
        XCTAssertTrue(reloadApplied)
        XCTAssertEqual(fixture.model.channels, [fixture.manualChannel])
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.channelID,
            fixture.manualChannel.id
        )
    }

    func testOrdinaryReloadClearsChannelSelectedDuringReadWhenNewSnapshotRemovedIt() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [],
            now: now
        )
        await fixture.repository.replaceChannels(
            profileID: fixture.activeProfile.id,
            channels: [fixture.manualChannel]
        )
        await fixture.repository.gateNextChannelRead()

        let reload = Task { await fixture.model.reload() }
        await fixture.repository.waitUntilChannelReadIsBlocked()
        fixture.model.dismissPlayback()
        fixture.model.select(channel: fixture.automaticChannel)
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.channelID,
            fixture.automaticChannel.id
        )

        await fixture.repository.releaseChannelRead()
        let reloadApplied = await reload.value

        XCTAssertTrue(reloadApplied)
        XCTAssertEqual(fixture.model.channels, [fixture.manualChannel])
        XCTAssertNil(fixture.model.presentedPlaybackRequest)
    }

    func testSelectionFromStaleCardUsesCurrentChannelSnapshot() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [],
            now: now
        )
        let renamedChannel = Channel(
            sourceProfileID: fixture.activeProfile.id,
            displayName: "Renamed Channel",
            streamURL: fixture.automaticChannel.streamURL,
            tvgID: fixture.automaticChannel.tvgID,
            tvgName: fixture.automaticChannel.tvgName,
            logoURL: fixture.automaticChannel.logoURL,
            groupTitle: fixture.automaticChannel.groupTitle,
            attributes: fixture.automaticChannel.attributes,
            order: fixture.automaticChannel.order
        )
        await fixture.repository.replaceChannels(
            profileID: fixture.activeProfile.id,
            channels: [renamedChannel, fixture.manualChannel]
        )
        let reloadApplied = await fixture.model.reload()
        XCTAssertTrue(reloadApplied)

        fixture.model.dismissPlayback()
        fixture.model.select(channel: fixture.automaticChannel)

        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.channelID,
            renamedChannel.id
        )
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.streamURL,
            renamedChannel.streamURL
        )
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest?.title,
            renamedChannel.displayName
        )
    }

    func testOrdinaryReloadDoesNotRestorePlaybackDismissedWhileReadIsGated() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [],
            now: now
        )

        await fixture.repository.gateNextChannelRead()
        let reload = Task { await fixture.model.reload() }
        await fixture.repository.waitUntilChannelReadIsBlocked()
        XCTAssertNotNil(fixture.model.presentedPlaybackRequest)

        fixture.model.dismissPlayback()
        await fixture.repository.releaseChannelRead()

        let reloadApplied = await reload.value
        XCTAssertTrue(reloadApplied)
        XCTAssertNil(fixture.model.presentedPlaybackRequest)
    }

    func testOrdinaryReloadClearsPlaybackAfterGatedReadFindsChangedURL() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [],
            now: now
        )
        let changedChannel = makeChannel(
            profileID: fixture.activeProfile.id,
            url: "https://example.test/changed",
            tvgID: fixture.manualChannel.tvgID,
            order: fixture.manualChannel.order
        )
        await fixture.repository.replaceChannels(
            profileID: fixture.activeProfile.id,
            channels: [fixture.automaticChannel, changedChannel]
        )
        await fixture.repository.gateNextChannelRead()

        let reload = Task { await fixture.model.reload() }
        await fixture.repository.waitUntilChannelReadIsBlocked()
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest,
            fixture.playbackRequest
        )

        await fixture.repository.releaseChannelRead()
        let reloadApplied = await reload.value
        XCTAssertTrue(reloadApplied)
        XCTAssertNil(fixture.model.presentedPlaybackRequest)
    }

    func testSelectingStaleChannelCarriesHeadersFromCurrentLibrarySnapshot() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Current", now: now)
        let url = try XCTUnwrap(URL(string: "https://example.test/source/master"))
        func channel(_ authorization: String) -> Channel {
            Channel(sourceProfileID: profile.id, displayName: "Source", streamURL: url,
                tvgID: nil, tvgName: nil, logoURL: nil, groupTitle: nil,
                attributes: ["authorization": authorization, "user-agent": "Scoped fixture"], order: 0)
        }
        let stale = channel("Bearer old"), current = channel("Bearer current")
        let repository = RepositorySpy(profiles: [profile], activeProfileID: profile.id, channels: [profile.id: [current]])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })
        let loaded = await model.reload()
        XCTAssertTrue(loaded)
        model.select(channel: stale)
        let request = try XCTUnwrap(model.presentedPlaybackRequest)
        let context = try request.sourceContext
        XCTAssertEqual(context.headers.fields(for: url)["Authorization"], "Bearer current")
        XCTAssertEqual(context.headers.fields(for: url)["User-Agent"], "Scoped fixture")
        XCTAssertTrue(context.headers.fields(for: URL(string: "https://other.test/source")!).isEmpty)
    }

    func testReloadCarriesPlaybackOnlyWhenLoadedChannelIdentityAndURLStillMatch() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "First",
            now: now
        )
        let foreign = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Foreign",
            now: now
        )
        let channel = makeChannel(
            profileID: first.id,
            url: "https://example.test/original",
            tvgID: nil,
            order: 0
        )
        let changedStreamURL = try XCTUnwrap(URL(string: "https://example.test/changed"))
        let repository = RepositorySpy(
            profiles: [first, foreign],
            activeProfileID: first.id,
            channels: [first.id: [channel]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)
        model.select(channel: channel)
        await repository.replaceChannels(profileID: first.id, channels: [])
        let staleChannelReloadApplied = await model.reload()
        XCTAssertTrue(staleChannelReloadApplied)
        XCTAssertNil(model.presentedPlaybackRequest)

        await repository.replaceChannels(profileID: first.id, channels: [channel])
        let restoredChannelReloadApplied = await model.reload()
        XCTAssertTrue(restoredChannelReloadApplied)
        model.presentedPlaybackRequest = PlaybackRequest(
            sourceProfileID: foreign.id,
            channelID: channel.id,
            streamURL: channel.streamURL,
            title: channel.displayName
        )
        let foreignRequestReloadApplied = await model.reload()
        XCTAssertTrue(foreignRequestReloadApplied)
        XCTAssertNil(model.presentedPlaybackRequest)

        model.presentedPlaybackRequest = PlaybackRequest(
            sourceProfileID: first.id,
            channelID: channel.id,
            streamURL: changedStreamURL,
            title: channel.displayName
        )
        let changedURLReloadApplied = await model.reload()
        XCTAssertTrue(changedURLReloadApplied)
        XCTAssertNil(model.presentedPlaybackRequest)
    }

    func testMappingSaveRejectsChannelRemovedFromRepositoryWhileSheetWasOpen() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let channel = makeChannel(profileID: profile.id, url: "https://example.test/live", tvgID: nil, order: 0)
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profile.id: [channel]],
            epgChannels: [profile.id: [EPGChannel(id: "manual", displayNames: ["Manual"], iconURL: nil)]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()
        await repository.replaceChannels(profileID: profile.id, channels: [])
        let succeeded = await model.saveMapping(channel: channel, xmltvChannelID: "manual")

        let snapshot = await repository.snapshot()
        XCTAssertFalse(succeeded)
        XCTAssertNil(snapshot.manualMappings[profile.id]?[channel.id])
        XCTAssertEqual(model.alertTitle, "操作失败")
        XCTAssertNotNil(model.alertMessage)
        XCTAssertTrue(model.channels.isEmpty)
        XCTAssertFalse(model.isLoading)
    }

    func testMappingSaveRechecksMembershipAtAtomicWriteBoundary() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let channel = makeChannel(profileID: profile.id, url: "https://example.test/live", tvgID: nil, order: 0)
        let repository = RepositorySpy(profiles: [profile], channels: [profile.id: [channel]])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()
        await repository.gateNextMappingWrite()
        let save = Task { await model.saveMapping(channel: channel, xmltvChannelID: "manual") }
        await repository.waitUntilMappingWriteIsBlocked()
        await repository.replaceChannels(profileID: profile.id, channels: [])
        await repository.releaseMappingWrite()

        let saveSucceeded = await save.value
        XCTAssertFalse(saveSucceeded)
        let snapshot = await repository.snapshot()
        XCTAssertNil(snapshot.manualMappings[profile.id]?[channel.id])
        XCTAssertTrue(model.channels.isEmpty)
        XCTAssertEqual(model.alertTitle, "操作失败")
    }

    #if os(tvOS)
    func testChannelBrowserUsesLoadingStateWheneverActiveDataIsMasked() {
        XCTAssertEqual(
            ChannelBrowserContentState.resolve(
                isLoading: true,
                hasActiveProfile: false,
                hasChannels: false
            ),
            .loading
        )
    }
    #endif

    func testActivationMasksOldChannelsImmediatelyAndSelectionRejectsStaleOrForeignChannels() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let firstChannel = makeChannel(profileID: first.id, url: "https://example.test/first", tvgID: nil, order: 0)
        let secondChannel = makeChannel(profileID: second.id, url: "https://example.test/second", tvgID: nil, order: 0)
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id,
            channels: [first.id: [firstChannel], second.id: [secondChannel]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()
        model.select(channel: firstChannel)
        XCTAssertNotNil(model.presentedPlaybackRequest)
        await repository.gateNextActivation()
        let activation = Task { await model.activate(profileID: second.id) }
        await repository.waitUntilActivationIsBlocked()

        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.channels.isEmpty)
        XCTAssertNil(model.presentedPlaybackRequest)
        model.select(channel: firstChannel)
        XCTAssertNil(model.presentedPlaybackRequest)
        model.select(channel: secondChannel)
        XCTAssertNil(model.presentedPlaybackRequest)

        await repository.releaseActivation()
        let activationSucceeded = await activation.value
        XCTAssertTrue(activationSucceeded)
        XCTAssertEqual(model.channels, [secondChannel])
    }

    func testProtocolAlertUsesPlaybackTitleWhileReloadErrorsUseOperationTitle() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "Source", now: now)
        let udp = makeChannel(profileID: profile.id, url: "udp://239.1.1.1:5000", tvgID: nil, order: 0)
        let repository = RepositorySpy(profiles: [profile], channels: [profile.id: [udp]])
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()
        model.select(channel: udp)
        XCTAssertEqual(model.alertTitle, "无法播放")
        XCTAssertEqual(model.alertMessage, "首版暂不支持组播地址")

        await repository.setReadFailure(true)
        await model.reload()
        XCTAssertEqual(model.alertTitle, "操作失败")
    }
}
