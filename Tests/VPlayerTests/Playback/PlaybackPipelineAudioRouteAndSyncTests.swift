// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CoreMedia
import Foundation
import Metal
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

final class PlaybackPipelineAudioRouteAndSyncTests: XCTestCase, PlaybackPipelineTestSupport {
    func testSteadyLiveAudioSupplyNeverRetimesTheSharedClock() async throws {
        // 同步器在两个非零速率之间切换会让系统 audio renderer 自动清空已排队音频，
        // 实机表现为约每 30 秒一次断音。稳态供给即使低于旧补偿目标也只能保持名义速率 1。
        let virtualTime = PipelineAudioDiagnosticsClock(value: 1_000)
        let holds = ManualPipelineDelayScheduler()
        let harness = makeHarness(
            useRealCompressedAudio: true,
            audioDiagnosticsNow: virtualTime.now,
            audioSupplyHoldScheduler: holds.schedule
        )
        let generation = try await openRealAudioSupplyTimeline(harness)
        let baseline = harness.clock.snapshot()
        var observedRates: Set<Float> = []
        // 1_500 个 AAC 包约 32 秒，跨过旧策略的 30 秒观察窗口。
        _ = try await feedRealAACSupply(
            harness, generation: generation, virtualTime: virtualTime,
            firstFrame: 16, frameCount: 1_500, firstObservationTime: 1_001,
            onEachFrame: { observedRates.insert(harness.clock.snapshot().rate) }
        )

        XCTAssertEqual(observedRates, [1], "稳态供给不能把共享时钟调到 1 以外的任何速率")
        XCTAssertEqual(harness.clock.snapshot().anchors.count, baseline.anchors.count,
                       "稳态供给不能重新锚定共享时钟")
        XCTAssertEqual(harness.clock.snapshot().pauses, baseline.pauses,
                       "供给余量健康时不能暂停共享时钟")
        XCTAssertEqual(holds.pendingCount, 0)
    }
    func testAudioSupplyDeficitBrieflyHoldsTheSameClockWithoutReanchorOrFlush() async throws {
        let virtualTime = PipelineAudioDiagnosticsClock(value: 1_000)
        let holds = ManualPipelineDelayScheduler()
        let harness = makeHarness(
            useRealCompressedAudio: true,
            audioDiagnosticsNow: virtualTime.now,
            audioSupplyHoldScheduler: holds.schedule
        )
        let generation = try await openRealAudioSupplyTimeline(harness)
        let audio = try XCTUnwrap(harness.compressedAudio)
        let baseline = harness.clock.snapshot()
        var nextFrame = try await feedRealAACSupply(
            harness, generation: generation, virtualTime: virtualTime,
            firstFrame: 16, frameCount: 48, firstObservationTime: 1_001
        )
        XCTAssertEqual(holds.pendingCount, 0)

        // 供给落后于硬件时钟：已接纳音频只领先 10ms，低于输出延迟加安全余量。
        let deficitLead = CMTime(value: 1, timescale: 100)
        nextFrame = try await feedRealAACSupply(
            harness, generation: generation, virtualTime: virtualTime,
            firstFrame: nextFrame, frameCount: 1, firstObservationTime: 1_002,
            lead: deficitLead
        )

        let held = harness.clock.snapshot()
        XCTAssertEqual(held.rate, 0, "余量不足时必须以普通暂停补足余量")
        XCTAssertEqual(held.pauses, baseline.pauses + 1)
        XCTAssertEqual(held.anchors.count, baseline.anchors.count,
                       "补足余量不能重新锚定，避免 flush 与重播")
        XCTAssertTrue(audio.pipeline.isReadyForPlayback, "普通暂停不能清空音频队列")
        XCTAssertNotNil(audio.pipeline.acceptedCoverage)
        XCTAssertEqual(holds.pendingCount, 1)
        let delay = try XCTUnwrap(Self.seconds(of: try XCTUnwrap(holds.delays.last)))
        // 低余量可能在最新一包被接纳前或接纳后被观察到，因此允许一个 AAC 包的差异。
        let expectedHold = audio.pipeline.anchorLeadTime.seconds + 0.2 - deficitLead.seconds
        let packetSeconds = CMTime(value: 1_024, timescale: 48_000).seconds
        XCTAssertGreaterThanOrEqual(delay, expectedHold - 0.002, "暂停时长应把余量补回目标值")
        XCTAssertLessThanOrEqual(delay, expectedHold + packetSeconds + 0.002)

        // 暂停期间继续到达的音频不能叠加第二次暂停。
        _ = try await feedRealAACSupply(
            harness, generation: generation, virtualTime: virtualTime,
            firstFrame: nextFrame, frameCount: 4, firstObservationTime: 1_003,
            lead: deficitLead
        )
        XCTAssertEqual(holds.pendingCount, 1)
        XCTAssertEqual(harness.clock.snapshot().pauses, baseline.pauses + 1)

        XCTAssertTrue(holds.fireNext())
        _ = await harness.pipeline.debugSnapshot()
        let resumed = harness.clock.snapshot()
        XCTAssertEqual(resumed.rate, 1, "暂停结束后以原名义速率继续，系统不会 flush")
        XCTAssertEqual(resumed.anchors.count, baseline.anchors.count)
        XCTAssertTrue(audio.pipeline.isReadyForPlayback)
    }
    func testExpiredAudioSupplyHoldCannotRestartRevokedOrPausedOutput() async throws {
        for revokeByPause in [false, true] {
            let virtualTime = PipelineAudioDiagnosticsClock(value: 1_000)
            let holds = ManualPipelineDelayScheduler()
            let harness = makeHarness(
                useRealCompressedAudio: true,
                audioDiagnosticsNow: virtualTime.now,
                audioSupplyHoldScheduler: holds.schedule
            )
            let generation = try await openRealAudioSupplyTimeline(harness)
            let nextFrame = try await feedRealAACSupply(
                harness, generation: generation, virtualTime: virtualTime,
                firstFrame: 16, frameCount: 48, firstObservationTime: 1_001
            )
            _ = try await feedRealAACSupply(
                harness, generation: generation, virtualTime: virtualTime,
                firstFrame: nextFrame, frameCount: 1, firstObservationTime: 1_002,
                lead: CMTime(value: 1, timescale: 100)
            )
            XCTAssertEqual(holds.pendingCount, 1)

            if revokeByPause {
                harness.pipeline.setPaused(true, readinessCycle: 1)
            } else {
                harness.pipeline.setPlaybackRate(0)
            }
            _ = await harness.pipeline.debugSnapshot()
            XCTAssertTrue(holds.fireNext())
            _ = await harness.pipeline.debugSnapshot()
            XCTAssertEqual(harness.clock.snapshot().rate, 0,
                           "过期的补余量暂停不能重新签发播放授权 (pause=\(revokeByPause))")
        }
    }
    func testStartupDoesNotAnchorUntilUsableAudioRouteSnapshotArrives() async throws {
        let routeMonitor = DeferredInitialAudioRouteMonitor()
        let harness = makeHarness(
            useRealCompressedAudio: true,
            routeMonitor: routeMonitor
        )
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xB5]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        let generation = await harness.pipeline.debugSnapshot().generation
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 0,
            generation: generation,
            randomAccess: true,
            pts: .zero
        )))
        _ = await harness.pipeline.debugSnapshot()

        let audio = try XCTUnwrap(harness.compressedAudio)
        let renderer = try XCTUnwrap(audio.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        harness.renderer.setAutomaticallyCompletesResets(false)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { !harness.processor.snapshot().metadata.isEmpty }
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(audio.pipeline.isReadyForPlayback)
        XCTAssertTrue(
            harness.clock.snapshot().anchors.isEmpty,
            "首个路由快照抵达前不得打开共享时钟"
        )
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertFalse(harness.display.snapshot().contains("resume"))
        XCTAssertNil(harness.renderer.pendingResetRequest)

        routeMonitor.deliverInitial(
            category: .none,
            outputLatency: 0,
            ioBufferDuration: 0
        )
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(
            harness.clock.snapshot().anchors.isEmpty,
            "没有实际输出的初始快照不得打开共享时钟"
        )
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertFalse(harness.display.snapshot().contains("resume"))
        XCTAssertNil(harness.renderer.pendingResetRequest)

        routeMonitor.deliver(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .newDeviceAvailable,
            revision: 1,
            outputLatency: 0.400,
            ioBufferDuration: 0.020
        ))
        try await eventually { harness.renderer.pendingResetRequest != nil }
        harness.renderer.completePendingReset()
        try await eventually {
            harness.clock.snapshot().anchors.count == 1
                && harness.events.snapshot().filter {
                    if case .ready = $0 { return true }
                    return false
                }.count == 1
                && harness.display.snapshot().filter { $0 == "resume" }.count == 1
        }
        XCTAssertEqual(audio.pipeline.anchorLeadTime.seconds, 0.520, accuracy: 0.001)
    }
    func testAudioOnlyStartupWaitsForUsableInitialAudioRouteSnapshot() async throws {
        let routeMonitor = DeferredInitialAudioRouteMonitor()
        let harness = makeHarness(
            useRealCompressedAudio: true,
            routeMonitor: routeMonitor
        )
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        _ = await harness.pipeline.debugSnapshot()

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xB7]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        let generation = await harness.pipeline.debugSnapshot().generation
        let audio = try XCTUnwrap(harness.compressedAudio)
        let renderer = try XCTUnwrap(audio.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(audio.pipeline.isReadyForPlayback)
        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))

        routeMonitor.deliverInitial(
            category: .airPlay,
            outputLatency: 0.400,
            ioBufferDuration: 0.020
        )
        try await eventually {
            harness.clock.snapshot().anchors.count == 1
                && harness.events.snapshot().filter {
                    if case .ready = $0 { return true }
                    return false
                }.count == 1
        }
        XCTAssertEqual(audio.pipeline.anchorLeadTime.seconds, 0.520, accuracy: 0.001)
    }
    func testRouteChangeDuringAnchorPreparationDiscardsTheStaleAnchor() async throws {
        let routeMonitor = DeferredInitialAudioRouteMonitor()
        let harness = makeHarness(
            useRealCompressedAudio: true,
            routeMonitor: routeMonitor
        )
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xB6]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        let generation = await harness.pipeline.debugSnapshot().generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 0,
            generation: generation,
            randomAccess: true,
            pts: .zero
        )))
        _ = await harness.pipeline.debugSnapshot()
        routeMonitor.deliverInitial(
            category: .airPlay,
            outputLatency: 0.400,
            ioBufferDuration: 0.020
        )
        _ = await harness.pipeline.debugSnapshot()

        let audio = try XCTUnwrap(harness.compressedAudio)
        let renderer = try XCTUnwrap(audio.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        harness.renderer.setAutomaticallyCompletesResets(false)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.renderer.pendingResetRequest != nil }

        routeMonitor.deliver(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 0.650,
            ioBufferDuration: 0.020
        ))
        _ = await harness.pipeline.debugSnapshot()
        let readinessEvents = harness.events.snapshot().filter {
            switch $0 {
            case .phase, .ready:
                return true
            default:
                return false
            }
        }
        XCTAssertEqual(
            readinessEvents,
            [.phase(.buffering, readinessCycle: 0)],
            "首次 ready 前的路由变化必须留在已去重的初始缓冲窗口"
        )
        harness.renderer.completePendingReset()

        try await eventually { harness.renderer.pendingResetRequest != nil }
        XCTAssertTrue(
            harness.clock.snapshot().anchors.isEmpty,
            "路由变化前启动的异步锚定事务不得提交"
        )
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))

        harness.renderer.completePendingReset()
        try await eventually {
            harness.clock.snapshot().anchors.count == 1
                && harness.events.snapshot().filter {
                    if case .ready = $0 { return true }
                    return false
                }.count == 1
        }
        XCTAssertEqual(audio.pipeline.anchorLeadTime.seconds, 0.770, accuracy: 0.001)
    }
    func testAnchorTimingChangeClosesAndReopensTheCommonTimelineExactlyOnce() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        harness.audio.setRouteSnapshot(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 0.300,
            ioBufferDuration: 0.020
        ))
        harness.audio.setReady(false)
        harness.pipeline.receive(
            audioReadiness: .anchorTimingChanged(routeRevision: 1),
            generation: generation
        )
        harness.pipeline.receive(
            audioReadiness: .anchorTimingChanged(routeRevision: 1),
            generation: generation
        )
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
        XCTAssertEqual(
            harness.events.snapshot().filter {
                $0 == .phase(.recovering, readinessCycle: 0)
            }.count,
            1
        )

        XCTAssertEqual(harness.display.snapshot().last, "pause")

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 1)
        )))
        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        XCTAssertEqual(
            harness.events.snapshot().filter {
                $0 == .phase(.recovering, readinessCycle: 0)
            }.count,
            1
        )

        harness.audio.setRouteSnapshot(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 2,
            outputLatency: 0.450,
            ioBufferDuration: 0.020
        ))
        harness.audio.setReady(false)
        harness.pipeline.receive(
            audioReadiness: .anchorTimingChanged(routeRevision: 2),
            generation: generation
        )
        harness.pipeline.receive(
            audioReadiness: .anchorTimingChanged(routeRevision: 2),
            generation: generation
        )
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(
            harness.events.snapshot().filter {
                $0 == .phase(.recovering, readinessCycle: 0)
            }.count,
            2,
            "matching ready must end the prior phase window without changing external cycle"
        )
    }
    func testCompletedAnchorTimingRecoveryDoesNotMaskLaterAudioInvalidation() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        harness.audio.setRouteSnapshot(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 0.300,
            ioBufferDuration: 0.020
        ))
        harness.pipeline.receive(
            audioReadiness: .anchorTimingChanged(routeRevision: 1),
            generation: generation
        )
        harness.pipeline.refreshReadiness()
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        let pausesBeforeInvalidation = harness.clock.snapshot().pauses
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(harness.clock.snapshot().pauses, pausesBeforeInvalidation + 1)
        XCTAssertEqual(harness.display.snapshot().last, "pause")
    }
    func testAudioSessionResetRebuildClosesSharedGateAndReanchorsWithoutRewinding()
        async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD2]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        _ = await harness.pipeline.debugSnapshot()
        let generation = await harness.pipeline.debugSnapshot().generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true,
            pts: .zero
        )))
        _ = await harness.pipeline.debugSnapshot()
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        for _ in 0..<8 { _ = await harness.pipeline.debugSnapshot() }
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
        harness.clock.setTime(CMTime(value: 1, timescale: 1))

        harness.pipeline.recoverFromAudioSessionReset(readinessCycle: 1)
        _ = await harness.pipeline.debugSnapshot()
        let pausesAfterRecoveryStarted = harness.clock.snapshot().pauses
        harness.audio.setReady(false)
        harness.pipeline.receive(
            audioReadiness: .rendererReplacementStarted,
            generation: generation
        )
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(harness.audio.snapshot().audioSessionResetRecoveryCount, 1)
        XCTAssertEqual(harness.audio.snapshot().sharedTimelineOpenedValues.last, false)
        XCTAssertEqual(harness.display.snapshot().last, "pause")
        XCTAssertEqual(
            harness.events.snapshot().filter {
                $0 == .phase(.recovering, readinessCycle: 1)
            }.count,
            1
        )
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
        XCTAssertEqual(
            harness.clock.snapshot().pauses,
            pausesAfterRecoveryStarted,
            "同一 session-reset 的 renderer 生命周期事件不得二次关闭共享门"
        )

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 1)
        )))
        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )))
        _ = await harness.pipeline.debugSnapshot()
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        for _ in 0..<8 { _ = await harness.pipeline.debugSnapshot() }

        XCTAssertEqual(harness.clock.snapshot().anchors.count, 2)
        let recoveredPTS = try XCTUnwrap(harness.clock.snapshot().anchors.last?.0)
        XCTAssertGreaterThanOrEqual(
            CMTimeCompare(recoveredPTS, CMTime(value: 1, timescale: 1)),
            0
        )
        XCTAssertTrue(harness.events.snapshot().contains(.ready(readinessCycle: 1)))
        XCTAssertEqual(harness.audio.snapshot().sharedTimelineOpenedValues.last, true)
    }
    func testPausedAudioSessionResetRebuildsRendererAndResumesOnMatchingCycle()
        async throws {
        let harness = makeHarness(useRealCompressedAudio: true)
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD3]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        let generation = await harness.pipeline.debugSnapshot().generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true,
            pts: .zero
        )))
        let audio = try XCTUnwrap(harness.compressedAudio)
        try await eventually { !audio.renderers.snapshot.isEmpty }
        let original = try XCTUnwrap(audio.renderers.snapshot.first)
        original.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        for _ in 0..<8 { _ = await harness.pipeline.debugSnapshot() }
        XCTAssertTrue(harness.events.snapshot().contains(.ready(readinessCycle: 0)))

        harness.pipeline.setPaused(true, readinessCycle: 1)
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.recoverFromAudioSessionReset(readinessCycle: 2)
        _ = await harness.pipeline.debugSnapshot()
        guard audio.synchronizer.removalCount == 1 else {
            return XCTFail("暂停期间的 reset 必须启动 renderer 重建")
        }
        audio.synchronizer.completeRemoval(index: 0, didRemove: true)
        _ = await harness.pipeline.debugSnapshot()

        let replacement = try XCTUnwrap(audio.renderers.snapshot.last)
        XCTAssertNotEqual(replacement.identity, original.identity)
        let pausedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(pausedSnapshot.isPaused)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 2)))
        XCTAssertFalse(harness.events.snapshot().contains(
            .phase(.recovering, readinessCycle: 2)
        ))

        replacement.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.setPaused(false, readinessCycle: 3)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(
            harness.events.snapshot().filter {
                $0 == .phase(.recovering, readinessCycle: 3)
            }.count,
            1
        )
        replacement.fireReady()
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 2),
            duration: CMTime(value: 1, timescale: 2)
        )))
        for _ in 0..<8 { _ = await harness.pipeline.debugSnapshot() }
        XCTAssertTrue(harness.events.snapshot().contains(.ready(readinessCycle: 3)))
    }
    func testPreAdmissionAudioSessionResetIsConsumedByFreshConfigurationCycle()
        async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()

        harness.pipeline.recoverFromAudioSessionReset(readinessCycle: 1)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD4]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        let generation = await harness.pipeline.debugSnapshot().generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true,
            pts: .zero
        )))
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        for _ in 0..<8 { _ = await harness.pipeline.debugSnapshot() }

        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertTrue(harness.events.snapshot().contains(.ready(readinessCycle: 1)))
    }
    func testAudioRegressionNeverReachesRenderer() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 4)
        )))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 2),
            duration: CMTime(value: 1, timescale: 4)
        )))

        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.audio.snapshot().samples.map(\.id), [1])
    }
    func testContinuityDiagnosticsCountEveryDropReasonAndGapTransition() async throws {
        let metrics = PlaybackMetrics(
            channelID: "synthetic-continuity-diagnostics",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1, generation: generation, pts: .zero, duration: .zero
        )))
        for id in 2...3 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id),
                generation: MediaGeneration(rawValue: generation.rawValue + 1),
                pts: .zero,
                duration: CMTime(value: 1, timescale: 4)
            )))
        }
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 4,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        for id in 5...7 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id),
                generation: generation,
                pts: .zero,
                duration: CMTime(value: 1, timescale: 4)
            )))
        }
        for id in 8...11 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id),
                generation: generation,
                pts: CMTime(value: 1, timescale: 8),
                duration: CMTime(value: 1, timescale: 4)
            )))
        }
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 12,
            generation: generation,
            pts: CMTime(value: 450, timescale: 1_000),
            duration: CMTime(value: 1, timescale: 4)
        )))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 13,
            generation: generation,
            pts: CMTime(value: 900, timescale: 1_000),
            duration: CMTime(value: 1, timescale: 4)
        )))

        _ = await harness.pipeline.debugSnapshot()
        var snapshot = try XCTUnwrap(
            harness.pipeline.metricsSnapshot(window: .seconds(60))
        )
        XCTAssertEqual(snapshot.audioContinuityDropCountsByReason, [1, 2, 3, 4, 0])
        XCTAssertEqual(snapshot.audioShortGapCount, 2)
        XCTAssertEqual(snapshot.audioLargeGapCount, 0)
        XCTAssertEqual(snapshot.audioContinuityIslandSwitchCount, 0)

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 14,
            generation: generation,
            pts: CMTime(value: 2, timescale: 1),
            duration: CMTime(value: 1, timescale: 4)
        )))
        _ = await harness.pipeline.debugSnapshot()
        snapshot = try XCTUnwrap(harness.pipeline.metricsSnapshot(window: .seconds(60)))
        XCTAssertEqual(snapshot.audioShortGapCount, 2)
        XCTAssertEqual(snapshot.audioLargeGapCount, 1)
        XCTAssertEqual(snapshot.audioContinuityIslandSwitchCount, 1)

        for (id, pts) in [(15, 3), (16, 4)] {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id),
                generation: generation,
                pts: CMTime(value: Int64(pts), timescale: 1),
                duration: CMTime(value: 1, timescale: 4)
            )))
        }
        for id in 17...21 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id),
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 1, timescale: 8)
            )))
        }

        _ = await harness.pipeline.debugSnapshot()
        snapshot = try XCTUnwrap(harness.pipeline.metricsSnapshot(window: .seconds(60)))
        XCTAssertEqual(snapshot.audioContinuityDropCountsByReason, [1, 2, 3, 4, 5])
        XCTAssertEqual(snapshot.audioShortGapCount, 2)
        XCTAssertEqual(snapshot.audioLargeGapCount, 3)
        XCTAssertEqual(snapshot.audioContinuityIslandSwitchCount, 3)
    }
    func testContinuityGapMetricsPublishBeforeRendererEnqueueFailure() async throws {
        let metrics = PlaybackMetrics(
            channelID: "continuity-failure-sentinel",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        _ = await harness.pipeline.debugSnapshot()
        harness.audio.enqueueError = .audioRendererFailed("synthetic-enqueue-failure")

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 4)
        )))
        _ = await harness.pipeline.debugSnapshot()

        let snapshot = try XCTUnwrap(
            harness.pipeline.metricsSnapshot(window: .seconds(60))
        )
        XCTAssertEqual(snapshot.audioLargeGapCount, 1)
        XCTAssertEqual(snapshot.audioContinuityIslandSwitchCount, 1)
    }
    func testEveryDecodeBreakReasonMarksNextAcceptedFrameForDecoderReset() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        for (offset, reason) in [
            AudioDecodeBreakReason.corruptPacket,
            .framingReset,
            .invalidFrame,
        ].enumerated() {
            harness.pipeline.receive(audio: .decodeBreak(reason))
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(offset + 2),
                generation: generation,
                pts: CMTime(value: Int64(offset + 1), timescale: 4),
                duration: CMTime(value: 1, timescale: 4)
            )))
        }

        try await eventually { harness.audio.snapshot().samples.count == 4 }
        for sample in harness.audio.snapshot().samples.dropFirst() {
            try assertBooleanAttachment(
                kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
                on: sample.sampleBuffer
            )
        }
    }
    func testShortAudioGapKeepsReadinessOpenAndEnqueuesSilenceFill() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        let readyCount = harness.events.snapshot().filter {
            if case .ready = $0 { return true }
            return false
        }.count
        let pauseCount = harness.display.snapshot().filter { $0 == "pause" }.count

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 450, timescale: 1_000),
            duration: CMTime(value: 1, timescale: 4)
        )))

        try await eventually { harness.audio.snapshot().samples.last?.id == 2 }
        let sample = try XCTUnwrap(harness.audio.snapshot().samples.last)
        XCTAssertEqual(sample.continuityIslandID, AudioContinuityIslandID(rawValue: 1))
        try assertBooleanAttachment(
            kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
            on: sample.sampleBuffer
        )
        try assertBooleanAttachment(
            kCMSampleBufferAttachmentKey_FillDiscontinuitiesWithSilence,
            on: sample.sampleBuffer
        )
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
        XCTAssertEqual(harness.display.snapshot().filter { $0 == "pause" }.count, pauseCount)
        XCTAssertEqual(harness.events.snapshot().filter {
            if case .ready = $0 { return true }
            return false
        }.count, readyCount)
    }
    func testLargeAudioGapActivatesOnlyNewRendererIsland() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))

        try await eventually {
            harness.audio.snapshot().continuityIslandActivations.count == 2
        }
        XCTAssertEqual(
            harness.audio.snapshot().continuityIslandActivations.map(\.0),
            [AudioContinuityIslandID(rawValue: 1), AudioContinuityIslandID(rawValue: 2)]
        )
        XCTAssertEqual(harness.audio.snapshot().samples.map(\.id), [2])
        let snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.generation, generation)
    }
    func testLargeAudioGapWaitsForOutstandingVideoBeforeRandomAccessEscape() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )))

        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, _, _) = $0 { return id == 20 }
            return false
        })

        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == 20 }
                return false
            }
        }
    }
    func testLargeAudioGapRejectsOldCallbacksAsReanchorEvidence() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
            id: 999,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            interlaced: false
        )))

        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 20,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }
    }
    func testLargeAudioGapRejectsPreGapProcessorCompletionAfterAnchorTransactionClears()
        async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))

        harness.processor.setAutomaticallyCompletes(false)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 10,
                generation: generation,
                pts: CMTime(value: 11, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.processor.pendingAccessUnitIDs.contains(10) }

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 10, timescale: 1),
            duration: CMTime(value: 3, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 12, timescale: 1)
        )))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == 20 }
                return false
            }
        }
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 20,
                generation: generation,
                pts: CMTime(value: 12, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 20,
            generation: generation
        ))
        try await eventually { harness.processor.pendingAccessUnitIDs.contains(20) }
        harness.processor.completePending(accessUnitIDs: [20])

        try await eventually {
            guard harness.clock.snapshot().anchors.count == 2 else { return false }
            return (await harness.pipeline.debugSnapshot()).audioGapVideoEvidenceRecordCount == 0
        }
        let anchoredSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(
            anchoredSnapshot.audioGapVideoEvidenceRecordCount,
            0,
            "the pre-gap completion must be released only after the transaction is gone"
        )
        let framesBeforeStaleCompletion = harness.renderer.snapshot().frames

        harness.processor.completePending(accessUnitIDs: [10])
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(harness.clock.snapshot().anchors.count, 2)
        XCTAssertEqual(
            harness.renderer.snapshot().frames.map(\.sourceAccessUnitID),
            framesBeforeStaleCompletion.map(\.sourceAccessUnitID)
        )
        XCTAssertFalse(harness.renderer.snapshot().frames.contains {
            $0.sourceAccessUnitID == 10
        })

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 30,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 25, timescale: 2)
        )))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == 30 }
                return false
            }
        }
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 30,
                generation: generation,
                pts: CMTime(value: 25, timescale: 2),
                interlaced: false
            ),
        ], in: harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 30,
            generation: generation
        ))
        try await eventually { harness.processor.pendingAccessUnitIDs.contains(30) }
        harness.processor.completePending(accessUnitIDs: [30])

        try await eventually {
            harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 30 }
        }
    }
    func testLargeAudioGapBoundsEvidenceWhileCurrentProcessorCallbacksAreDelayed() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        let baselineProcessedCount = harness.processor.snapshot().metadata.count
        harness.processor.setAutomaticallyCompletes(false)
        harness.audio.setReady(false)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 10, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))

        let firstRecoveryID: UInt64 = 100
        let submittedCount = 160
        for offset in 0..<submittedCount {
            let id = firstRecoveryID + UInt64(offset)
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: id,
                generation: generation,
                randomAccess: offset == 0,
                pts: CMTime(value: 250 + Int64(offset), timescale: 25)
            )))
        }
        try await eventually(timeout: .seconds(2)) {
            harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 {
                    return id == firstRecoveryID + UInt64(submittedCount - 1)
                }
                return false
            }
        }

        for offset in 0..<submittedCount {
            let id = firstRecoveryID + UInt64(offset)
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: id,
                generation: generation,
                pts: CMTime(value: 250 + Int64(offset), timescale: 25),
                interlaced: false
            )))
        }
        try await eventually(timeout: .seconds(2)) {
            harness.processor.snapshot().metadata.count
                >= baselineProcessedCount + submittedCount
        }

        let stalled = await harness.pipeline.debugSnapshot()
        XCTAssertLessThanOrEqual(stalled.audioGapVideoEvidenceRecordCount, 1)

        harness.audio.setReady(true)
        harness.processor.completePending()
        try await eventually(timeout: .seconds(2)) {
            harness.clock.snapshot().anchors.count == 2
        }
        let recoveredFrames = harness.renderer.snapshot().frames
        XCTAssertFalse(recoveredFrames.isEmpty)
        XCTAssertTrue(recoveredFrames.allSatisfy {
            $0.sourceAccessUnitID >= firstRecoveryID
                && $0.sourceAccessUnitID < firstRecoveryID + UInt64(submittedCount)
        })
    }
    func testLargeAudioGapWaitsForRandomAccessAtOrAfterNewAudioIsland() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 2, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 3, timescale: 2)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 21,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 2, timescale: 1)
        )))

        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, _, _) = $0 { return id == 20 || id == 21 }
            return false
        })

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 22,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 2, timescale: 1)
        )))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == 22 }
                return false
            }
        }
    }
    func testLargeAudioGapPreservesFirstEligibleRandomAccessWhenPendingQueueIsFull() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 10, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 9, timescale: 1)
        )))
        for offset in 0..<511 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: 21 + UInt64(offset),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: 226 + Int64(offset), timescale: 25)
            )))
        }
        try await eventually {
            (await harness.pipeline.debugSnapshot()).pendingVideoDecodeCount == 512
        }

        let eligibleID: UInt64 = 1_000
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: eligibleID,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 10, timescale: 1)
        )))
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))

        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == eligibleID }
                return false
            }
        }
        let postGapDecodeIDs = harness.decoder.snapshot().compactMap { operation -> UInt64? in
            guard case let .decode(id, _, _) = operation, id != 0 else { return nil }
            return id
        }
        XCTAssertEqual(postGapDecodeIDs.first, eligibleID)
        XCTAssertFalse(postGapDecodeIDs.contains { $0 >= 20 && $0 < eligibleID })
    }
    func testLargeAudioGapReanchorsAudioAndVideoExactlyOnce() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        let preparationCount = harness.audio.snapshot().anchorPreparations.count
        let rendererResetCount = harness.renderer.snapshot().resets
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 20,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)

        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.audio.snapshot().anchorPreparations.count, preparationCount + 1)
        XCTAssertEqual(harness.renderer.snapshot().resets, rendererResetCount + 1)
        XCTAssertEqual(harness.clock.snapshot().anchors.last?.0, CMTime(value: 1, timescale: 1))
    }
    func testLargeAudioGapNeverReplaysPreviousAudioIsland() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 20,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)

        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.audio.snapshot().samples.map(\.id), [2])
        XCTAssertEqual(
            Set(harness.audio.snapshot().samples.map(\.continuityIslandID)),
            [AudioContinuityIslandID(rawValue: 2)]
        )
    }
    func testSynchronousAudioReadinessCannotReenterAnchorTransaction() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.audio.setSynchronousReadinessCallback(onEnqueue: true, maxCallbacks: 4) {
            [pipeline = harness.pipeline] generation in
            pipeline.receive(audioReadiness: .available, generation: generation)
        }
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 20,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)

        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.audio.snapshot().anchorPreparations.count, 2)
        XCTAssertLessThanOrEqual(harness.audio.synchronousReadinessCallbackCountSnapshot, 1)
    }
    func testAudioOnlyLargeGapReanchorsDirectlyAtNewIsland() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA9]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation == MediaGeneration(rawValue: 1)
        }
        let generation = await harness.pipeline.debugSnapshot().generation
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))

        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.clock.snapshot().anchors.last?.0, CMTime(value: 1, timescale: 1))
        XCTAssertEqual(harness.audio.snapshot().anchorPreparations.last?.1,
                       AudioContinuityIslandID(rawValue: 2))
        let snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.generation, generation)
    }
}
