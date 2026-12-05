// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AppKit
import Foundation
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class E2E05_PauseResumeAndChannelSwitchingTests: XCTestCase {
    func testLivePauseResumeCrossFormatSwitchAndRapidZapping() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        let started = ContinuousClock.now

        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let dependencies = AppDependencies.acceptance()
        let state = MacApplicationState(dependenciesForTesting: dependencies)
        let model = try XCTUnwrap(state.model)
        defer {
            Task { @MainActor in
                await state.shutdown()
            }
        }

        let epgURL = loaded.resolvedEPGURL ?? RealPlaylistE2EConfiguration.placeholderEPGURL
        let input = SourceProfileInput(
            name: "E2E 切台验收源",
            m3uURLString: loaded.resolvedM3UURL.absoluteString,
            epgURLString: epgURL.absoluteString,
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual
        )
        let profile = try await dependencies.repository.createProfile(try input.validated(), now: Date())
        let outcomes = await dependencies.refresh(profile.id, [.playlist], .manual)
        XCTAssertEqual(outcomes.first?.succeeded, true, "切台测试前置刷新播放列表失败")
        let reloaded = await model.reload()
        XCTAssertTrue(reloaded)

        let classified = E2EStreamClassifier.classifyAll(model.channels)
        let probeLimit = max(2, config.sampling.maxProbeCandidatesPerCategory)

        // 选出最多 3 路不同形态的真实可播频道：优先 1 路 MPEG-TS、1 路 HLS（或 4K）、1 路任意可播备选
        let firstSelection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.httpUdpxyTS, .otherHTTP],
            overrideIndex: config.channelOverrides.interlacedIndex,
            maxProbeCount: probeLimit
        )
        let firstCandidate: E2EClassifiedChannel
        if let picked = firstSelection.selected {
            firstCandidate = picked
        } else {
            let fallback = await E2EStreamClassifier.findPlayableCandidate(
                in: classified,
                matching: [.httpsHLS, .httpHLS, .uhd4KTS],
                overrideIndex: nil,
                maxProbeCount: probeLimit
            )
            guard let picked = fallback.selected else {
                throw XCTSkip("未探测到可用于暂停与切台验收的在线频道。")
            }
            firstCandidate = picked
        }

        let secondSelection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.httpsHLS, .httpHLS, .uhd4KTS, .httpUdpxyTS],
            overrideIndex: config.channelOverrides.hlsIndex,
            maxProbeCount: probeLimit + 2,
            excludingChannelIDs: [firstCandidate.channel.id]
        )
        guard let secondCandidate = secondSelection.selected else {
            throw XCTSkip("仅探测到 1 路可播频道，无法验证跨频道切换。")
        }

        let thirdSelection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.uhd4KTS, .httpUdpxyTS, .httpsHLS, .httpHLS],
            overrideIndex: nil,
            maxProbeCount: probeLimit + 2,
            excludingChannelIDs: [firstCandidate.channel.id, secondCandidate.channel.id]
        )
        let thirdCandidate = thirdSelection.selected ?? firstCandidate

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }

        // 1. 起播频道 A，验证暂停 3 秒与恢复继续推进
        model.select(channel: firstCandidate.channel)
        try await E2EPlaybackHarness.waitUntil(
            "频道 A（\(firstCandidate.opaqueTag)）进入播放态",
            timeoutSeconds: config.timeouts.streamStartupSeconds
        ) {
            guard let session = state.session,
                  session.model.request.channelID == firstCandidate.channel.id else { return false }
            if window.contentViewController !== session.host {
                window.contentViewController = session.host
            }
            if case .playing = session.model.state { return true }
            if case .failed = session.model.state { return true }
            return false
        }
        let sessionA = try XCTUnwrap(state.session)
        if case let .failed(failure) = sessionA.model.state {
            XCTFail("频道 A（\(firstCandidate.opaqueTag)）起播失败：code=\(failure.code)")
            await state.shutdown()
            return
        }

        try await Task.sleep(for: .seconds(1))
        sessionA.model.togglePause()
        try await E2EPlaybackHarness.waitUntil("频道 A 暂停", timeoutSeconds: 10) {
            sessionA.model.isPaused
        }
        try await Task.sleep(for: .seconds(3))
        sessionA.model.togglePause()
        try await E2EPlaybackHarness.waitUntil("频道 A 恢复播放", timeoutSeconds: 15) {
            if case .playing = sessionA.model.state { return true }
            return false
        }
        try await Task.sleep(for: .seconds(1))
        let rawResumeStart = await dependencies.playbackMetricsProvider(.seconds(2))
        let resumeStart = try XCTUnwrap(rawResumeStart)
        try await Task.sleep(for: .seconds(2))
        let rawResumeEnd = await dependencies.playbackMetricsProvider(.seconds(2))
        let resumeEnd = try XCTUnwrap(rawResumeEnd)
        XCTAssertTrue(resumeEnd.readinessOpen, "暂停恢复后门控未保持开启")
        XCTAssertGreaterThan(resumeEnd.demuxPacketCount, resumeStart.demuxPacketCount, "暂停恢复后未继续接收媒体包")
        if let t1 = resumeStart.clockTimeSeconds, let t2 = resumeEnd.clockTimeSeconds {
            XCTAssertGreaterThan(t2, t1, "暂停恢复后播放时钟未继续推进")
        }

        // 2. 跨格式实时切台：A -> B
        let switchStart = ContinuousClock.now
        model.select(channel: secondCandidate.channel)
        try await E2EPlaybackHarness.waitUntil(
            "跨格式切台至 B（\(secondCandidate.opaqueTag)）",
            timeoutSeconds: config.timeouts.channelSwitchSeconds
        ) {
            guard let session = state.session,
                  session.model.request.channelID == secondCandidate.channel.id else { return false }
            if window.contentViewController !== session.host {
                window.contentViewController = session.host
            }
            if case .playing = session.model.state { return true }
            if case .failed = session.model.state { return true }
            return false
        }
        let switchSeconds = E2EPlaylistLoader.durationSeconds(since: switchStart)
        let sessionB = try XCTUnwrap(state.session)
        XCTAssertTrue(sessionA.isClosing, "切台后前驱会话未标记关闭")
        XCTAssertEqual(sessionA.model.state, .stopped, "切台后前驱播放模型未停止")
        if case let .failed(failure) = sessionB.model.state {
            XCTFail("切台目标频道 B（\(secondCandidate.opaqueTag)）失败：code=\(failure.code)")
            await state.shutdown()
            return
        }
        try await Task.sleep(for: .seconds(2))
        let metricsBBaseline = await dependencies.playbackMetricsProvider(.seconds(2))
        let steadyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        var metricsB = metricsBBaseline
        var channelBFailed: PlaybackFailure?
        while ContinuousClock.now < steadyDeadline {
            if case let .failed(failure) = sessionB.model.state {
                channelBFailed = failure
                break
            }
            if let current = await dependencies.playbackMetricsProvider(.seconds(2)) {
                metricsB = current
                let baselineDemux = metricsBBaseline?.demuxPacketCount ?? 0
                let baselineAudio = metricsBBaseline?.audioSampleCount ?? 0
                let advanced = metricsBBaseline == nil
                    || (current.demuxPacketCount > baselineDemux && current.audioSampleCount > baselineAudio)
                if case .playing = sessionB.model.state,
                   current.readinessOpen,
                   current.audioReady,
                   current.decoderCallbacksPerSecond > 0,
                   advanced {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        if let failure = channelBFailed {
            XCTFail("切台后频道 B（\(secondCandidate.opaqueTag)）在稳态窗口内失败：code=\(failure.code)")
            await state.shutdown()
            return
        }
        let resolvedMetricsB = try XCTUnwrap(metricsB, "切台后频道 B 播放指标快照不可用")
        let diagB = [
            "state=\(E2EPlaybackHarness.sanitizedStateSummary(sessionB.model.state))",
            "audioRoute=\(resolvedMetricsB.audioRoute)",
            "audioCodec=\(resolvedMetricsB.audioActiveCodec.map { "\($0)" } ?? "unknown")",
            "readinessOpen=\(resolvedMetricsB.readinessOpen)",
            "audioReady=\(resolvedMetricsB.audioReady)",
            "cycle=\(resolvedMetricsB.readinessCycleID)",
            "closeReasons=\(resolvedMetricsB.readinessCloseReasonCounts)",
            "audioRecovery=\(resolvedMetricsB.audioRecoveryCount)",
            "islandSwitch=\(resolvedMetricsB.audioContinuityIslandSwitchCount)",
            "videoResync=\(resolvedMetricsB.videoResyncCount)",
            "dropped=\(resolvedMetricsB.droppedVideoFrames)",
            "lastDecodeFailure=\(resolvedMetricsB.lastVideoDecodeFailure ?? "none")",
            "demux=\(resolvedMetricsB.demuxPacketCount)",
            "audioSamples=\(resolvedMetricsB.audioSampleCount)",
            "decRate=\(String(format: "%.1f", resolvedMetricsB.decoderCallbacksPerSecond))",
        ].joined(separator: " ")
        XCTAssertTrue(resolvedMetricsB.readinessOpen, "切台后频道 B 门控未开启（\(diagB)）")
        XCTAssertTrue(resolvedMetricsB.audioReady, "切台后频道 B 音频未就绪（\(diagB)）")
        XCTAssertGreaterThan(resolvedMetricsB.decoderCallbacksPerSecond, 0, "切台后频道 B 解码回调速率为 0（\(diagB)）")
        if let baseline = metricsBBaseline {
            XCTAssertGreaterThan(
                resolvedMetricsB.demuxPacketCount,
                baseline.demuxPacketCount,
                "切台后频道 B 解复用包未继续推进（\(diagB)）"
            )
            XCTAssertGreaterThan(
                resolvedMetricsB.audioSampleCount,
                baseline.audioSampleCount,
                "切台后频道 B 音频采样未继续推进（\(diagB)）"
            )
        }
        let channelBDemuxDelta = metricsBBaseline.map {
            resolvedMetricsB.demuxPacketCount >= $0.demuxPacketCount
                ? resolvedMetricsB.demuxPacketCount - $0.demuxPacketCount : 0
        } ?? resolvedMetricsB.demuxPacketCount
        let channelBAudioSampleDelta = metricsBBaseline.map {
            resolvedMetricsB.audioSampleCount >= $0.audioSampleCount
                ? resolvedMetricsB.audioSampleCount - $0.audioSampleCount : 0
        } ?? resolvedMetricsB.audioSampleCount

        // 3. 快速连切（Zapping）：A -> B -> C，间隔 200ms，验证无崩溃、无死锁、最终稳定在 C
        let zapStart = ContinuousClock.now
        model.select(channel: firstCandidate.channel)
        try await Task.sleep(for: .milliseconds(200))
        model.select(channel: secondCandidate.channel)
        try await Task.sleep(for: .milliseconds(200))
        model.select(channel: thirdCandidate.channel)

        try await E2EPlaybackHarness.waitUntil(
            "快速连切后最终稳定在 C（\(thirdCandidate.opaqueTag)）",
            timeoutSeconds: config.timeouts.channelSwitchSeconds
        ) {
            guard let session = state.session,
                  session.model.request.channelID == thirdCandidate.channel.id else { return false }
            if window.contentViewController !== session.host {
                window.contentViewController = session.host
            }
            if case .playing = session.model.state { return true }
            if case .failed = session.model.state { return true }
            return false
        }
        let zapSeconds = E2EPlaylistLoader.durationSeconds(since: zapStart)
        let finalSession = try XCTUnwrap(state.session)
        if case let .failed(failure) = finalSession.model.state {
            XCTFail("快速连切最终频道 C（\(thirdCandidate.opaqueTag)）失败：code=\(failure.code)")
        } else {
            XCTAssertEqual(finalSession.model.request.channelID, thirdCandidate.channel.id)
        }

        await state.shutdown()
        XCTAssertNil(state.session, "shutdown 后播放会话未清空")

        let elapsed = E2EPlaylistLoader.durationSeconds(since: started)
        let recordedStatus = (testRun?.failureCount ?? 0) == 0 ? "passed" : "failed"
        E2EReportRecorder.shared.record(
            suite: "E2E05_PauseResumeAndChannelSwitchingTests",
            testCase: "testLivePauseResumeCrossFormatSwitchAndRapidZapping",
            status: recordedStatus,
            durationSeconds: elapsed,
            metrics: [
                "channel_a": firstCandidate.opaqueTag,
                "channel_b": secondCandidate.opaqueTag,
                "channel_c": thirdCandidate.opaqueTag,
                "pause_resume_verified": "true",
                "switch_a_to_b_seconds": String(format: "%.3f", switchSeconds),
                "rapid_zap_settle_seconds": String(format: "%.3f", zapSeconds),
                "channel_b_audio_route": resolvedMetricsB.audioRoute,
                "channel_b_audio_codec": resolvedMetricsB.audioActiveCodec.map { "\($0)" } ?? "unknown",
                "channel_b_readiness_cycle": "\(resolvedMetricsB.readinessCycleID)",
                "channel_b_audio_recovery": "\(resolvedMetricsB.audioRecoveryCount)",
                "channel_b_island_switch": "\(resolvedMetricsB.audioContinuityIslandSwitchCount)",
                "channel_b_video_resync": "\(resolvedMetricsB.videoResyncCount)",
                "channel_b_dropped_frames": "\(resolvedMetricsB.droppedVideoFrames)",
                "channel_b_last_decode_failure": resolvedMetricsB.lastVideoDecodeFailure ?? "none",
                "channel_b_demux_packet_delta": "\(channelBDemuxDelta)",
                "channel_b_audio_sample_delta": "\(channelBAudioSampleDelta)",
            ]
        )
    }
}
