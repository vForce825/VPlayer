// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AppKit
import Foundation
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class E2E06_ErrorUnreachableAndUnsupportedProtocolTests: XCTestCase {
    func testUnsupportedProtocolChannelRejectedCleanlyByPolicyAppModelAndDemuxer() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        guard config.sampling.enableErrorAndProtocolCheck else {
            throw XCTSkip("配置已禁用异常协议与错误收敛验证。")
        }
        let started = ContinuousClock.now

        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let dependencies = AppDependencies.acceptance()
        let model = AppModel(
            repository: dependencies.repository,
            refresh: dependencies.refresh,
            libraryChanges: dependencies.libraryChanges
        )
        let epgURL = loaded.resolvedEPGURL ?? RealPlaylistE2EConfiguration.placeholderEPGURL
        let profile = try await dependencies.repository.createProfile(
            try SourceProfileInput(
                name: "E2E 协议校验源",
                m3uURLString: loaded.resolvedM3UURL.absoluteString,
                epgURLString: epgURL.absoluteString,
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated(),
            now: Date()
        )
        _ = await dependencies.refresh(profile.id, [.playlist], .manual)
        let reloadedInitial = await model.reload()
        XCTAssertTrue(reloadedInitial)

        let realUnsupported = model.channels.first {
            if case .rejected = StreamProtocolPolicy.evaluate($0.streamURL) { return true }
            return false
        }
        let usedRealChannel: Bool
        let targetChannel: Channel
        if let realUnsupported {
            usedRealChannel = true
            targetChannel = realUnsupported
        } else {
            usedRealChannel = false
            // 若某用户源全为 HTTP/HTTPS，则补充一条合成 RTMP 频道以保证协议拒绝链路必测。
            let synthetic = Channel(
                sourceProfileID: profile.id,
                displayName: "E2E 合成不支持协议频道",
                streamURL: URL(string: "rtmp://example.invalid/live/stream")!,
                tvgID: nil,
                tvgName: nil,
                logoURL: nil,
                groupTitle: "E2E",
                attributes: [:],
                order: model.channels.count
            )
            try await dependencies.repository.installPlaylist(
                profileID: profile.id,
                channels: model.channels + [synthetic],
                fetchedAt: Date()
            )
            let reloadedSynthetic = await model.reload()
            XCTAssertTrue(reloadedSynthetic)
            targetChannel = try XCTUnwrap(model.channels.first { $0.id == synthetic.id })
        }

        let scheme = targetChannel.streamURL.scheme?.lowercased() ?? "unknown"
        let decision = StreamProtocolPolicy.evaluate(targetChannel.streamURL)
        guard case let .rejected(rejection) = decision else {
            XCTFail("预期非 HTTP/HTTPS 协议被 StreamProtocolPolicy 拒绝")
            return
        }

        model.select(channel: targetChannel)
        XCTAssertNil(model.presentedPlaybackRequest, "不支持协议的频道不应创建播放请求")
        XCTAssertEqual(model.alertTitle, "无法播放")
        XCTAssertEqual(model.alertMessage, rejection.userMessage)
        XCTAssertFalse(
            E2ERedaction.leaksSensitiveTokens(in: model.alertMessage ?? "", from: targetChannel.streamURL),
            "协议拒绝弹窗不应暴露原始 URL"
        )

        // 同时验证底层 FFmpegDemuxer 自身协议白名单立即拒绝
        let demuxer = FFmpegDemuxer()
        XCTAssertThrowsError(try demuxer.start(url: targetChannel.streamURL) { _ in }) { error in
            XCTAssertEqual(error as? PlaybackCoreError, .unsupportedProtocol(scheme))
        }

        E2EReportRecorder.shared.record(
            suite: "E2E06_ErrorUnreachableAndUnsupportedProtocolTests",
            testCase: "testUnsupportedProtocolChannelRejectedCleanlyByPolicyAppModelAndDemuxer",
            status: "passed",
            durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
            metrics: [
                "used_real_playlist_channel": usedRealChannel ? "true" : "false",
                "rejected_scheme": scheme,
                "demuxer_rejected": "true",
            ]
        )
    }

    func testUnreachableOr403ChannelFailsFastWithoutLeakingURLAndRecoversOnNextChannel() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        guard config.sampling.enableErrorAndProtocolCheck else {
            throw XCTSkip("配置已禁用异常频道收敛与恢复验证。")
        }
        let started = ContinuousClock.now

        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let classified = E2EStreamClassifier.classifyAll(loaded.channels)

        // 1. 优先从真实播放列表中选取实测 403/不可达频道；若当前列表全部在线，则使用确定性回环 404 端点兜底。
        let failingProbe = await E2EStreamClassifier.findFailingHTTPChannel(
            in: classified,
            overrideIndex: config.channelOverrides.unreachableIndex,
            maxProbeCount: config.sampling.maxProbeCandidatesPerCategory
        )
        var fallbackServer: E2ELoopbackHTTPServer?
        defer { fallbackServer?.stop() }

        let failingChannel: Channel
        let failingTag: String
        let failingOrigin: String
        if let failingProbe {
            failingChannel = failingProbe.candidate.channel
            failingTag = failingProbe.candidate.opaqueTag
            failingOrigin = "real-playlist(\(failingProbe.precheck.summaryLabel))"
        } else {
            let server = try E2ELoopbackHTTPServer(routes: [:])
            fallbackServer = server
            failingChannel = Channel(
                sourceProfileID: UUID(),
                displayName: "E2E 回环 404 频道",
                streamURL: server.url(for: "/missing-live-channel.m3u8"),
                tvgID: nil,
                tvgName: nil,
                logoURL: nil,
                groupTitle: "E2E",
                attributes: [:],
                order: 0
            )
            failingTag = "loopback-404#0"
            failingOrigin = "synthetic-loopback-404"
        }

        // 2. 在共享同一个真实 PlaybackController 的 MacApplicationState 上先播异常频道，再切回健康频道验证状态机自愈
        let dependencies = AppDependencies.acceptance()
        let state = MacApplicationState(dependenciesForTesting: dependencies)
        defer {
            Task { @MainActor in
                await state.shutdown()
            }
        }
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }

        let failStarted = ContinuousClock.now
        let failingRequest = PlaybackRequest(channel: failingChannel)
        state.replaceSession(for: failingRequest)
        try await E2EPlaybackHarness.waitUntil(
            "异常频道 \(failingTag) 收敛到失败态",
            timeoutSeconds: config.timeouts.errorFailureSeconds
        ) {
            guard let session = state.session, session.model.request.id == failingRequest.id else { return false }
            if window.contentViewController !== session.host {
                window.contentViewController = session.host
            }
            if case .failed = session.model.state { return true }
            if case .playing = session.model.state { return true }
            return false
        }
        let failSeconds = E2EPlaylistLoader.durationSeconds(since: failStarted)

        let failedState = try XCTUnwrap(state.session?.model.state)
        guard case let .failed(failure) = failedState else {
            XCTFail("异常频道 \(failingTag) 未收敛到 .failed，当前状态=\(E2EPlaybackHarness.sanitizedStateSummary(failedState))")
            await state.shutdown()
            return
        }
        XCTAssertFalse(failure.code.isEmpty, "失败错误码不应为空")
        XCTAssertFalse(failure.headlineMessage.isEmpty, "失败提示文案不应为空")
        XCTAssertFalse(
            E2ERedaction.leaksSensitiveTokens(in: failure.userMessage, from: failingChannel.streamURL),
            "播放失败提示中意外包含原始主机名或查询参数"
        )

        // 3. 验证失败后立即切换到健康可播频道能够完全恢复
        let healthySelection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.httpUdpxyTS, .httpsHLS, .httpHLS, .uhd4KTS],
            overrideIndex: config.channelOverrides.interlacedIndex,
            maxProbeCount: config.sampling.maxProbeCandidatesPerCategory
        )
        var recoveredHealthy = false
        var recoveryTag = "none"
        var recoverySeconds = 0.0
        if let healthy = healthySelection.selected {
            recoveryTag = healthy.opaqueTag
            let recoveryStart = ContinuousClock.now
            let healthyRequest = PlaybackRequest(channel: healthy.channel)
            state.replaceSession(for: healthyRequest)
            try await E2EPlaybackHarness.waitUntil(
                "失败后切回健康频道 \(healthy.opaqueTag) 恢复播放",
                timeoutSeconds: config.timeouts.streamStartupSeconds
            ) {
                guard let session = state.session, session.model.request.id == healthyRequest.id else { return false }
                if window.contentViewController !== session.host {
                    window.contentViewController = session.host
                }
                if case .playing = session.model.state { return true }
                if case .failed = session.model.state { return true }
                return false
            }
            recoverySeconds = E2EPlaylistLoader.durationSeconds(since: recoveryStart)
            if case let .failed(recoveryFailure) = state.session?.model.state {
                XCTFail("失败后切回健康频道 \(healthy.opaqueTag) 仍失败：code=\(recoveryFailure.code)")
            } else {
                try await Task.sleep(for: .seconds(1))
                let rawSnapshot = await dependencies.playbackMetricsProvider(.seconds(2))
                let snapshot = try XCTUnwrap(rawSnapshot)
                XCTAssertTrue(snapshot.readinessOpen, "恢复后门控未开启")
                XCTAssertTrue(snapshot.audioReady, "恢复后音频未就绪")
                recoveredHealthy = true
            }
        }

        await state.shutdown()
        XCTAssertNil(state.session)

        E2EReportRecorder.shared.record(
            suite: "E2E06_ErrorUnreachableAndUnsupportedProtocolTests",
            testCase: "testUnreachableOr403ChannelFailsFastWithoutLeakingURLAndRecoversOnNextChannel",
            status: "passed",
            durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
            metrics: [
                "failing_tag": failingTag,
                "failing_origin": failingOrigin,
                "failure_code": failure.code,
                "failure_converge_seconds": String(format: "%.3f", failSeconds),
                "url_leak_detected": "false",
                "recovered_channel": recoveryTag,
                "recovered_playing": recoveredHealthy ? "true" : "no-healthy-candidate",
                "recovery_seconds": String(format: "%.3f", recoverySeconds),
            ]
        )
    }
}
