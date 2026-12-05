// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AppKit
import Foundation
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

struct E2EPlaybackObservation: Sendable {
    let channelTag: String
    let startupSeconds: Double
    let snapshotStart: PlaybackMetricsSnapshot
    let snapshotEnd: PlaybackMetricsSnapshot
    let mediaInformation: PlaybackMediaInformation?
    let residentMemoryAfterStopBytes: UInt64

    var videoPTSAdvanceSeconds: Double? {
        guard let a = snapshotStart.videoLatestPTSSeconds,
              let b = snapshotEnd.videoLatestPTSSeconds else { return nil }
        return b - a
    }

    var clockAdvanceSeconds: Double? {
        guard let a = snapshotStart.clockTimeSeconds,
              let b = snapshotEnd.clockTimeSeconds else { return nil }
        return b - a
    }

    var demuxPacketDelta: UInt64 {
        snapshotEnd.demuxPacketCount >= snapshotStart.demuxPacketCount
            ? snapshotEnd.demuxPacketCount - snapshotStart.demuxPacketCount
            : 0
    }

    var videoDecodeSubmissionDelta: UInt64 {
        snapshotEnd.videoDecodeSubmissionCount >= snapshotStart.videoDecodeSubmissionCount
            ? snapshotEnd.videoDecodeSubmissionCount - snapshotStart.videoDecodeSubmissionCount
            : 0
    }

    var audioSampleDelta: UInt64 {
        snapshotEnd.audioSampleCount >= snapshotStart.audioSampleCount
            ? snapshotEnd.audioSampleCount - snapshotStart.audioSampleCount
            : 0
    }
}

@MainActor
final class E2EPlaybackHarness {
    static func waitUntil(
        _ description: String,
        timeoutSeconds: Double,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(max(0.5, timeoutSeconds) * 1_000)))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw E2EHarnessError.timedOut(description: description, timeoutSeconds: timeoutSeconds)
    }

    static func playAndVerifySteady(
        channel: Channel,
        tag: String,
        startupTimeoutSeconds: Double,
        steadyDurationSeconds: Double,
        minimumWidth: Int32? = nil,
        expectInterlacedYADIFIfInterlaced: Bool = true
    ) async throws -> E2EPlaybackObservation {
        _ = NSApplication.shared
        let engine = PlaybackController()
        let request = PlaybackRequest(channel: channel)
        let mount = PlaybackPresentationHostMount()
        let host = PlaybackPresentationHostController()
        mount.connect(to: host)
        let suiteName = "com.vplayer.e2e.playback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationController: engine,
            presentationStreamProvider: { try await engine.presentations() },
            presentationMount: mount,
            mediaInformationProvider: { await engine.playbackMediaInformation() },
            settings: PlaybackSettingsStore(defaults: defaults)
        )
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = host
        defer { window.orderOut(nil) }

        let startInstant = ContinuousClock.now
        model.start()

        do {
            try await waitUntil("频道 \(tag) 进入播放状态", timeoutSeconds: startupTimeoutSeconds) {
                switch model.state {
                case .playing:
                    return true
                case .failed:
                    return true
                default:
                    return false
                }
            }
            if case let .failed(failure) = model.state {
                throw E2EHarnessError.playbackFailed(
                    tag: tag,
                    code: failure.code,
                    diagnosticCode: failure.diagnosticCode,
                    diagnosticDetail: failure.diagnosticDetail,
                    message: failure.headlineMessage
                )
            }
            let startupSeconds = E2EPlaylistLoader.durationSeconds(since: startInstant)

            // 稳定 1 秒后采集首份指标快照，再持续播放 steadyDurationSeconds 采集第二份，以证实画面与时钟真正推进。
            try await Task.sleep(for: .seconds(1))
            guard case .playing = model.state else {
                throw E2EHarnessError.leftPlayingEarly(tag: tag, stateSummary: sanitizedStateSummary(model.state))
            }
            let rawSnapshotStart = await engine.playbackMetricsSnapshot(window: .seconds(2))
            let snapshotStart = try XCTUnwrap(
                rawSnapshotStart,
                "\(tag) 首次播放指标快照不可用"
            )

            let holdSeconds = max(2.0, steadyDurationSeconds)
            try await Task.sleep(for: .milliseconds(Int64(holdSeconds * 1_000)))
            guard case .playing = model.state else {
                throw E2EHarnessError.leftPlayingEarly(tag: tag, stateSummary: sanitizedStateSummary(model.state))
            }
            let rawSnapshotEnd = await engine.playbackMetricsSnapshot(window: .seconds(2))
            let snapshotEnd = try XCTUnwrap(
                rawSnapshotEnd,
                "\(tag) 持续播放指标快照不可用"
            )
            let mediaInfo = model.mediaInformation

            // 核心媒体推进断言（所有断言消息严禁包含真实 URL 或频道名）
            // 注：audioRendererReady 对应 AVSampleBufferAudioRenderer.isReadyForMoreMediaData，
            // 当音频队列已充分缓冲时其值可为 false，因此以 audioReady + audioSampleCount 持续增长作为音频健康判据。
            XCTAssertTrue(snapshotEnd.readinessOpen, "\(tag) 就绪门控未保持开启")
            XCTAssertTrue(snapshotEnd.audioReady, "\(tag) 音频未就绪")
            XCTAssertGreaterThan(snapshotEnd.demuxPacketCount, snapshotStart.demuxPacketCount, "\(tag) 解复用包数未持续增长")
            XCTAssertGreaterThan(snapshotEnd.videoDecodeSubmissionCount, snapshotStart.videoDecodeSubmissionCount, "\(tag) 视频解码提交数未持续增长")
            XCTAssertGreaterThan(snapshotEnd.audioSampleCount, snapshotStart.audioSampleCount, "\(tag) 音频采样数未持续增长")
            XCTAssertGreaterThan(snapshotEnd.decoderCallbacksPerSecond, 0, "\(tag) 解码回调速率为 0")
            XCTAssertEqual(snapshotEnd.videoRendererCorruptedFrameCount, 0, "\(tag) 出现损坏渲染帧")

            // 直播中途接入开放 GOP（如 4K HEVC CRA/RASL）可能在起播首秒触发可恢复的 -12909 丢帧；
            // 稳态窗口（t1 -> t2）内不得再持续出现解码错误或高丢帧。
            let recoverableIdx = VideoDropSource.decoderRecoverable.rawValue
            let startRecoverable = snapshotStart.videoDropCountsBySource.indices.contains(recoverableIdx)
                ? snapshotStart.videoDropCountsBySource[recoverableIdx] : 0
            let endRecoverable = snapshotEnd.videoDropCountsBySource.indices.contains(recoverableIdx)
                ? snapshotEnd.videoDropCountsBySource[recoverableIdx] : 0
            let steadyRecoverableDelta = endRecoverable >= startRecoverable ? endRecoverable - startRecoverable : 0
            XCTAssertEqual(
                steadyRecoverableDelta,
                0,
                "\(tag) 稳态播放期间持续出现视频解码错误（delta=\(steadyRecoverableDelta), last=\(snapshotEnd.lastVideoDecodeFailure ?? "none")）"
            )

            if let startPTS = snapshotStart.videoLatestPTSSeconds, let endPTS = snapshotEnd.videoLatestPTSSeconds {
                XCTAssertGreaterThan(endPTS, startPTS, "\(tag) 视频最新 PTS 未推进（可能首帧卡死）")
            } else {
                XCTFail("\(tag) 缺少视频 PTS 观测值")
            }
            if let startClock = snapshotStart.clockTimeSeconds, let endClock = snapshotEnd.clockTimeSeconds {
                XCTAssertGreaterThan(endClock, startClock, "\(tag) 媒体时钟未推进")
            } else {
                XCTFail("\(tag) 缺少播放时钟观测值")
            }

            if expectInterlacedYADIFIfInterlaced && snapshotEnd.scanType == "interlaced" {
                XCTAssertGreaterThan(snapshotEnd.yadifKernelDispatchCount, 0, "\(tag) 识别为隔行流但未触发 Metal YADIF 去隔行")
            }

            if let minimumWidth {
                let info = try XCTUnwrap(mediaInfo, "\(tag) 缺少 PlaybackMediaInformation")
                XCTAssertGreaterThanOrEqual(info.width, minimumWidth, "\(tag) 实际分辨率宽度低于预期 \(minimumWidth)")
            } else if let info = mediaInfo {
                XCTAssertGreaterThan(info.width, 0, "\(tag) 媒体宽度无效")
                XCTAssertGreaterThan(info.height, 0, "\(tag) 媒体高度无效")
            }

            await model.stop()
            XCTAssertEqual(model.state, .stopped, "\(tag) 停止后状态未归位 .stopped")
            XCTAssertNil(host.mountedIdentity, "\(tag) 停止后画面宿主未卸载")
            let memoryAfterStop = E2EReportRecorder.currentResidentMemoryBytes()

            return E2EPlaybackObservation(
                channelTag: tag,
                startupSeconds: startupSeconds,
                snapshotStart: snapshotStart,
                snapshotEnd: snapshotEnd,
                mediaInformation: mediaInfo,
                residentMemoryAfterStopBytes: memoryAfterStop
            )
        } catch {
            await model.stop()
            throw error
        }
    }

    static func playExpectingFailure(
        channel: Channel,
        tag: String,
        timeoutSeconds: Double
    ) async throws -> PlaybackFailure {
        _ = NSApplication.shared
        let engine = PlaybackController()
        let request = PlaybackRequest(channel: channel)
        let mount = PlaybackPresentationHostMount()
        let host = PlaybackPresentationHostController()
        mount.connect(to: host)
        let suiteName = "com.vplayer.e2e.failure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationController: engine,
            presentationStreamProvider: { try await engine.presentations() },
            presentationMount: mount,
            mediaInformationProvider: { await engine.playbackMediaInformation() },
            settings: PlaybackSettingsStore(defaults: defaults)
        )
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = host
        defer { window.orderOut(nil) }

        model.start()
        defer {
            Task { @MainActor in
                await model.stop()
            }
        }

        try await waitUntil("异常频道 \(tag) 收敛到失败态", timeoutSeconds: timeoutSeconds) {
            switch model.state {
            case .failed, .playing:
                return true
            default:
                return false
            }
        }

        let finalState = model.state
        await model.stop()

        switch finalState {
        case let .failed(failure):
            return failure
        case .playing:
            throw E2EHarnessError.unexpectedSuccess(tag: tag)
        default:
            throw E2EHarnessError.timedOut(description: "异常频道 \(tag) 未收敛到 .failed", timeoutSeconds: timeoutSeconds)
        }
    }

    static func sanitizedStateSummary(_ state: PlaybackState) -> String {
        switch state {
        case .idle: return "idle"
        case .preparing: return "preparing"
        case .buffering: return "buffering"
        case .recovering: return "recovering"
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopped: return "stopped"
        case let .failed(failure): return "failed(\(failure.code))"
        }
    }
}

enum E2EHarnessError: LocalizedError, Sendable {
    case timedOut(description: String, timeoutSeconds: Double)
    case playbackFailed(
        tag: String,
        code: String,
        diagnosticCode: String?,
        diagnosticDetail: String?,
        message: String
    )
    case leftPlayingEarly(tag: String, stateSummary: String)
    case unexpectedSuccess(tag: String)

    var errorDescription: String? {
        switch self {
        case let .timedOut(description, timeout):
            return "\(description) 超时（>\(String(format: "%.1f", timeout))s）"
        case let .playbackFailed(tag, code, diagnosticCode, diagnosticDetail, message):
            let diag = [diagnosticCode, diagnosticDetail].compactMap { $0 }.joined(separator: " / ")
            if diag.isEmpty {
                return "频道 \(tag) 播放失败：code=\(code)，提示=\(message)"
            }
            return "频道 \(tag) 播放失败：code=\(code)，诊断=\(diag)，提示=\(message)"
        case let .leftPlayingEarly(tag, stateSummary):
            return "频道 \(tag) 未保持播放状态，当前状态=\(stateSummary)"
        case let .unexpectedSuccess(tag):
            return "预期失败的频道 \(tag) 意外进入了播放状态"
        }
    }
}
