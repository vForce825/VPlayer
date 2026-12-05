// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

@MainActor
final class E2E02_EPGDownloadMatchAndWindowTests: XCTestCase {
    func testRealEPGDownloadXMLTVParsingMatchingWindowAndManualOverride() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        let started = ContinuousClock.now

        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        guard let epgURL = loaded.resolvedEPGURL else {
            E2EReportRecorder.shared.record(
                suite: "E2E02_EPGDownloadMatchAndWindowTests",
                testCase: "testRealEPGDownloadXMLTVParsingMatchingWindowAndManualOverride",
                status: "skipped",
                durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
                notes: ["本地配置未指定 epgURL 且播放列表头部不含 x-tvg-url/url-tvg，跳过 EPG 测试。"]
            )
            throw XCTSkip("未配置 epgURL 且播放列表头部无 x-tvg-url/url-tvg，跳过真实 EPG 端到端测试。")
        }

        let workspace = try E2ETemporaryWorkspace(prefix: "vplayer-e2e02")
        defer { workspace.cleanup() }

        let (container, store) = try workspace.makePersistentStore()
        _ = container
        let libraryChanges = LibraryChangeSignal()
        let coordinator = RefreshCoordinator(
            repository: store,
            downloader: URLSessionBoundedDownloader(),
            onPersistedOutcome: { [weak libraryChanges] id, outcome in
                await MainActor.run {
                    libraryChanges?.notify(
                        profileID: id,
                        resource: outcome.resource,
                        includesSnapshotData: outcome.succeeded
                    )
                }
            },
            onRefreshStarted: { [weak libraryChanges] id, resource in
                await MainActor.run {
                    libraryChanges?.notifyRefreshStarted(profileID: id, resource: resource)
                }
            }
        )

        let validatedInput = try SourceProfileInput(
            name: "E2E EPG 验收源",
            m3uURLString: loaded.resolvedM3UURL.absoluteString,
            epgURLString: epgURL.absoluteString,
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        ).validated()

        let profile = try await store.createProfile(validatedInput, now: Date())
        let refreshStart = ContinuousClock.now
        let outcomes = await coordinator.refresh(
            profileID: profile.id,
            resources: [.playlist, .epg],
            trigger: .manual
        )
        let refreshElapsed = E2EPlaylistLoader.durationSeconds(since: refreshStart)

        let playlistOutcome = try XCTUnwrap(outcomes.first { $0.resource == .playlist })
        let epgOutcome = try XCTUnwrap(outcomes.first { $0.resource == .epg })
        XCTAssertTrue(playlistOutcome.succeeded, "播放列表刷新失败：\(playlistOutcome.message ?? "unknown")")
        XCTAssertTrue(epgOutcome.succeeded, "真实 XMLTV 刷新失败：\(epgOutcome.message ?? "unknown")")

        let appModel = AppModel(
            repository: store,
            refresh: { id, resources, trigger in
                await coordinator.refresh(profileID: id, resources: resources, trigger: trigger)
            },
            libraryChanges: libraryChanges
        )
        let reloaded = await appModel.reload()
        XCTAssertTrue(reloaded, "加载 EPG 后 AppModel 重载失败")
        XCTAssertEqual(appModel.activeProfile?.epgStatus.state, .succeeded)
        XCTAssertGreaterThan(appModel.epgChannels.count, 0, "XMLTV 解析后 EPG 频道数应大于 0")
        XCTAssertGreaterThan(appModel.epgProgrammeCount, 0, "XMLTV 解析后节目数应大于 0")

        // 统计真实 EPGMatcher 各种匹配方法分布
        let matches = EPGMatcher.matches(
            channels: appModel.channels,
            epgChannels: appModel.epgChannels,
            manualMappingsByChannelID: [:]
        )
        var exactIDCount = 0
        var exactNameCount = 0
        var fuzzyCount = 0
        var ambiguousCount = 0
        var unmatchedCount = 0
        for result in matches.values {
            switch result {
            case .matched(_, .manual):
                break
            case .matched(_, .exactID):
                exactIDCount += 1
            case .matched(_, .exactName):
                exactNameCount += 1
            case .matched(_, .fuzzy):
                fuzzyCount += 1
            case .ambiguous:
                ambiguousCount += 1
            case .unmatched:
                unmatchedCount += 1
            }
        }
        let totalMatched = exactIDCount + exactNameCount + fuzzyCount
        XCTAssertGreaterThan(totalMatched, 0, "真实播放列表与 XMLTV 之间至少应存在成功匹配频道")

        // 统计 24 小时节目窗口覆盖情况
        let channelsWithWindowProgrammes = appModel.programmesByChannelID.values.filter { !$0.isEmpty }.count
        let totalWindowProgrammes = appModel.programmesByChannelID.values.reduce(0) { $0 + $1.count }
        if appModel.staleEPGCoverageEnd == nil {
            XCTAssertGreaterThan(channelsWithWindowProgrammes, 0, "当 EPG 未过期时，24 小时窗口内应有可用节目单")
        }

        // 验证手动 EPG 映射覆盖与持久化
        let targetChannel = try XCTUnwrap(appModel.channels.first)
        let overrideEPGChannel = try XCTUnwrap(
            appModel.epgChannels.first { $0.id != appModel.matchedEPGChannelID(for: targetChannel) }
                ?? appModel.epgChannels.first
        )
        let savedOverride = await appModel.saveMapping(
            channel: targetChannel,
            xmltvChannelID: overrideEPGChannel.id
        )
        XCTAssertTrue(savedOverride, "保存手动 EPG 映射失败")
        XCTAssertEqual(appModel.manualEPGChannelID(for: targetChannel), overrideEPGChannel.id)
        XCTAssertEqual(appModel.matchedEPGChannelID(for: targetChannel), overrideEPGChannel.id)

        // 重开临时 SQLite 验证手动映射与 EPG 快照存活
        let (reopenedContainer, reopenedStore) = try workspace.makePersistentStore()
        _ = reopenedContainer
        let persistedEPGChannels = try await reopenedStore.epgChannels(profileID: profile.id)
        let persistedProgrammeCount = try await reopenedStore.epgProgrammeCount(profileID: profile.id)
        let persistedManual = try await reopenedStore.manualMapping(profileID: profile.id, channelID: targetChannel.id)
        XCTAssertEqual(persistedEPGChannels.count, appModel.epgChannels.count)
        XCTAssertEqual(persistedProgrammeCount, appModel.epgProgrammeCount)
        XCTAssertEqual(persistedManual?.xmltvChannelID, overrideEPGChannel.id)

        let elapsed = E2EPlaylistLoader.durationSeconds(since: started)
        E2EReportRecorder.shared.record(
            suite: "E2E02_EPGDownloadMatchAndWindowTests",
            testCase: "testRealEPGDownloadXMLTVParsingMatchingWindowAndManualOverride",
            status: "passed",
            durationSeconds: elapsed,
            metrics: [
                "epg_refresh_seconds": String(format: "%.3f", refreshElapsed),
                "epg_channels": "\(appModel.epgChannels.count)",
                "epg_programmes_persisted": "\(appModel.epgProgrammeCount)",
                "matched_total": "\(totalMatched)",
                "matched_exact_id": "\(exactIDCount)",
                "matched_exact_name": "\(exactNameCount)",
                "matched_fuzzy": "\(fuzzyCount)",
                "ambiguous": "\(ambiguousCount)",
                "unmatched": "\(unmatchedCount)",
                "channels_with_24h_programmes": "\(channelsWithWindowProgrammes)",
                "window_programmes_total": "\(totalWindowProgrammes)",
                "epg_stale": appModel.staleEPGCoverageEnd == nil ? "false" : "true",
                "manual_override_persisted": "true",
            ]
        )
    }
}
