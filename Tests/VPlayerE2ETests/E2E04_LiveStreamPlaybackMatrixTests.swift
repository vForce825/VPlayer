// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class E2E04_LiveStreamPlaybackMatrixTests: XCTestCase {
    func testInterlacedOrStandardMPEGTSLivePlaybackAndYADIF() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        guard config.sampling.enableInterlacedYADIFCheck else {
            throw XCTSkip("配置已禁用隔行/MPEG-TS 播放矩阵验证。")
        }
        let started = ContinuousClock.now
        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let classified = E2EStreamClassifier.classifyAll(loaded.channels)
        let selection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.httpUdpxyTS, .otherHTTP],
            overrideIndex: config.channelOverrides.interlacedIndex,
            maxProbeCount: config.sampling.maxProbeCandidatesPerCategory,
            preferredPayloadKinds: [.mpegTS]
        )

        guard let candidate = selection.selected else {
            let reason = "未探测到可用的 HTTP MPEG-TS 候选流（探测 \(selection.probedCount) 路，上游摘要：\(selection.failureSummaries.joined(separator: "; "))）"
            E2EReportRecorder.shared.record(
                suite: "E2E04_LiveStreamPlaybackMatrixTests",
                testCase: "testInterlacedOrStandardMPEGTSLivePlaybackAndYADIF",
                status: config.failOnCategoryUnavailable ? "failed" : "skipped",
                durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
                notes: [reason]
            )
            if config.failOnCategoryUnavailable {
                XCTFail(reason)
                return
            }
            throw XCTSkip(reason)
        }

        let observation = try await E2EPlaybackHarness.playAndVerifySteady(
            channel: candidate.channel,
            tag: candidate.opaqueTag,
            startupTimeoutSeconds: config.timeouts.streamStartupSeconds,
            steadyDurationSeconds: config.timeouts.steadyPlaybackSeconds,
            expectInterlacedYADIFIfInterlaced: true
        )

        recordPlaybackObservation(
            testCase: "testInterlacedOrStandardMPEGTSLivePlaybackAndYADIF",
            started: started,
            precheck: selection.precheck,
            observation: observation
        )
    }

    func testUHD4KHEVCLivePlaybackAndMemoryCeiling() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        guard config.sampling.enable4KHEVCCheck else {
            throw XCTSkip("配置已禁用 4K HEVC 播放矩阵验证。")
        }
        let started = ContinuousClock.now
        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let classified = E2EStreamClassifier.classifyAll(loaded.channels)
        let selection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.uhd4KTS],
            overrideIndex: config.channelOverrides.uhd4kIndex,
            maxProbeCount: config.sampling.maxProbeCandidatesPerCategory
        )

        guard let candidate = selection.selected else {
            let reason = "播放列表中未探测到可用的 4K/UHD 候选流（探测 \(selection.probedCount) 路）"
            E2EReportRecorder.shared.record(
                suite: "E2E04_LiveStreamPlaybackMatrixTests",
                testCase: "testUHD4KHEVCLivePlaybackAndMemoryCeiling",
                status: config.failOnCategoryUnavailable ? "failed" : "skipped",
                durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
                notes: [reason]
            )
            if config.failOnCategoryUnavailable {
                XCTFail(reason)
                return
            }
            throw XCTSkip(reason)
        }

        let observation = try await E2EPlaybackHarness.playAndVerifySteady(
            channel: candidate.channel,
            tag: candidate.opaqueTag,
            startupTimeoutSeconds: config.timeouts.streamStartupSeconds,
            steadyDurationSeconds: config.timeouts.steadyPlaybackSeconds,
            minimumWidth: 3_840,
            expectInterlacedYADIFIfInterlaced: false
        )

        // 4K 10-bit 播放的内存占用应受限（防解码池或帧队列无界增长；放宽至 1.5 GiB 以避免误报）
        XCTAssertLessThan(
            observation.snapshotEnd.residentMemoryBytes,
            1_536 * 1_024 * 1_024,
            "\(candidate.opaqueTag) 4K 播放期间常驻内存超过安全阈值"
        )

        recordPlaybackObservation(
            testCase: "testUHD4KHEVCLivePlaybackAndMemoryCeiling",
            started: started,
            precheck: selection.precheck,
            observation: observation
        )
    }

    func testHTTPAndHTTPSHLSLivePlayback() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        guard config.sampling.enableHLSCheck else {
            throw XCTSkip("配置已禁用 HLS 播放矩阵验证。")
        }
        let started = ContinuousClock.now
        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let classified = E2EStreamClassifier.classifyAll(loaded.channels)

        // 分别探测 HTTP HLS 与 HTTPS HLS（两者各自独立验证，避免一路失败掩盖另一路观测结果）
        let httpsSelection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.httpsHLS],
            overrideIndex: config.channelOverrides.hlsIndex,
            maxProbeCount: config.sampling.maxProbeCandidatesPerCategory + 2,
            preferredPayloadKinds: [.hlsMaster, .hlsMedia]
        )
        let httpSelection = await E2EStreamClassifier.findPlayableCandidate(
            in: classified,
            matching: [.httpHLS],
            overrideIndex: nil,
            maxProbeCount: config.sampling.maxProbeCandidatesPerCategory,
            preferredPayloadKinds: [.hlsMedia, .hlsMaster]
        )

        let targets = [httpsSelection, httpSelection].compactMap { sel -> (E2EClassifiedChannel, E2EHTTPPrecheckResult?)? in
            guard let candidate = sel.selected else { return nil }
            return (candidate, sel.precheck)
        }

        guard !targets.isEmpty else {
            let reason = "未探测到可用的 HTTP/HTTPS HLS 候选流"
            E2EReportRecorder.shared.record(
                suite: "E2E04_LiveStreamPlaybackMatrixTests",
                testCase: "testHTTPAndHTTPSHLSLivePlayback",
                status: config.failOnCategoryUnavailable ? "failed" : "skipped",
                durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
                notes: [reason]
            )
            if config.failOnCategoryUnavailable {
                XCTFail(reason)
                return
            }
            throw XCTSkip(reason)
        }

        var failures: [String] = []
        for (candidate, precheck) in targets {
            let targetStarted = ContinuousClock.now
            do {
                let observation = try await E2EPlaybackHarness.playAndVerifySteady(
                    channel: candidate.channel,
                    tag: candidate.opaqueTag,
                    startupTimeoutSeconds: config.timeouts.streamStartupSeconds,
                    steadyDurationSeconds: config.timeouts.steadyPlaybackSeconds,
                    expectInterlacedYADIFIfInterlaced: true
                )
                recordPlaybackObservation(
                    testCase: "testHTTPAndHTTPSHLSLivePlayback[\(candidate.category.rawValue)]",
                    started: targetStarted,
                    precheck: precheck,
                    observation: observation
                )
            } catch {
                let summary = error.localizedDescription
                var metrics: [String: String] = [
                    "channel_tag": candidate.opaqueTag,
                    "precheck": precheck?.summaryLabel ?? "none",
                ]
                if case let E2EHarnessError.playbackFailed(_, code, diagnosticCode, diagnosticDetail, _) = error {
                    metrics["failure_code"] = code
                    if let diagnosticCode { metrics["diagnostic_code"] = diagnosticCode }
                    if let diagnosticDetail { metrics["diagnostic_detail"] = diagnosticDetail }
                }
                E2EReportRecorder.shared.record(
                    suite: "E2E04_LiveStreamPlaybackMatrixTests",
                    testCase: "testHTTPAndHTTPSHLSLivePlayback[\(candidate.category.rawValue)]",
                    status: "failed",
                    durationSeconds: E2EPlaylistLoader.durationSeconds(since: targetStarted),
                    metrics: metrics,
                    notes: [summary]
                )
                failures.append("\(candidate.opaqueTag): \(summary)")
            }
        }
        if !failures.isEmpty {
            XCTFail("HLS 播放矩阵存在失败项：\(failures.joined(separator: " | "))")
        }
    }

    private func recordPlaybackObservation(
        testCase: String,
        started: ContinuousClock.Instant,
        precheck: E2EHTTPPrecheckResult?,
        observation: E2EPlaybackObservation
    ) {
        let end = observation.snapshotEnd
        var metrics: [String: String] = [
            "channel_tag": observation.channelTag,
            "precheck": precheck?.summaryLabel ?? "none",
            "startup_seconds": String(format: "%.3f", observation.startupSeconds),
            "scan_type": end.scanType,
            "active_route": end.activeRoute,
            "decoder_cb_per_sec": String(format: "%.1f", end.decoderCallbacksPerSecond),
            "yadif_dispatches": "\(end.yadifKernelDispatchCount)",
            "demux_packet_delta": "\(observation.demuxPacketDelta)",
            "video_decode_delta": "\(observation.videoDecodeSubmissionDelta)",
            "audio_sample_delta": "\(observation.audioSampleDelta)",
            "audio_codec": end.audioActiveCodec.map { "\($0)" } ?? "unknown",
            "audio_route": end.audioRoute,
            "dropped_video_frames": "\(end.droppedVideoFrames)",
            "last_video_decode_failure": end.lastVideoDecodeFailure ?? "none",
            "video_pts_advance_s": observation.videoPTSAdvanceSeconds.map { String(format: "%.2f", $0) } ?? "nil",
            "clock_advance_s": observation.clockAdvanceSeconds.map { String(format: "%.2f", $0) } ?? "nil",
            "resident_memory": E2EReportRecorder.formatMegabytes(end.residentMemoryBytes),
            "resident_memory_after_stop": E2EReportRecorder.formatMegabytes(observation.residentMemoryAfterStopBytes),
        ]
        if let info = observation.mediaInformation {
            metrics["resolution"] = "\(info.width)x\(info.height)"
            metrics["media_scan_mode"] = info.scanMode.map { "\($0)" } ?? "unknown"
            if let outFPS = info.outputFrameRate {
                metrics["output_fps"] = String(format: "%.1f", outFPS)
            }
        }
        E2EReportRecorder.shared.record(
            suite: "E2E04_LiveStreamPlaybackMatrixTests",
            testCase: testCase,
            status: "passed",
            durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
            metrics: metrics
        )
    }
}
