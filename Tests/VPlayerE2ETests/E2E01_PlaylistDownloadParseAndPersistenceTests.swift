// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class E2E01_PlaylistDownloadParseAndPersistenceTests: XCTestCase {
    func testRealPlaylistDownloadParseGroupingAndSQLiteRestartPersistence() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        let started = ContinuousClock.now

        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let workspace = try E2ETemporaryWorkspace(prefix: "vplayer-e2e01")
        defer { workspace.cleanup() }

        let epgURL = loaded.resolvedEPGURL ?? RealPlaylistE2EConfiguration.placeholderEPGURL
        let profileInput = SourceProfileInput(
            name: "E2E 本地验收源",
            m3uURLString: loaded.resolvedM3UURL.absoluteString,
            epgURLString: epgURL.absoluteString,
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )
        let validatedInput = try profileInput.validated()

        // 1. 首次打开独立 SQLite 持久化存储，通过真实 RefreshCoordinator + URLSessionBoundedDownloader 刷新播放列表
        let profileID: UUID
        let persistedChannelCount: Int
        let firstChannelID: String
        let lastChannelID: String
        let groupCount: Int
        let duplicateCollapsedCount: Int
        let categoryCounts: [String: Int]
        let hasEmbeddedEPG = loaded.resolvedEPGURL != nil

        do {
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

            let createdProfile = try await store.createProfile(validatedInput, now: Date())
            profileID = createdProfile.id

            let outcomes = await coordinator.refresh(
                profileID: profileID,
                resources: [.playlist],
                trigger: .manual
            )
            XCTAssertEqual(outcomes.count, 1)
            let playlistOutcome = try XCTUnwrap(outcomes.first)
            XCTAssertTrue(
                playlistOutcome.succeeded,
                "真实播放列表刷新失败：\(playlistOutcome.message ?? "unknown")"
            )

            let appModel = AppModel(
                repository: store,
                refresh: { id, resources, trigger in
                    await coordinator.refresh(profileID: id, resources: resources, trigger: trigger)
                },
                libraryChanges: libraryChanges
            )
            let reloadOK = await appModel.reload()
            XCTAssertTrue(reloadOK, "AppModel 首次读取资料库失败")
            XCTAssertNil(appModel.alertMessage, "加载真实播放列表后不应产生错误弹窗")
            XCTAssertFalse(appModel.isLoading)
            XCTAssertEqual(appModel.activeProfile?.id, profileID)
            XCTAssertEqual(appModel.activeProfile?.m3uStatus.state, .succeeded)
            XCTAssertGreaterThan(appModel.channels.count, 0, "解析结果不应为空")

            // 验证 URL 去重与 order 连续性
            let uniqueIDs = Set(appModel.channels.map(\.id))
            XCTAssertEqual(uniqueIDs.count, appModel.channels.count, "持久化频道存在重复 ID")
            for (expectedOrder, channel) in appModel.channels.enumerated() {
                XCTAssertEqual(channel.order, expectedOrder, "频道序号不连续")
            }
            duplicateCollapsedCount = max(0, loaded.rawEXTINFCount - appModel.channels.count)

            // 验证真实多分组呈现
            let groupedSections = ChannelSectionBuilder.sections(
                channels: appModel.channels,
                grouping: .playlistGroups
            )
            let flatSections = ChannelSectionBuilder.sections(
                channels: appModel.channels,
                grouping: .playlistOrder
            )
            XCTAssertEqual(flatSections.count, 1)
            XCTAssertEqual(flatSections.first?.channels.count, appModel.channels.count)
            XCTAssertEqual(
                groupedSections.reduce(0) { $0 + $1.channels.count },
                appModel.channels.count,
                "按分组归类后频道总数必须守恒"
            )
            groupCount = groupedSections.count

            // 验证脱敏契约：带查询串的真实流地址不得在 RedactedURL 或 PlaybackRequest.description 中泄漏查询参数
            if let queryChannel = appModel.channels.first(where: { $0.streamURL.query?.isEmpty == false }) {
                let redacted = RedactedURL.string(queryChannel.streamURL)
                XCTAssertFalse(redacted.contains("?"), "RedactedURL 未剥离查询参数")
                let request = PlaybackRequest(channel: queryChannel)
                XCTAssertFalse(
                    E2ERedaction.leaksSensitiveTokens(in: request.description, from: queryChannel.streamURL),
                    "PlaybackRequest.description 意外暴露了敏感主机或查询参数"
                )
            }

            // 写入一条手动 EPG 映射，用于验证跨重启持久化
            let first = try XCTUnwrap(appModel.channels.first)
            let last = try XCTUnwrap(appModel.channels.last)
            firstChannelID = first.id
            lastChannelID = last.id
            persistedChannelCount = appModel.channels.count
            try await store.setManualMapping(
                profileID: profileID,
                channelID: firstChannelID,
                xmltvChannelID: "e2e-restart-sentinel"
            )

            let classified = E2EStreamClassifier.classifyAll(appModel.channels)
            categoryCounts = E2EStreamClassifier.categoryCounts(classified)
        }

        // 2. 彻底释放首个容器，在同一临时 SQLite 文件上重新打开，验证跨重启持久化完整性
        do {
            let (reopenedContainer, reopenedStore) = try workspace.makePersistentStore()
            _ = reopenedContainer
            let profiles = try await reopenedStore.profiles()
            XCTAssertEqual(profiles.count, 1, "重启后源配置数量不匹配")
            let active = try await reopenedStore.activeProfile()
            XCTAssertEqual(active?.id, profileID, "重启后激活源 ID 丢失")
            XCTAssertEqual(active?.m3uStatus.state, .succeeded, "重启后播放列表刷新状态丢失")

            let reopenedChannels = try await reopenedStore.channels(profileID: profileID)
            XCTAssertEqual(reopenedChannels.count, persistedChannelCount, "重启后频道数量不一致")
            XCTAssertEqual(reopenedChannels.first?.id, firstChannelID, "重启后首个频道顺序漂移")
            XCTAssertEqual(reopenedChannels.last?.id, lastChannelID, "重启后末尾频道顺序漂移")

            let restoredMapping = try await reopenedStore.manualMapping(
                profileID: profileID,
                channelID: firstChannelID
            )
            XCTAssertEqual(restoredMapping?.xmltvChannelID, "e2e-restart-sentinel", "重启后手动 EPG 映射丢失")
        }

        let elapsed = E2EPlaylistLoader.durationSeconds(since: started)
        var metrics: [String: String] = [
            "source_origin": config.sourceOriginLabel,
            "playlist_bytes": "\(loaded.rawData.count)",
            "download_seconds": String(format: "%.3f", loaded.downloadElapsedSeconds),
            "raw_extinf_count": "\(loaded.rawEXTINFCount)",
            "persisted_channels": "\(persistedChannelCount)",
            "duplicate_urls_collapsed": "\(duplicateCollapsedCount)",
            "group_count": "\(groupCount)",
            "embedded_epg_discovered": hasEmbeddedEPG ? "true" : "false",
            "sqlite_restart_verified": "true",
        ]
        for (key, value) in categoryCounts.sorted(by: { $0.key < $1.key }) {
            metrics["category_\(key)"] = "\(value)"
        }
        var notes: [String] = []
        if hasEmbeddedEPG && config.explicitEPGURL == nil {
            notes.append("检测到播放列表头部携带内嵌 EPG 地址（x-tvg-url/url-tvg）；当前 M3UParser 未自动提取该头字段，E2E 测试已按配置自动补采用于 E2E02 验证。")
        }
        E2EReportRecorder.shared.record(
            suite: "E2E01_PlaylistDownloadParseAndPersistenceTests",
            testCase: "testRealPlaylistDownloadParseGroupingAndSQLiteRestartPersistence",
            status: "passed",
            durationSeconds: elapsed,
            metrics: metrics,
            notes: notes
        )
    }
}
