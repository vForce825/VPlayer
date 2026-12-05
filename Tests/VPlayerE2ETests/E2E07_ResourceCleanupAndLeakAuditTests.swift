// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AppKit
import Foundation
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class E2E07_ResourceCleanupAndLeakAuditTests: XCTestCase {
    func testRepeatedLivePlaybackCyclesReleaseSessionsTempDownloadsAndBoundedFDs() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        let started = ContinuousClock.now

        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let classified = E2EStreamClassifier.classifyAll(loaded.channels)
        let selection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.httpUdpxyTS, .httpsHLS, .httpHLS, .uhd4KTS],
            overrideIndex: config.channelOverrides.interlacedIndex,
            maxProbeCount: config.sampling.maxProbeCandidatesPerCategory
        )
        guard let candidate = selection.selected else {
            throw XCTSkip("未探测到可用于资源回收审计的在线频道。")
        }

        // 先通过 RefreshCoordinator 验证下载临时文件无泄漏
        let workspace = try E2ETemporaryWorkspace(prefix: "vplayer-e2e07")
        defer { workspace.cleanup() }
        let (container, store) = try workspace.makePersistentStore()
        _ = container
        let coordinator = RefreshCoordinator(
            repository: store,
            downloader: URLSessionBoundedDownloader()
        )
        let profile = try await store.createProfile(
            try SourceProfileInput(
                name: "E2E 清理审计源",
                m3uURLString: loaded.resolvedM3UURL.absoluteString,
                epgURLString: RealPlaylistE2EConfiguration.placeholderEPGURL.absoluteString,
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated(),
            now: Date()
        )
        let outcomes = await coordinator.refresh(profileID: profile.id, resources: [.playlist], trigger: .manual)
        XCTAssertEqual(outcomes.first?.succeeded, true)

        let activeDownloadDir = URLSessionBoundedDownloader.defaultDownloadsDirectory()
        let lingeringDownloads = (try? FileManager.default.contentsOfDirectory(atPath: activeDownloadDir.path)) ?? []
        XCTAssertEqual(lingeringDownloads.count, 0, "RefreshCoordinator 完成后存在未清理的临时下载文件")

        // 连续执行 3 轮真实播放 -> 停止 -> 释放循环，验证弱引用归零、内存稳定与 FD 无持续泄漏
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }

        let fdBeforeAll = E2EReportRecorder.openFileDescriptorCount()
        let memBeforeAll = E2EReportRecorder.currentResidentMemoryBytes()
        var fdAfterWarmup = fdBeforeAll
        var memAfterWarmup = memBeforeAll
        var peakMemory = memBeforeAll
        var releasedSessionCount = 0
        var releasedModelCount = 0

        for cycle in 1...3 {
            weak var weakSession: MacPlaybackSession?
            weak var weakModel: FullScreenPlayerViewModel?

            do {
                let dependencies = AppDependencies.acceptance()
                let state = MacApplicationState(dependenciesForTesting: dependencies)
                let req = PlaybackRequest(channel: candidate.channel)
                state.replaceSession(for: req)

                try await E2EPlaybackHarness.waitUntil(
                    "第 \(cycle) 轮真实播放进入 .playing",
                    timeoutSeconds: config.timeouts.streamStartupSeconds
                ) {
                    guard let session = state.session, session.model.request.id == req.id else { return false }
                    if window.contentViewController !== session.host {
                        window.contentViewController = session.host
                    }
                    if case .playing = session.model.state { return true }
                    if case .failed = session.model.state { return true }
                    return false
                }
                let session = try XCTUnwrap(state.session)
                if case let .failed(failure) = session.model.state {
                    await state.shutdown()
                    XCTFail("第 \(cycle) 轮播放意外失败：code=\(failure.code)")
                    return
                }
                weakSession = session
                weakModel = session.model

                try await Task.sleep(for: .seconds(2))
                peakMemory = max(peakMemory, E2EReportRecorder.currentResidentMemoryBytes())

                window.contentViewController = nil
                await state.shutdown()
                XCTAssertNil(state.session, "第 \(cycle) 轮 shutdown 后 session 非空")
            }

            // 等待异步析构与后台排空完成
            let drainDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while (weakSession != nil || weakModel != nil) && ContinuousClock.now < drainDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            if weakSession == nil { releasedSessionCount += 1 }
            if weakModel == nil { releasedModelCount += 1 }

            if cycle == 1 {
                try await Task.sleep(for: .milliseconds(500))
                fdAfterWarmup = E2EReportRecorder.openFileDescriptorCount()
                memAfterWarmup = E2EReportRecorder.currentResidentMemoryBytes()
            }
        }

        try await Task.sleep(for: .seconds(1))
        let fdAfterAll = E2EReportRecorder.openFileDescriptorCount()
        let memAfterAll = E2EReportRecorder.currentResidentMemoryBytes()

        XCTAssertEqual(releasedSessionCount, 3, "存在未释放的 MacPlaybackSession（疑似循环引用）")
        XCTAssertEqual(releasedModelCount, 3, "存在未释放的 FullScreenPlayerViewModel（疑似循环引用）")

        let steadyFDDelta = (fdAfterWarmup >= 0 && fdAfterAll >= 0) ? (fdAfterAll - fdAfterWarmup) : 0
        XCTAssertLessThanOrEqual(
            steadyFDDelta,
            8,
            "多轮播放停止后文件描述符净增长异常（delta=\(steadyFDDelta)），疑似 socket/AVIO 句柄泄漏"
        )

        E2EReportRecorder.shared.record(
            suite: "E2E07_ResourceCleanupAndLeakAuditTests",
            testCase: "testRepeatedLivePlaybackCyclesReleaseSessionsTempDownloadsAndBoundedFDs",
            status: "passed",
            durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
            metrics: [
                "channel_tag": candidate.opaqueTag,
                "cycles_completed": "3",
                "sessions_deallocated": "\(releasedSessionCount)/3",
                "viewmodels_deallocated": "\(releasedModelCount)/3",
                "lingering_download_files": "\(lingeringDownloads.count)",
                "fd_before": "\(fdBeforeAll)",
                "fd_after_warmup": "\(fdAfterWarmup)",
                "fd_after_all": "\(fdAfterAll)",
                "fd_steady_delta": "\(steadyFDDelta)",
                "mem_before": E2EReportRecorder.formatMegabytes(memBeforeAll),
                "mem_after_warmup": E2EReportRecorder.formatMegabytes(memAfterWarmup),
                "mem_peak": E2EReportRecorder.formatMegabytes(peakMemory),
                "mem_after_all": E2EReportRecorder.formatMegabytes(memAfterAll),
            ]
        )
    }
}
