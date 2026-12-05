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

final class PlaybackPipelineEOFAndDiagnosticsTests: XCTestCase, PlaybackPipelineTestSupport {
    func testReadinessMetricsForwardAudioRenderDiagnostics() async throws {
        let metrics = PlaybackMetrics(channelID: "audio-diagnostics", now: { 1 })
        let diagnostics = AudioRenderDiagnostics(
            automaticFlushTriggerCount: 1,
            outputConfigurationTriggerCount: 2,
            routeChangeTriggerCount: 3,
            recoveryTransactionCount: 4,
            suppressedCorrelatedTriggerCount: 5,
            compressedRendererRetryCount: 6,
            pcmFallbackCount: 7,
            lastFallbackReason: .repeatedCompressedRendererFailure,
            startupWaitingSeconds: 8.5,
            rendererReady: true,
            rendererSufficient: false
        )
        let harness = makeHarness(metrics: metrics, audioDiagnostics: diagnostics)

        let generation = try await configure(harness)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        try await eventually {
            metrics.snapshot(window: .seconds(60)).audioRecoveryTransactionCount == 4
        }
        let snapshot = metrics.snapshot(window: .seconds(60))

        XCTAssertEqual(snapshot.audioAutomaticFlushTriggerCount, 1)
        XCTAssertEqual(snapshot.audioOutputConfigurationTriggerCount, 2)
        XCTAssertEqual(snapshot.audioRouteChangeTriggerCount, 3)
        XCTAssertEqual(snapshot.audioRecoveryTransactionCount, 4)
        XCTAssertEqual(snapshot.audioSuppressedCorrelatedTriggerCount, 5)
        XCTAssertEqual(snapshot.audioCompressedRendererRetryCount, 6)
        XCTAssertEqual(snapshot.audioPCMFallbackCount, 7)
        XCTAssertEqual(snapshot.audioLastFallbackReason, .repeatedCompressedRendererFailure)
        XCTAssertEqual(snapshot.audioStartupWaitingSeconds, 8.5)
        XCTAssertTrue(snapshot.audioRendererReady)
        XCTAssertFalse(snapshot.audioRendererSufficient)
    }
    func testMetricsSnapshotResamplesStartupWaitWithoutAnotherMediaEvent() async throws {
        let diagnosticsClock = PipelineAudioDiagnosticsClock(value: 10)
        let metrics = PlaybackMetrics(channelID: "fresh-audio-diagnostics", now: { 10 })
        let harness = makeHarness(
            metrics: metrics,
            useRealCompressedAudio: true,
            audioDiagnosticsNow: diagnosticsClock.now
        )
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xB2]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        let generation = await harness.pipeline.debugSnapshot().generation
        _ = await harness.pipeline.debugSnapshot()

        let audio = try XCTUnwrap(harness.compressedAudio)
        try await eventually { !audio.renderers.snapshot.isEmpty }
        let renderer = try XCTUnwrap(audio.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: false)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(
            harness.pipeline.metricsSnapshot(window: .seconds(60))?.audioStartupWaitingSeconds,
            0
        )
        diagnosticsClock.set(14.25)

        XCTAssertEqual(
            try XCTUnwrap(
                harness.pipeline.metricsSnapshot(window: .seconds(60))?.audioStartupWaitingSeconds
            ),
            4.25,
            accuracy: 0.001
        )
    }
    func testControllerTerminalMetricsRetainFinalExternalDiagnosticsFromRealPipeline() async throws {
        let finalDiagnostics = AudioRenderDiagnostics(
            automaticFlushTriggerCount: 41,
            outputConfigurationTriggerCount: 42,
            routeChangeTriggerCount: 43,
            recoveryTransactionCount: 44,
            suppressedCorrelatedTriggerCount: 45,
            compressedRendererRetryCount: 46,
            pcmFallbackCount: 47,
            lastFallbackReason: .repeatedCompressedRendererFailure,
            startupWaitingSeconds: 48.5,
            rendererReady: true,
            rendererSufficient: false,
            pendingSampleCount: 49,
            rendererBackpressureCount: 50
        )
        let audioDiagnostics = MutablePipelineAudioDiagnostics(.zero)
        let eventForwarder = PipelineEventForwarder()
        let metrics = PlaybackMetrics(channelID: "terminal-diagnostics", now: { 60 })
        let harness = makeHarness(
            metrics: metrics,
            mutableAudioDiagnostics: audioDiagnostics,
            eventForwarder: eventForwarder
        )
        let controller = makeRoutedPlaybackController(factory: InstalledPlaybackPipelineFactory(
            pipeline: harness.pipeline,
            eventForwarder: eventForwarder
        ))

        await controller.play(makeRequest(title: "terminal-diagnostics"))
        let generation = await harness.pipeline.debugSnapshot().generation
        audioDiagnostics.set(finalDiagnostics)
        harness.pipeline.receive(failure: .demuxRead(-91), generation: generation)
        try await eventually {
            if case .failed = await controller.currentStateForTesting { return true }
            return false
        }

        let terminalSnapshot = await controller.playbackMetricsSnapshot(window: .seconds(60))
        let snapshot = try XCTUnwrap(terminalSnapshot)
        XCTAssertEqual(snapshot.audioAutomaticFlushTriggerCount, 41)
        XCTAssertEqual(snapshot.audioOutputConfigurationTriggerCount, 42)
        XCTAssertEqual(snapshot.audioRouteChangeTriggerCount, 43)
        XCTAssertEqual(snapshot.audioRecoveryTransactionCount, 44)
        XCTAssertEqual(snapshot.audioSuppressedCorrelatedTriggerCount, 45)
        XCTAssertEqual(snapshot.audioCompressedRendererRetryCount, 46)
        XCTAssertEqual(snapshot.audioPCMFallbackCount, 47)
        XCTAssertEqual(snapshot.audioLastFallbackReason, .repeatedCompressedRendererFailure)
        XCTAssertEqual(snapshot.audioStartupWaitingSeconds, 48.5)
        XCTAssertTrue(snapshot.audioRendererReady)
        XCTAssertFalse(snapshot.audioRendererSufficient)
        XCTAssertEqual(snapshot.audioPendingSampleCount, 49)
        XCTAssertEqual(snapshot.audioRendererBackpressureCount, 50)
    }
    func testFailIsolatedSynchronouslyPausesClockFlushesRenderersAndClearsBuffers() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        // Hold async renderer removal so we can observe synchronous cleanup before async teardown completes.
        harness.audio.stopAutomaticallyCompletes = false
        let pausesBefore = harness.clock.snapshot().pauses

        harness.demux.emit(.failure(.demuxRead(-5)))
        try await eventually { (await harness.pipeline.debugSnapshot()).isTerminal }

        XCTAssertGreaterThan(harness.clock.snapshot().pauses, pausesBefore)
        XCTAssertEqual(harness.clock.snapshot().rate, 0)
        XCTAssertTrue(harness.renderer.snapshot().flushes.contains(generation))
        XCTAssertTrue(harness.audio.snapshot().flushes.contains(generation))
        let snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.deferredPacketCount, 0)
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 0)
    }
    func testNaturalEOFDrainsParserAndNormalizerTailsBeforeOutputAcceptanceAndClockEnd() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        await withCheckedContinuation { continuation in
            harness.executor.submit {
                harness.assemblers.audio.drainEvents = [.frame(PlaybackFakeMedia.audioFrame(
                    id: 99, generation: generation, pts: CMTime(value: 1, timescale: 4),
                    duration: CMTime(value: 1, timescale: 4)))]
                continuation.resume()
            }
        }
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.setPlaybackRate(1)
        harness.renderer.setNaturalEOFDrainReady(false)
        harness.demux.emit(.endOfStream)
        try await eventually {
            harness.audio.snapshot().samples.contains { $0.id == 99 }
                && harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 2 }
        }
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        harness.clock.setTime(CMTime(value: 499, timescale: 1_000))
        harness.renderer.setNaturalEOFDrainReady(true)
        await drainPipelineAfterScheduledPollTick(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.stopped), "Accepted media still has an audible tail")
        harness.renderer.setNaturalEOFDrainReady(false)
        harness.clock.setTime(CMTime(value: 1, timescale: 2))
        await drainPipelineAfterScheduledPollTick(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.stopped), "Clock time cannot replace output acceptance")
        harness.renderer.setNaturalEOFDrainReady(true)
        try await eventually { harness.events.snapshot().contains(.stopped) }
    }
    func testShortFiniteAVOpensWithCompleteTailBelowLiveStartupTargets() async throws {
        let harness = makeHarness(requiredVideoFrames: 3, useRealCompressedAudio: true)
        let generation = try await configure(harness)
        let audio = try XCTUnwrap(harness.compressedAudio)
        let output = try XCTUnwrap(audio.renderers.snapshot.first)
        output.configureReadiness(ready: false, sufficient: false)
        let audioDuration = CMTime(value: 1_024, timescale: 48_000)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(id: 1,
            generation: generation, pts: .zero, duration: audioDuration)))
        harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
            id: 0, generation: generation, pts: .zero, interlaced: false)))
        harness.pipeline.setPlaybackRate(1)
        harness.demux.emit(.endOfStream)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        XCTAssertEqual(harness.clock.snapshot().rate, 0)
        output.configureReadiness(ready: true, sufficient: false)
        output.fireReady()
        try await eventually { harness.clock.snapshot().rate == 1 }
        XCTAssertEqual(harness.renderer.snapshot().frames.count, 1)
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        XCTAssertTrue(audio.pipeline.isDrainedForNaturalEOF)
        XCTAssertEqual(audio.synchronizer.removalCount, 0, "Accepted tails must play before renderer removal")
        harness.clock.setTime(CMTime(value: 1, timescale: 25))
        // Real AudioRenderPipeline awaits physical removal; its fake synchronizer
        // intentionally holds that acknowledgement until the test supplies it.
        try await eventually { audio.synchronizer.removalCount == 1 }
        guard audio.synchronizer.removalCount == 1 else { return }
        let completingSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(completingSnapshot.isTerminal, "The finite tail reached teardown")
        XCTAssertFalse(harness.events.snapshot().contains(.stopped), "Natural completion must await removal")
        audio.synchronizer.completeRemoval(index: 0, didRemove: true)
        try await eventually { harness.events.snapshot().contains(.stopped) }
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
    }
    func testPausedFiniteVideoOnlyRemainderResumesWithoutReplayingEndedAudio() async throws {
        for resetOutput in [false, true] {
            let harness = makeHarness(requiredVideoFrames: 3, useRealCompressedAudio: true)
            let generation = try await configure(harness)
            let audio = try XCTUnwrap(harness.compressedAudio)
            let output = try XCTUnwrap(audio.renderers.snapshot.first)
            output.configureReadiness(ready: true, sufficient: false)
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(id: 1,
                generation: generation, pts: .zero, duration: CMTime(value: 1_024, timescale: 48_000))))
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: 0, generation: generation, pts: .zero, interlaced: false)))
            harness.pipeline.setPlaybackRate(1)
            harness.demux.emit(.endOfStream)
            try await eventually { harness.clock.snapshot().rate == 1 }
            let pauseTime = CMTime(value: 30, timescale: 1_000)
            harness.clock.setTime(pauseTime)
            audio.synchronizer.setCurrentTime(pauseTime)
            harness.pipeline.setPaused(true, readinessCycle: 1)
            _ = await harness.pipeline.debugSnapshot()
            if resetOutput { harness.renderer.flush(to: generation) }
            let videoFlushes = harness.renderer.snapshot().flushes.count
            let audioFlushes = output.snapshot.operations.filter { $0 == "flush" }.count
            await drainPipeline(harness)
            XCTAssertEqual(harness.clock.snapshot().rate, 0)
            XCTAssertFalse(harness.events.snapshot().contains(.stopped))
            harness.pipeline.setPaused(false, readinessCycle: 2)
            harness.pipeline.setPlaybackRate(1)
            try await eventually { harness.clock.snapshot().rate == 1 }
            XCTAssertGreaterThanOrEqual(CMTimeCompare(harness.clock.currentTime, pauseTime), 0)
            XCTAssertEqual(harness.renderer.snapshot().flushes.count, videoFlushes + (resetOutput ? 1 : 0))
            XCTAssertEqual(output.snapshot.operations.filter { $0 == "flush" }.count, audioFlushes)
            XCTAssertFalse(harness.events.snapshot().contains(.stopped))
            XCTAssertTrue(audio.pipeline.isDrainedForNaturalEOF)
            XCTAssertEqual(audio.synchronizer.removalCount, 0, "Resume must preserve the unplayed video tail")
            harness.clock.setTime(CMTime(value: 40, timescale: 1_000))
            try await eventually { audio.synchronizer.removalCount == 1 }
            guard audio.synchronizer.removalCount == 1 else { return }
            let completingSnapshot = await harness.pipeline.debugSnapshot()
            XCTAssertTrue(completingSnapshot.isTerminal, "The resumed finite tail reached teardown")
            XCTAssertFalse(harness.events.snapshot().contains(.stopped), "Natural completion must await removal")
            audio.synchronizer.completeRemoval(index: 0, didRemove: true)
            try await eventually { harness.events.snapshot().contains(.stopped) }
            XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
        }
    }
    func testPausedFiniteLatencyOnlyRemainderResumesWithoutAnExpiredAudioAnchor() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.audio.setRouteSnapshot(AudioOutputRouteSnapshot(category: .hdmi, reason: .initial,
            revision: 0, outputLatency: 0.1, ioBufferDuration: 0))
        harness.pipeline.setPlaybackRate(1)
        harness.demux.emit(.endOfStream)
        try await eventually { harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 2 } }
        harness.clock.setTime(CMTime(value: 300, timescale: 1_000))
        harness.pipeline.setPaused(true, readinessCycle: 1)
        await drainPipeline(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        XCTAssertEqual(harness.clock.snapshot().rate, 0)
        harness.pipeline.setPaused(false, readinessCycle: 2)
        harness.pipeline.setPlaybackRate(1)
        try await eventually { harness.clock.snapshot().rate == 1 }
        XCTAssertEqual(harness.clock.currentTime, CMTime(value: 300, timescale: 1_000))
        harness.clock.setTime(CMTime(value: 349, timescale: 1_000))
        await drainPipelineAfterScheduledPollTick(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        harness.clock.setTime(CMTime(value: 350, timescale: 1_000))
        try await eventually { harness.events.snapshot().contains(.stopped) }
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
    }
    func testEmptyResetCannotEraseMissingEOFTailAcceptanceProof() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.demux.emit(.endOfStream)
        try await eventually { harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 2 } }
        // The queue is discarded before the paused clock has played its tail.
        await withCheckedContinuation { continuation in
            harness.executor.submit {
                harness.renderer.flush(to: generation)
                harness.clock.setTime(CMTime(value: 1, timescale: 4))
                continuation.resume()
            }
        }
        let failure = PlaybackCoreError.videoRendererFailed("renderer.eof-tail-unaccepted")
        try await eventually { harness.events.snapshot().contains(.failed(failure)) }
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
    }
    func testRejectedFinalVideoTailFailsInsteadOfPublishingNaturalCompletion() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        let failure = PlaybackCoreError.videoRendererFailed("renderer.enqueue-cancelled")
        harness.renderer.setNaturalEOFDrainFailure(failure)
        harness.demux.emit(.endOfStream)
        try await eventually { harness.events.snapshot().contains(.failed(failure)) }
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
    }
    func testPausedNaturalEOFPreservesTailUntilExplicitResume() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.setPaused(true, readinessCycle: 1)
        _ = await harness.pipeline.debugSnapshot()
        let flushCount = harness.renderer.snapshot().flushes.count
        harness.demux.emit(.endOfStream)
        await drainPipeline(harness)
        let pausedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(pausedSnapshot.isTerminal)
        XCTAssertEqual(harness.renderer.snapshot().flushes.count, flushCount)
        XCTAssertEqual(harness.clock.snapshot().rate, 0)
        harness.pipeline.setPaused(false, readinessCycle: 2)
        harness.pipeline.setPlaybackRate(1)
        try await eventually { harness.clock.snapshot().rate == 1 }
        try await eventually { harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 2 } }
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        harness.clock.setTime(CMTime(value: 1, timescale: 4))
        try await eventually { harness.events.snapshot().contains(.stopped) }
    }
    func testResumeAfterFinalVideoFrameStillPlaysRemainingFiniteAudioTail() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.pipeline.setPlaybackRate(1)
        harness.demux.emit(.endOfStream)
        try await eventually { harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 2 } }
        let acceptedVideoEnd = try XCTUnwrap(harness.renderer.naturalEOFAcceptedEndPTS)
        XCTAssertLessThan(CMTimeCompare(acceptedVideoEnd, CMTime(value: 1, timescale: 5)), 0)
        harness.clock.setTime(CMTime(value: 1, timescale: 5))
        harness.pipeline.setPaused(true, readinessCycle: 1)
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.setPaused(false, readinessCycle: 2)
        harness.pipeline.setPlaybackRate(1)
        try await eventually { harness.clock.snapshot().rate == 1 }
        XCTAssertNil(harness.renderer.naturalEOFAcceptedEndPTS,
            "The audio-only reanchor clears the already consumed video queue")
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        XCTAssertGreaterThanOrEqual(CMTimeCompare(harness.clock.currentTime, CMTime(value: 1, timescale: 5)), 0)
        harness.clock.setTime(CMTime(value: 1, timescale: 4))
        try await eventually { harness.events.snapshot().contains(.stopped) }
        XCTAssertFalse(harness.events.snapshot().contains { if case .failed = $0 { true } else { false } })
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
    }
    func testExplicitStopCancelsNaturalTailWaitWithoutAdvancingClock() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        harness.demux.emit(.endOfStream)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        await harness.pipeline.stop()
        let stoppedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(stoppedSnapshot.isTerminal)
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
        await drainPipeline(harness)
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
    }
    func testNaturalEOFWaitsForDelayedPassthroughProcessingCompletion() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(id: 1,
            generation: generation, pts: .zero, duration: CMTime(value: 1, timescale: 4))))
        harness.processor.setAutomaticallyCompletes(false)
        harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
            id: 0, generation: generation, pts: .zero, interlaced: false)))
        harness.demux.emit(.endOfStream)
        try await eventually { !harness.processor.snapshot().metadata.isEmpty }
        harness.clock.setTime(CMTime(value: 1, timescale: 4))
        await drainPipelineAfterScheduledPollTick(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.stopped),
            "Even a clock beyond the audio tail cannot discard in-flight video processing")
        // Keep the next anchor inside retained media after observing the blocked drain.
        harness.clock.setTime(.zero)
        harness.processor.completePending()
        try await eventually { !harness.renderer.snapshot().frames.isEmpty }
        harness.clock.setTime(CMTime(value: 1, timescale: 4))
        try await eventually { harness.events.snapshot().contains(.stopped) }
    }
    func testEndCancellationAndFailureUseDistinctTerminalPaths() async throws {
        let ended = makeHarness()
        let endedGeneration = try await configure(ended)
        let rendererFlushCount = ended.renderer.snapshot().flushes.count
        let audioFlushCount = ended.audio.snapshot().flushes.count
        ended.demux.emit(.endOfStream)
        try await eventually { ended.events.snapshot().contains(.stopped) }
        XCTAssertTrue(ended.decoder.snapshot().contains { operation in
            if case .transitionDrainAndInvalidate = operation { return true }
            return false
        })
        XCTAssertEqual(ended.renderer.snapshot().flushes.count, rendererFlushCount + 1)
        XCTAssertEqual(ended.renderer.snapshot().flushes.last, endedGeneration)
        XCTAssertEqual(ended.audio.snapshot().flushes.count, audioFlushCount + 1)
        XCTAssertEqual(ended.audio.snapshot().flushes.last, endedGeneration)
        XCTAssertEqual(ended.display.snapshot().last, "clear")

        let cancelled = makeHarness()
        _ = try await configure(cancelled)
        await cancelled.pipeline.stop()
        try await eventually { cancelled.events.snapshot().contains(.stopped) }
        cancelled.demux.emit(.cancelled)
        cancelled.pipeline.receive(failure: .metalCommand("late"), generation: (await cancelled.pipeline.debugSnapshot()).generation)
        await drainPipeline(cancelled)
        XCTAssertFalse(cancelled.events.snapshot().contains { if case .failed = $0 { true } else { false } })

        let failed = makeHarness()
        let generation = try await configure(failed)
        failed.pipeline.receive(failure: .renderTextureMapping, generation: generation)
        failed.pipeline.receive(failure: .metalCommand("second"), generation: generation)
        try await eventually { failed.events.snapshot().contains(.failed(.renderTextureMapping)) }
        XCTAssertEqual(failed.events.snapshot().filter { if case .failed = $0 { true } else { false } }.count, 1)
        XCTAssertFalse(failed.decoder.snapshot().contains { operation in
            if case .transitionDrainAndInvalidate = operation { return true }
            return false
        })
    }
    func testEOSAndConcurrentExplicitStopAwaitAudioRemovalBeforeOneTerminalCompletion() async throws {
        let harness = makeHarness()
        _ = try await configure(harness)
        harness.audio.stopAutomaticallyCompletes = false

        harness.demux.emit(.endOfStream)
        try await eventually { harness.audio.snapshot().isStopWaiting }
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        XCTAssertFalse(harness.display.snapshot().contains("clear"))

        let stopStarted = PipelineLockedFlag()
        let stopFinished = PipelineLockedFlag()
        let explicitStop = Task {
            stopStarted.set()
            await harness.pipeline.stop()
            stopFinished.set()
        }
        try await eventually { stopStarted.value }
        for _ in 0..<5 { await Task.yield() }
        await drainPipeline(harness)
        XCTAssertFalse(stopFinished.value)
        XCTAssertEqual(harness.audio.snapshot().stops, 1)

        harness.audio.completeStop()
        await explicitStop.value
        XCTAssertTrue(stopFinished.value)
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
        XCTAssertEqual(harness.display.snapshot().filter { $0 == "clear" }.count, 1)
        XCTAssertEqual(harness.audio.snapshot().stops, 1)
    }
    func testNormalStopDoesNotReturnOrPublishUntilDisplayClearCompletes() async throws {
        let harness = makeHarness()
        _ = try await configure(harness)
        harness.display.clearAutomaticallyCompletes = false
        let stopFinished = PipelineLockedFlag()

        let stop = Task {
            await harness.pipeline.stop()
            stopFinished.set()
        }
        try await eventually { harness.display.isClearWaiting }

        XCTAssertFalse(stopFinished.value)
        XCTAssertFalse(harness.events.snapshot().contains(.stopped))
        harness.display.completeClear()
        await stop.value

        XCTAssertTrue(stopFinished.value)
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
    }
    func testNormalStopHasAggregateDeadlineWhenComponentAndDisplayCallbacksHang() async throws {
        let harness = makeHarness()
        _ = try await configure(harness)
        harness.audio.stopAutomaticallyCompletes = false
        harness.display.clearAutomaticallyCompletes = false

        let stop = Task { await harness.pipeline.stop() }
        try await eventually { harness.audio.snapshot().isStopWaiting }
        await stop.value

        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
        XCTAssertTrue(harness.display.isClearWaiting)

        harness.audio.completeStop()
        harness.display.completeClear()
        await drainPipeline(harness)
        XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
    }
    func testFailureIsNotPublishedUntilDisplayClearCompletes() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.display.clearAutomaticallyCompletes = false

        harness.pipeline.receive(failure: .renderTextureMapping, generation: generation)
        try await eventually { harness.display.isClearWaiting }
        let stopStarted = PipelineLockedFlag()
        let stopFinished = PipelineLockedFlag()
        let stop = Task {
            stopStarted.set()
            await harness.pipeline.stop()
            stopFinished.set()
        }
        try await eventually { stopStarted.value }
        for _ in 0..<5 { await Task.yield() }
        await drainPipeline(harness)

        XCTAssertFalse(harness.events.snapshot().contains(.failed(.renderTextureMapping)))
        XCTAssertFalse(stopFinished.value)
        harness.display.completeClear()
        await stop.value
        try await eventually {
            harness.events.snapshot().contains(.failed(.renderTextureMapping))
        }
        XCTAssertTrue(stopFinished.value)
    }
    func testStopWaitsForFailureTeardownBeforeDisplayClearStarts() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.stopAutomaticallyCompletes = false

        harness.pipeline.receive(failure: .renderTextureMapping, generation: generation)
        try await eventually { harness.audio.snapshot().isStopWaiting }

        let stopStarted = PipelineLockedFlag()
        let stopFinished = PipelineLockedFlag()
        let stop = Task {
            stopStarted.set()
            await harness.pipeline.stop()
            stopFinished.set()
        }
        try await eventually { stopStarted.value }
        for _ in 0..<5 { await Task.yield() }
        await drainPipeline(harness)

        XCTAssertFalse(stopFinished.value)
        XCTAssertFalse(harness.events.snapshot().contains(.failed(.renderTextureMapping)))

        harness.audio.completeStop()
        await stop.value

        XCTAssertTrue(stopFinished.value)
        XCTAssertTrue(harness.events.snapshot().contains(.failed(.renderTextureMapping)))
    }
    func testNormalStopIsolatesAssemblerDrainFailuresAndStartsAsyncDecoderDrain() async throws {
        enum Stage { case videoDrain, audioDrain }
        for stage in [Stage.videoDrain, .audioDrain] {
            let harness = makeHarness()
            _ = try await configure(harness)
            switch stage {
            case .videoDrain:
                harness.assemblers.video.drainError = .videoDecode(-101)
            case .audioDrain:
                harness.assemblers.audio.drainError = .audioFallbackDecode(-102)
            }

            await harness.pipeline.stop()

            XCTAssertEqual(harness.assemblers.video.drainCount, 1)
            XCTAssertEqual(harness.assemblers.audio.drainCount, 1)
            XCTAssertTrue(harness.decoder.snapshot().contains { operation in
                if case .transitionDrainAndInvalidate = operation { return true }
                return false
            })
            XCTAssertEqual(harness.audio.snapshot().stops, 1)
            XCTAssertEqual(harness.display.snapshot().suffix(2), ["pause", "clear"])
            XCTAssertEqual(harness.events.snapshot().filter { $0 == .stopped }.count, 1)
        }
    }
    func testOneHundredRandomizedOldCallbacksNeverReachPresentation() async throws {
        var generator = SeededGenerator(seed: 0xC0FFEE)
        for iteration in 0..<100 {
            let harness = makeHarness()
            let oldGeneration = try await configure(harness)
            let replacementFingerprint = MediaFormatFingerprint(bytes: Data([UInt8(iteration + 17)]))
            harness.pipeline.receive(video: .format(
                try PlaybackFakeMedia.videoFormat(), replacementFingerprint
            ))
            harness.pipeline.receive(audio: .format(
                try PlaybackFakeMedia.audioConfiguration(fingerprint: replacementFingerprint)
            ))
            try await eventually { (await harness.pipeline.debugSnapshot()).generation.rawValue > oldGeneration.rawValue }
            let current = (await harness.pipeline.debugSnapshot()).generation
            harness.audio.setReady(true)
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: 1,
                generation: current,
                pts: .zero,
                duration: CMTime(value: 1, timescale: 2)
            )))
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: 200,
                generation: current,
                randomAccess: true
            )))
            // Generation advancement precedes the queued RAP/configure work.
            // A decoder callback can only carry this generation's real identity
            // after that configuration has reached the decoder.
            try await eventually {
                harness.decoder.snapshot().containsConfiguration(current)
            }
            var callbacks = [
                try PlaybackFakeMedia.decodedFrame(id: 1, generation: oldGeneration, pts: .zero, interlaced: false),
                try PlaybackFakeMedia.decodedFrame(id: 2, generation: current, pts: .zero, interlaced: false),
                try PlaybackFakeMedia.decodedFrame(
                    id: 3,
                    generation: current,
                    pts: CMTime(value: 1, timescale: 25),
                    interlaced: false
                ),
                try PlaybackFakeMedia.decodedFrame(
                    id: 4,
                    generation: current,
                    pts: CMTime(value: 2, timescale: 25),
                    interlaced: false
                ),
            ]
            callbacks.shuffle(using: &generator)
            for callback in callbacks { harness.pipeline.receive(decoder: harness.frameEvent(callback)) }
            try await eventually { harness.renderer.snapshot().frames.contains { $0.generation == current } }
            XCTAssertFalse(harness.renderer.snapshot().frames.contains { $0.generation == oldGeneration })
            await harness.pipeline.stop()
        }
    }
}
