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

final class PlaybackPipelineStartupAndAnchorTests: XCTestCase, PlaybackPipelineTestSupport {
    func testOutputRateActivationKeepsControllerReadinessCycle() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.setPlaybackRate(1)
        _ = await harness.pipeline.debugSnapshot()

        try await openInitialSharedTimeline(harness, generation: generation)

        XCTAssertTrue(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 99)))
    }
    func testOutputSuspensionKeepsControllerReadinessCycle() async throws {
        let clock = RenderSynchronizerClock(
            synchronizer: AVSampleBufferRenderSynchronizer()
        )
        let harness = makeHarness(clockOverride: clock)
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA4]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation == MediaGeneration(rawValue: 1)
        }
        let generation = await harness.pipeline.debugSnapshot().generation
        let observedRate = await harness.pipeline.setRateZeroAndReadBack()
        XCTAssertEqual(observedRate, 0)

        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        try await eventually {
            harness.events.snapshot().contains {
                if case .ready = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
    }
    func testAuthorizedOutputRateStartsAfterSharedAnchor() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.setPlaybackRate(1)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.clock.snapshot().rate, 0)

        try await openInitialSharedTimeline(harness, generation: generation)

        XCTAssertEqual(harness.clock.snapshot().anchors.first?.2, 0)
        XCTAssertEqual(harness.clock.snapshot().rate, 1)
    }
    func testAuthorizedOutputRateStartsAfterAudioOnlyAnchor() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA3]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation == MediaGeneration(rawValue: 1)
        }
        let generation = await harness.pipeline.debugSnapshot().generation
        harness.pipeline.setPlaybackRate(1)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.clock.snapshot().rate, 0)

        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(harness.clock.snapshot().anchors.first?.2, 0)
        XCTAssertEqual(harness.clock.snapshot().rate, 1)
    }
    func testAuthorizedOutputRateResumesAfterDisplayReanchor() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.setPlaybackRate(1)
        try await openInitialSharedTimeline(harness, generation: generation)

        harness.pipeline.displayModeSwitchStarted()
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.clock.snapshot().rate, 0)

        harness.pipeline.displayModeSwitchEnded()
        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.clock.snapshot().rate, 1)
    }
    func testRevokedOutputRateStaysZeroAfterDisplayReanchor() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.setPlaybackRate(1)
        try await openInitialSharedTimeline(harness, generation: generation)

        harness.pipeline.setPlaybackRate(0)
        harness.pipeline.displayModeSwitchStarted()
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.displayModeSwitchEnded()

        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.clock.snapshot().rate, 0)
    }
    func testDisplaySwitchAndUserPauseRemainIndependentUntilBothAreReleased() async throws {
        for pauseFirst in [false, true] {
            for endBeforeResume in [false, true] {
                let harness = makeHarness()
                let generation = try await configure(harness)
                harness.pipeline.setPlaybackRate(1)
                try await openInitialSharedTimeline(harness, generation: generation)
                if pauseFirst { harness.pipeline.setPaused(true, readinessCycle: 1) }
                harness.pipeline.displayModeSwitchStarted()
                if !pauseFirst { harness.pipeline.setPaused(true, readinessCycle: 1) }
                if endBeforeResume { harness.pipeline.displayModeSwitchEnded() }
                _ = await harness.pipeline.debugSnapshot()
                XCTAssertEqual(harness.clock.snapshot().rate, 0)
                XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)

                harness.pipeline.setPaused(false, readinessCycle: 2)
                harness.pipeline.setPlaybackRate(1)
                _ = await harness.pipeline.debugSnapshot()
                if !endBeforeResume {
                    XCTAssertEqual(harness.clock.snapshot().rate, 0, "显示设备未就绪时不能推进内容")
                    XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
                    harness.pipeline.displayModeSwitchEnded()
                }
                try await eventually { harness.clock.snapshot().rate == 1 }
                XCTAssertEqual(harness.clock.snapshot().anchors.count, 2)
                harness.pipeline.displayModeSwitchEnded()
                _ = await harness.pipeline.debugSnapshot()
                XCTAssertEqual(harness.clock.snapshot().anchors.count, 2, "重复结束通知不能重复恢复时钟")
            }
        }
    }
    func testOutputRouteLossCannotReusePreviousRateGrant() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.setPlaybackRate(1)
        try await openInitialSharedTimeline(harness, generation: generation)

        harness.pipeline.receive(audioReadiness: .outputRouteUnavailable,
            generation: generation)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.clock.snapshot().rate, 0)

        harness.pipeline.receive(audioReadiness: .outputRouteAvailable,
            generation: generation)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.clock.snapshot().rate, 0)
    }
    func testStartPublishesInitialBufferingPhaseExactlyOnce() async {
        let harness = makeHarness()

        harness.pipeline.start(
            url: makeRequest().streamURL,
            readinessCycle: 7,
            initiallyPaused: false
        )
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.refreshReadiness()
        harness.pipeline.refreshReadiness()
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(
            harness.events.snapshot().filter {
                $0 == .phase(.buffering, readinessCycle: 7)
            },
            [.phase(.buffering, readinessCycle: 7)]
        )
    }
    func testAudioConfigurationUsesActiveSourceTrackExtradata() async throws {
        let sourceExtradata = Data([0x13, 0x88, 0x42])
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks(
            audioExtradata: sourceExtradata
        )))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA8]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(
                fingerprint: fingerprint,
                decoderExtradata: sourceExtradata
            )
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))

        try await eventually { harness.audio.snapshot().configured.count == 1 }
        XCTAssertEqual(harness.audio.snapshot().configured.last?.3, sourceExtradata)
    }
    func testSystemFactorySynchronizerDoesNotDelayRateChangesForMediaReadiness() {
        let synchronizer = SystemPlaybackPipelineFactory.makeSynchronizer()

        XCTAssertFalse(synchronizer.delaysRateChangeUntilHasSufficientMediaData)
    }
    func testInterruptedInitialStartIsPausedAtomicallyBeforeDemuxBegins() async {
        let harness = makeHarness()
        harness.demux.setStartObservation {
            harness.clock.snapshot().pauses > 0
                && harness.display.snapshot().last == "pause"
        }

        harness.pipeline.start(
            url: makeRequest().streamURL,
            readinessCycle: 1,
            initiallyPaused: true
        )
        let snapshot = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(snapshot.isPaused)
        XCTAssertEqual(harness.demux.snapshot().startedURLs.count, 1)
        XCTAssertEqual(harness.demux.snapshot().startObservations, [true])
        XCTAssertEqual(harness.display.snapshot().last, "pause")
    }
    func testOrdinaryAudioInvalidationDoesNotPublishRecoveringPhase() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)

        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertFalse(harness.events.snapshot().contains {
            if case .phase(.recovering, readinessCycle: _) = $0 { return true }
            return false
        })
    }
    func testOrdinaryUserPauseAndResumeDoNotOpenARecoveryPhaseWindow() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        let phasesBeforePause = harness.events.snapshot().filter {
            if case .phase = $0 { return true }
            return false
        }.count

        harness.pipeline.setPaused(true, readinessCycle: 1)
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.setPaused(false, readinessCycle: 2)
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(
            harness.events.snapshot().filter {
                if case .phase = $0 { return true }
                return false
            }.count,
            phasesBeforePause
        )
    }
    func testAnchorPreparationWaitsForFreshAudioPrerollBeforeStartingSharedClock() async throws {
        let harness = makeHarness(useRealCompressedAudio: true)
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xB3]))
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

        let flushCountBeforePreparation = renderer.snapshot.operations.filter {
            $0 == "flush"
        }.count
        renderer.configureReadiness(ready: true, sufficient: false)
        XCTAssertFalse(renderer.hasSufficientMediaDataForReliablePlaybackStart)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        try await eventually {
            renderer.snapshot.operations.filter { $0 == "flush" }.count
                == flushCountBeforePreparation + 1
        }
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(renderer.hasSufficientMediaDataForReliablePlaybackStart)

        XCTAssertFalse(audio.pipeline.isReadyForPlayback)
        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertEqual(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            flushCountBeforePreparation + 1
        )

        renderer.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 2),
            duration: CMTime(value: 1, timescale: 2)
        )))

        try await eventually {
            audio.pipeline.isReadyForPlayback
                && harness.clock.snapshot().anchors.count == 1
                && harness.events.snapshot().filter {
                    if case .ready = $0 { return true }
                    return false
                }.count == 1
        }
        XCTAssertEqual(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            flushCountBeforePreparation + 1,
            "fresh preroll must complete the existing anchor transaction without flushing twice"
        )
    }
    func testResumeAnchorPreparationWaitsForFreshAudioPrerollAndDoesNotFlushTwice()
        async throws {
        let harness = makeHarness(useRealCompressedAudio: true)
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xB4]))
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

        let audio = try XCTUnwrap(harness.compressedAudio)
        let renderer = try XCTUnwrap(audio.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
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

        try await eventually {
            audio.pipeline.isReadyForPlayback
                && harness.clock.snapshot().anchors.count == 1
                && harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        let flushesAfterFirstOpen = renderer.snapshot.operations.filter {
            $0 == "flush"
        }.count

        harness.pipeline.setPaused(true, readinessCycle: 1)
        try await eventually { (await harness.pipeline.debugSnapshot()).isPaused }

        renderer.configureReadiness(ready: true, sufficient: false)
        harness.pipeline.setPaused(false, readinessCycle: 2)
        try await eventually {
            renderer.snapshot.operations.filter { $0 == "flush" }.count
                == flushesAfterFirstOpen + 1
                && !audio.pipeline.isReadyForPlayback
        }
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
        XCTAssertEqual(
            harness.events.snapshot().filter {
                if case .ready = $0 { return true }
                return false
            }.count,
            1
        )
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 2)))
        XCTAssertEqual(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            flushesAfterFirstOpen + 1
        )

        renderer.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 2),
            duration: CMTime(value: 1, timescale: 2)
        )))

        try await eventually {
            audio.pipeline.isReadyForPlayback
                && harness.clock.snapshot().anchors.count == 2
                && harness.events.snapshot().contains(.ready(readinessCycle: 2))
        }
        XCTAssertEqual(
            harness.events.snapshot().filter {
                if case .ready = $0 { return true }
                return false
            }.count,
            2
        )
        XCTAssertEqual(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            flushesAfterFirstOpen + 1,
            "fresh preroll must finish the completed second preparation, not begin a third flush"
        )
    }
    func testResumeActiveOutputFromRouteRecoveryPublishesPreparingForSampleBufferAndGuardsSystemPause() async throws {
        let pipeline = FakeControllerPipeline()
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let owner = try PlaybackAudioSessionOwner(
            registry: registry,
            sdk: FakeAudioSessionSDK(initialPorts: [.hdmi])
        )
        let controller = makeRoutedPlaybackController(
            factory: FakeControllerPipelineFactory([pipeline]),
            audioSessionOwner: owner
        )
        let states = PlaybackStreamRecorder<PlaybackState>()
        let stateStream = await controller.events()
        let collector = Task { for await value in stateStream { states.append(value) } }
        defer { collector.cancel() }

        let request = makeRequest(title: "route-recovery-sb")
        await controller.play(request)
        try await eventually { pipeline.snapshot().starts.count == 1 }
        pipeline.emit(.ready(readinessCycle: 0))
        try await eventually {
            if case .playing = states.snapshot.last { return true }
            return false
        }

        // Suspend output for route loss, then recover route: SampleBuffer must publish
        // .preparing(request) rather than premature .playing(request) until pipeline emits .ready.
        await controller.suspendActiveOutputForRouteUnavailable()
        await controller.resumeActiveOutputFromRouteRecovery()
        let stateAfterRecovery = await controller.currentStateForTesting
        XCTAssertEqual(stateAfterRecovery, .preparing(request))

        // Once the pipeline reopens readiness and emits .ready, state transitions to .playing.
        let cycle = pipeline.snapshot().pauses.last?.1 ?? 0
        pipeline.emit(.ready(readinessCycle: cycle))
        try await eventually {
            if case .playing = states.snapshot.last { return true }
            return false
        }
        await controller.stop()
    }
    func testAudioOnlyReadinessDoesNotWaitForVideoInformation() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA1]))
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
            duration: CMTime(value: 1, timescale: 2)
        )))

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertFalse(harness.events.snapshot().contains {
            if case .mediaInformation = $0 { return true }
            return false
        })
    }
    func testAudioOnlyReadinessAnchorsClockAndResumesAtRateOne() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA2]))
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
            duration: CMTime(value: 1, timescale: 2)
        )))

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
                && harness.clock.snapshot().anchors.count == 1
        }
        let openingAnchor = try XCTUnwrap(harness.clock.snapshot().anchors.first)
        XCTAssertEqual(CMTimeCompare(openingAnchor.0, .zero), 0)
        XCTAssertEqual(openingAnchor.2, 0)

        let pausesBeforePause = harness.clock.snapshot().pauses
        harness.pipeline.setPaused(true, readinessCycle: 1)
        try await eventually { (await harness.pipeline.debugSnapshot()).isPaused }
        XCTAssertGreaterThan(harness.clock.snapshot().pauses, pausesBeforePause)

        harness.pipeline.setPaused(false, readinessCycle: 2)
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 2))
                && harness.clock.snapshot().anchors.count == 2
        }
        let resumedAnchor = try XCTUnwrap(harness.clock.snapshot().anchors.last)
        XCTAssertEqual(CMTimeCompare(resumedAnchor.0, .zero), 0)
        XCTAssertEqual(resumedAnchor.2, 0)
    }
    func testAudioOnlyResumeNeverReanchorsBeforeRecoveryFloor() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA3]))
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
            pts: CMTime(value: 10, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
                && harness.clock.snapshot().anchors.count == 1
        }

        // Keep a retained audio interval that starts before the running clock
        // while still covering it. A resume must not use that old first PTS as
        // a new anchor.
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 20, timescale: 1)
        )))
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.setPaused(true, readinessCycle: 1)
        try await eventually { (await harness.pipeline.debugSnapshot()).isPaused }

        harness.pipeline.setPaused(false, readinessCycle: 2)
        try await eventually { harness.events.snapshot().filter {
            if case .ready = $0 { return true }
            return false
        }.count == 2 }

        let anchors = harness.clock.snapshot().anchors
        XCTAssertEqual(anchors.count, 2)
        XCTAssertGreaterThanOrEqual(CMTimeCompare(anchors[1].0, anchors[0].0), 0)
    }
    func testAudioOnlyReadinessWaitsForDisplayModeAnchorBeforePublishingReady() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA4]))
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
            pts: CMTime(value: 4, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
                && harness.clock.snapshot().anchors.count == 1
        }

        harness.pipeline.displayModeSwitchStarted()
        harness.pipeline.refreshReadiness()
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.events.snapshot().filter {
            if case .ready = $0 { return true }
            return false
        }.count, 1)

        harness.pipeline.displayModeSwitchEnded()
        try await eventually {
            harness.events.snapshot().filter {
                if case .ready = $0 { return true }
                return false
            }.count == 2 && harness.clock.snapshot().anchors.count == 2
        }
    }
    func testAudioOnlyAnchorPreparationIgnoresSynchronousReadinessReentry() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA5]))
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
            pts: CMTime(value: 6, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
                && harness.clock.snapshot().anchors.count == 1
        }
        let resetsBeforeResume = harness.renderer.snapshot().resets

        harness.audio.setSynchronousReadinessCallback(onPrepare: true, maxCallbacks: 4) {
            [pipeline = harness.pipeline] generation in
            pipeline.receive(audioReadiness: .available, generation: generation)
        }
        harness.pipeline.setPaused(true, readinessCycle: 1)
        try await eventually { (await harness.pipeline.debugSnapshot()).isPaused }
        harness.pipeline.setPaused(false, readinessCycle: 2)
        try await eventually {
            harness.clock.snapshot().anchors.count == 2
                && harness.events.snapshot().filter {
                    if case .ready = $0 { return true }
                    return false
                }.count == 2
        }

        let events = harness.events.snapshot()
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 2)
        XCTAssertEqual(events.filter {
            if case .ready = $0 { return true }
            return false
        }.count, 2)
        XCTAssertEqual(harness.audio.synchronousReadinessCallbackCountSnapshot, 1)
        XCTAssertEqual(harness.renderer.snapshot().resets, resetsBeforeResume + 1)
    }
    func testControllerReplacesPresentationSubscriptionAndFinishesTerminalWithNil() async throws {
        let firstContext = PlaybackPresentationContext()
        let secondContext = PlaybackPresentationContext()
        let first = FakeControllerPipeline(presentationContext: firstContext)
        let second = FakeControllerPipeline(presentationContext: secondContext)
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([first, second]))
        await controller.play(makeRequest(title: "first"))
        let firstPresentations = try await controller.presentations()
        var firstIterator = firstPresentations.makeAsyncIterator()

        let firstReplacement = await firstIterator.next()
        XCTAssertEqual(
            firstReplacement?.desired?.identity.backendIdentity,
            firstReplacement?.desired?.identity.outputLifecycleEpoch.backendIdentity
        )
        guard case let .sampleBuffer(streamContext)? = firstReplacement?.desired?.presentation else {
            return XCTFail("controller没有发布sample buffer presentation")
        }
        XCTAssertTrue(streamContext === firstContext)

        await controller.play(makeRequest(title: "second"))
        let firstTerminal = await firstIterator.next()
        XCTAssertNil(firstTerminal?.desired)
        let afterFirstTerminal = await firstIterator.next()
        XCTAssertNil(afterFirstTerminal)

        let secondPresentations = try await controller.presentations()
        var secondIterator = secondPresentations.makeAsyncIterator()
        let nextSecondReplacement = await secondIterator.next()
        let secondReplacement = try XCTUnwrap(nextSecondReplacement)
        guard case let .sampleBuffer(replacementContext)? = secondReplacement.desired?.presentation else {
            return XCTFail("controller没有发布第二个sample buffer presentation")
        }
        XCTAssertTrue(replacementContext === secondContext)
        XCTAssertNotEqual(
            firstReplacement?.desired?.identity,
            secondReplacement.desired?.identity
        )

        second.emit(.failed(.demuxRead(-1)))
        let nextTerminal = await secondIterator.next()
        let terminal = try XCTUnwrap(nextTerminal)
        XCTAssertNil(terminal.desired)
        let afterTerminal = await secondIterator.next()
        XCTAssertNil(afterTerminal)
    }
    func testControllerStopFinishesPresentationSubscriptionWithNil() async throws {
        let pipeline = FakeControllerPipeline(presentationContext: PlaybackPresentationContext())
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([pipeline]))
        await controller.play(makeRequest())
        let presentations = try await controller.presentations()
        var iterator = presentations.makeAsyncIterator()
        let prepared = await iterator.next()
        XCTAssertNotNil(prepared?.desired)

        await controller.stop()

        let terminal = await iterator.next()
        XCTAssertNil(terminal?.desired)
        let afterTerminal = await iterator.next()
        XCTAssertNil(afterTerminal)
    }
    func testReplacementPlayFinishesPresentationBeforeBlockedPredecessorTeardown() async throws {
        let first = FakeControllerPipeline(presentationContext: PlaybackPresentationContext())
        first.stopAutomaticallyCompletes = false
        let second = FakeControllerPipeline(presentationContext: PlaybackPresentationContext())
        let controller = makeRoutedPlaybackController(
            factory: FakeControllerPipelineFactory([first, second])
        )
        await controller.play(makeRequest(title: "first"))
        let presentations = try await controller.presentations()
        let capture = PresentationReplacementCapture()
        let receivedMounted = expectation(description: "收到首个presentation")
        let receivedTerminal = expectation(description: "旧presentation订阅先于前驱teardown结束")
        let consumer = Task {
            var iterator = presentations.makeAsyncIterator()
            let mounted = await iterator.next()
            await capture.store(mounted)
            receivedMounted.fulfill()
            let terminal = await iterator.next()
            await capture.store(terminal)
            receivedTerminal.fulfill()
        }
        await fulfillment(of: [receivedMounted], timeout: 0.5)
        let mounted = await capture.value
        XCTAssertNotNil(mounted?.desired)

        let secondRequest = makeRequest(title: "second")
        let replacementPlay = Task { await controller.play(secondRequest) }
        try await eventually { first.snapshot().isStopWaiting }
        XCTAssertEqual(first.snapshot().completedStopCount, 0)

        await fulfillment(of: [receivedTerminal], timeout: 0.5)
        let terminal = await capture.value
        XCTAssertNil(terminal?.desired)
        XCTAssertEqual(first.snapshot().completedStopCount, 0)

        first.completeStop()
        await replacementPlay.value
        await consumer.value
        await controller.stop()
    }
    func testControllerMetricsProviderRetainsFailedSessionCollectorUntilExplicitStop() async throws {
        let firstMetrics = PlaybackMetrics(
            channelID: "first",
            now: { 60 },
            residentMemoryProvider: { 11 }
        )
        firstMetrics.recordDecoderCallback()
        let secondMetrics = PlaybackMetrics(
            channelID: "second",
            now: { 60 },
            residentMemoryProvider: { 22 }
        )
        let first = FakeControllerPipeline(metrics: firstMetrics)
        let second = FakeControllerPipeline(metrics: secondMetrics)
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([first, second]))

        let idleSnapshot = await controller.playbackMetricsSnapshot(window: .seconds(60))
        XCTAssertNil(idleSnapshot)
        await controller.play(makeRequest(title: "first"))
        let firstSnapshot = await controller.playbackMetricsSnapshot(window: .seconds(60))
        XCTAssertEqual(firstSnapshot?.residentMemoryBytes, 11)
        await controller.play(makeRequest(title: "second"))
        let secondSnapshot = await controller.playbackMetricsSnapshot(window: .seconds(60))
        XCTAssertEqual(secondSnapshot?.residentMemoryBytes, 22)
        second.emit(.failed(.demuxRead(-1)))
        try await eventually {
            if case .failed = await controller.currentStateForTesting { return true }
            return false
        }
        let failedSnapshot = await controller.playbackMetricsSnapshot(window: .seconds(60))
        XCTAssertEqual(failedSnapshot?.residentMemoryBytes, 22)

        await controller.stop()
        let stoppedSnapshot = await controller.playbackMetricsSnapshot(window: .seconds(60))
        XCTAssertNil(stoppedSnapshot)
    }
    func testControllerActivatesAudioSessionBeforeCreatingAndStartingPipeline() async {
        let trace = LockedControllerStartupTrace()
        let pipeline = FakeControllerPipeline()
        let owner = FakePlaybackAudioSessionOwner(
            onAcquire: { trace.append(.activated) }
        )
        let factory = FakeControllerPipelineFactory(
            [pipeline],
            onMakePipeline: { trace.append(.pipelineFactoryCalled) }
        )
        let controller = makeRoutedPlaybackController(
            factory: factory,
            audioSessionOwner: owner.realOwner
        )
        let request = makeRequest()

        await controller.play(request)

        if factory.makeCountSnapshot == 0 {
            let safety = owner.registry.executor.safetyIngress.snapshot
            let context = owner.registry.outputResourceContextSnapshot()
            let attachment = XCTAttachment(string: "启动失败安全快照：\(safety)；资源阶段：\(String(describing: context?.phase))；是否仍有acquisition票：\(context?.sourceTask != nil)")
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(owner.callCountSnapshot, 1)
        XCTAssertEqual(trace.snapshot, [.activated, .pipelineFactoryCalled])
        XCTAssertEqual(factory.makeCountSnapshot, 1)
        XCTAssertEqual(pipeline.snapshot().starts, [request.streamURL])
    }
    func testControllerDoesNotCreatePipelineWhenAudioSessionActivationFails() async {
        let pipeline = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([pipeline])
        let owner = FakePlaybackAudioSessionOwner(
            error: FakePlaybackAudioSessionOwnerError.activation
        )
        let controller = makeRoutedPlaybackController(
            factory: factory,
            audioSessionOwner: owner.realOwner
        )

        await controller.play(makeRequest())

        guard case let .failed(failure) = await controller.currentStateForTesting else {
            return XCTFail("激活失败必须发布 failed 状态")
        }
        XCTAssertEqual(failure.code, "audio.session.activate")
        XCTAssertNotNil(failure.diagnosticCode)
        XCTAssertTrue(failure.userMessage.contains("音频会话激活失败"))
        XCTAssertEqual(owner.callCountSnapshot, 1)
        XCTAssertEqual(factory.makeCountSnapshot, 0)
        XCTAssertTrue(pipeline.snapshot().starts.isEmpty)
    }
    func testControllerPublishesIdlePreparingPlayingPauseResumeAndStopped() async throws {
        let fake = FakeControllerPipeline()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([fake]))
        var events = await controller.events().makeAsyncIterator()
        let request = makeRequest()

        let idle = await events.next()
        XCTAssertEqual(idle, .idle)
        await controller.play(request)
        let preparing = await events.next()
        XCTAssertEqual(preparing, .preparing(request))
        fake.emit(.ready(readinessCycle: 0))
        let playing = await events.next()
        XCTAssertEqual(playing, .playing(request))

        await controller.setPaused(true)
        let paused = await events.next()
        XCTAssertEqual(paused, .paused(request))
        fake.emit(.ready(readinessCycle: 0))
        try await drainControllerEvents(via: fake, on: controller, sentinelWidth: 1_920)
        let stablePaused = await controller.currentStateForTesting
        XCTAssertEqual(stablePaused, .paused(request))
        await controller.setPaused(false)
        let resumePreparing = await events.next()
        XCTAssertEqual(resumePreparing, .preparing(request))
        fake.emit(.ready(readinessCycle: 2))
        let resumed = await events.next()
        XCTAssertEqual(resumed, .playing(request))

        await controller.stop()
        let stopped = await events.next()
        XCTAssertEqual(stopped, .stopped)
        XCTAssertEqual(fake.snapshot().pauses.map(\.0), [true, false])
        XCTAssertEqual(fake.snapshot().pauses.map(\.1), [1, 2])
        XCTAssertEqual(fake.snapshot().stopCount, 1)
    }
    func testControllerMapsPipelineRecoveringPhaseButPreservesUserPause() async throws {
        let fake = FakeControllerPipeline()
        let request = makeRequest()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([fake]))
        await controller.play(request)
        fake.emit(.ready(readinessCycle: 0))
        try await eventually { await controller.currentStateForTesting == .playing(request) }

        fake.emit(.phase(.recovering, readinessCycle: 0))
        try await eventually { await controller.currentStateForTesting == .recovering(request) }

        await controller.setPaused(true)
        fake.emit(.phase(.recovering, readinessCycle: 1))
        for _ in 0..<10 { await Task.yield() }
        let state = await controller.currentStateForTesting
        XCTAssertEqual(state, .paused(request))
    }
    func testReplacementAndExplicitCancellationNeverPublishCancelledFailure() async throws {
        let first = FakeControllerPipeline()
        let second = FakeControllerPipeline()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([first, second]))
        var events = await controller.events().makeAsyncIterator()
        _ = await events.next()

        let request1 = makeRequest(title: "one")
        let request2 = makeRequest(title: "two")
        await controller.play(request1)
        let preparing1 = await events.next()
        XCTAssertEqual(preparing1, .preparing(request1))
        await controller.play(request2)
        let preparing2 = await events.next()
        XCTAssertEqual(preparing2, .preparing(request2))
        XCTAssertEqual(first.snapshot().stopCount, 1)

        first.emit(.failed(.cancelled))
        second.emit(.ready(readinessCycle: 0))
        try await eventually { await controller.currentStateForTesting == .playing(request2) }
        let playing2 = await events.next()
        XCTAssertEqual(playing2, .playing(request2))
        await controller.stop()
        let stopped = await events.next()
        XCTAssertEqual(stopped, .stopped)
        second.emit(.failed(.cancelled))
        for _ in 0..<5 { await Task.yield() }
        let state = await controller.currentStateForTesting
        XCTAssertEqual(state, .stopped)
    }
    func testReplacementAndExplicitStopAwaitCompletedTeardownBeforeReturningOrCreating() async throws {
        let first = FakeControllerPipeline()
        first.stopAutomaticallyCompletes = false
        let second = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([first, second])
        let controller = makeRoutedPlaybackController(factory: factory)
        let firstRequest = makeRequest(title: "first")
        let secondRequest = makeRequest(title: "second")
        await controller.play(firstRequest)

        let replacementFinished = PipelineLockedFlag()
        let replacement = Task {
            await controller.play(secondRequest)
            replacementFinished.set()
        }
        try await eventually { first.snapshot().isStopWaiting }
        XCTAssertEqual(factory.makeCountSnapshot, 1)
        XCTAssertTrue(second.snapshot().starts.isEmpty)
        XCTAssertFalse(replacementFinished.value)

        first.completeStop()
        await replacement.value
        XCTAssertEqual(first.snapshot().completedStopCount, 1)
        XCTAssertEqual(factory.makeCountSnapshot, 2)
        XCTAssertEqual(second.snapshot().starts, [secondRequest.streamURL])

        second.stopAutomaticallyCompletes = false
        let explicitStopFinished = PipelineLockedFlag()
        let explicitStop = Task {
            await controller.stop()
            explicitStopFinished.set()
        }
        try await eventually { second.snapshot().isStopWaiting }
        XCTAssertFalse(explicitStopFinished.value)
        second.completeStop()
        await explicitStop.value
        XCTAssertTrue(explicitStopFinished.value)
        XCTAssertEqual(second.snapshot().completedStopCount, 1)
    }
    func testExplicitStopDuringReplacementAwaitsSharedTeardownAndCancelsCreation() async throws {
        let first = FakeControllerPipeline()
        first.stopAutomaticallyCompletes = false
        let second = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([first, second])
        let controller = makeRoutedPlaybackController(factory: factory)
        await controller.play(makeRequest(title: "first"))
        let replacementRequest = makeRequest(title: "replacement")

        let replacement = Task {
            await controller.play(replacementRequest)
        }
        try await eventually { first.snapshot().isStopWaiting }

        let stopStarted = PipelineLockedFlag()
        let stopFinished = PipelineLockedFlag()
        let explicitStop = Task {
            stopStarted.set()
            await controller.stop()
            stopFinished.set()
        }
        try await eventually { stopStarted.value }
        for _ in 0..<10 { await Task.yield() }
        _ = await controller.currentStateForTesting
        XCTAssertFalse(stopFinished.value)
        XCTAssertEqual(factory.makeCountSnapshot, 1)

        first.completeStop()
        await replacement.value
        await explicitStop.value

        XCTAssertTrue(stopFinished.value)
        XCTAssertEqual(first.snapshot().stopCount, 1)
        XCTAssertEqual(factory.makeCountSnapshot, 1)
        XCTAssertTrue(second.snapshot().starts.isEmpty)
        let state = await controller.currentStateForTesting
        XCTAssertEqual(state, .stopped)
    }
    func testPauseCycleRejectsDelayedReadyAndRedundantLifecycleOperationsAreNoOps() async throws {
        let fake = FakeControllerPipeline()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([fake]))
        let request = makeRequest()
        await controller.play(request)
        fake.emit(.ready(readinessCycle: 0))
        try await eventually { await controller.currentStateForTesting == .playing(request) }

        await controller.setPaused(false)
        XCTAssertTrue(fake.snapshot().pauses.isEmpty)
        let stateAfterRedundantResume = await controller.currentStateForTesting
        XCTAssertEqual(stateAfterRedundantResume, .playing(request))

        await controller.setPaused(true)
        await controller.setPaused(true)
        XCTAssertEqual(fake.snapshot().pauses.map(\.0), [true])
        XCTAssertEqual(fake.snapshot().pauses.map(\.1), [1])

        await controller.setPaused(false)
        fake.emit(.ready(readinessCycle: 0))
        try await drainControllerEvents(via: fake, on: controller, sentinelWidth: 1_280)
        let stateAfterStaleReady = await controller.currentStateForTesting
        XCTAssertEqual(stateAfterStaleReady, .preparing(request))
        fake.emit(.ready(readinessCycle: 2))
        try await eventually { await controller.currentStateForTesting == .playing(request) }
        await controller.setPaused(false)
        XCTAssertEqual(fake.snapshot().pauses.map(\.0), [true, false])
        XCTAssertEqual(fake.snapshot().pauses.map(\.1), [1, 2])

        await controller.stop()
        await controller.stop()
        XCTAssertEqual(fake.snapshot().stopCount, 1)
        fake.emit(.ready(readinessCycle: 2))
        fake.emit(.failed(.metalCommand("late")))
        for _ in 0..<5 { await Task.yield() }
        let stateAfterLateEvents = await controller.currentStateForTesting
        XCTAssertEqual(stateAfterLateEvents, .stopped)
    }
    func testTerminalFailureIsStableAndNeverEscapesTheActor() async throws {
        let fake = FakeControllerPipeline()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([fake]))
        var events = await controller.events().makeAsyncIterator()
        _ = await events.next()
        await controller.play(makeRequest())
        _ = await events.next()

        fake.emit(.failed(.demuxRead(-1)))
        let failed = await events.next()
        let expectedFailure = PlaybackFailure(
            code: "demux.read",
            userMessage: "读取频道流失败，请检查网络后重试。\(PlaybackFailure.diagnosticSeparator)FFmpeg 返回码 -1",
            diagnosticCode: "demux.read.status.-1"
        )
        XCTAssertEqual(failed, .failed(expectedFailure))
        fake.emit(.failed(.metalCommand("late")))
        fake.emit(.ready(readinessCycle: 0))
        for _ in 0..<5 { await Task.yield() }
        let stableState = await controller.currentStateForTesting
        XCTAssertEqual(stableState, .failed(expectedFailure))
    }
    func testControllerForwardsPrePlayAndLiveBufferTuning() async throws {
        let first = FakeControllerPipeline()
        let second = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([first, second])
        let controller = makeRoutedPlaybackController(factory: factory)
        let long = PlaybackTuning(videoBufferSeconds: 4, deinterlaceBufferFrames: 16)

        // Set before playing: the pipeline has to be built with it, otherwise a
        // stored setting only takes effect the second time a channel is opened.
        await controller.setTuning(long)
        await controller.play(makeRequest())
        XCTAssertEqual(factory.requestedTuningsSnapshot, [long])
        XCTAssertTrue(first.snapshot().tunings.isEmpty)

        // Changed while playing: applied to the running stream, and remembered
        // for the pipeline built for the next channel.
        let short = PlaybackTuning(videoBufferSeconds: 0.5, deinterlaceBufferFrames: 4)
        await controller.setTuning(short)
        XCTAssertEqual(first.snapshot().tunings, [short])
        await controller.play(makeRequest())
        XCTAssertEqual(factory.requestedTuningsSnapshot, [long, short])
    }
    func testPipelineWaitsForExactAudioAndVideoReadinessThenAnchorsOnce() async throws {
        let harness = makeHarness(requiredVideoFrames: 2)
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        let fingerprint = MediaFormatFingerprint(bytes: Data([1]))
        harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)))
        harness.pipeline.receive(video: .format(try PlaybackFakeMedia.videoFormat(), fingerprint))
        try await eventually { (await harness.pipeline.debugSnapshot()).generation.rawValue == 1 }
        let generation = (await harness.pipeline.debugSnapshot()).generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 0,
            generation: generation,
            randomAccess: true
        )))
        try await eventually {
            harness.decoder.snapshot().containsConfiguration(generation)
        }
        XCTAssertEqual(harness.audio.snapshot().configured.map(\.1), [MediaGeneration(rawValue: 1)])
        harness.audio.setReady(true)

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 79, timescale: 1_000)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1, generation: generation, pts: .zero, interlaced: false
            ),
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 1, timescale: 25),
                interlaced: false
            ),
        ], in: harness)
        await drainPipeline(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 79, timescale: 1_000),
            duration: CMTime(value: 1, timescale: 1_000)
        )))
        try await eventually { harness.events.snapshot().contains(.ready(readinessCycle: 0)) }
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
        XCTAssertGreaterThanOrEqual(harness.renderer.snapshot().resets, 1)
    }
    func testPCMRouteCannotOpenReadinessUntilPCMReportsReady() async throws {
        let harness = makeHarness()
        harness.audio.selectedRoute = .ffmpegPCM
        let generation = try await configure(harness)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1, generation: generation, pts: .zero, duration: CMTime(value: 1, timescale: 4)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1, generation: generation, pts: .zero, interlaced: false
            ),
        ], in: harness)
        await drainPipeline(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))

        harness.audio.setReady(true)
        harness.pipeline.refreshReadiness()
        try await eventually { harness.events.snapshot().contains(.ready(readinessCycle: 0)) }
    }
    func testNonOverlappingMediaNeverOpenReadiness() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)

        await drainPipeline(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)
        XCTAssertFalse(harness.display.snapshot().contains("resume"))
    }
    func testStartupRandomAccessAdmissionDoesNotDependOnAVTimestampSkew() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness, initialRandomAccessPTS: nil)
        harness.audio.setReady(true)

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 500,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 5, timescale: 1)
        )))

        // Broadcast MPEG-TS commonly starts audio before the first usable IDR.
        // Bootstrap is driven by decoder/media state, so even an intentionally
        // exaggerated skew must not become a hidden admission threshold.
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 500 && decodedGeneration == generation
                }
                return false
            }
        }

        for index in 1...20 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 4),
                duration: CMTime(value: 1, timescale: 4)
            )))
        }
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 500,
                generation: generation,
                pts: CMTime(value: 5, timescale: 1),
                interlaced: false
            ),
        ], in: harness)

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(
            harness.clock.snapshot().anchors.last?.0,
            CMTime(value: 5, timescale: 1)
        )
    }
    func testStartupDecodeDoesNotPauseOnAPartiallyAudioCoveredFrame() async throws {
        let harness = makeHarness(requiredVideoFrames: 2)
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 3, timescale: 50)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 10,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
            PlaybackFakeMedia.decodedFrame(
                id: 11,
                generation: generation,
                pts: CMTime(value: 1, timescale: 25),
                interlaced: false
            ),
        ], in: harness)

        // Audio ends halfway through the second 40 ms frame. Touching that
        // frame is not enough to open readiness, so admission must continue
        // instead of stopping at a condition the gate itself rejects.
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 900,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 2, timescale: 25)
        )))

        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 900 && decodedGeneration == generation
                }
                return false
            }
        }
    }
    func testCompletedSubmissionsWithoutOutputKeepFeedingDecoderUntilFirstFrame() async throws {
        let harness = makeHarness(videoDecodeStallTimeout: .milliseconds(20))
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 2, timescale: 1)
        )))

        // A frame-threaded decoder may consume more than its in-flight window
        // before emitting the first reordered picture. `submissionCompleted` is
        // the exact resource-credit release signal, not evidence of a stall.
        for index in 1...16 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(700 + index),
                generation: generation,
                randomAccess: index == 1,
                pts: CMTime(value: Int64(index - 1), timescale: 25)
            )))
        }
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 716 && decodedGeneration == generation
                }
                return false
            }
        }
        XCTAssertFalse(harness.events.snapshot().contains { event in
            if case .failed = event { return true }
            return false
        })

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 701,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
    }
    func testStartupChoosesAudioIslandThatActuallyOverlapsVideo() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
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
            duration: CMTime(value: 1, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 800,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 11, timescale: 10)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 800,
                generation: generation,
                pts: CMTime(value: 11, timescale: 10),
                interlaced: false
            ),
        ], in: harness)

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(
            harness.clock.snapshot().anchors.last?.0,
            CMTime(value: 11, timescale: 10)
        )
    }
    func testStartupChoosesLaterIslandWhenAudioStartsInsideFirstVideoFrame() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: CMTime(value: -1, timescale: 1),
            duration: CMTime(value: 1, timescale: 2)
        )))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 100),
            duration: CMTime(value: 24, timescale: 100)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 850,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 100)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 850,
                generation: generation,
                pts: CMTime(value: 1, timescale: 100),
                interlaced: false
            ),
        ], in: harness)

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(
            harness.clock.snapshot().anchors.last?.0,
            CMTime(value: 1, timescale: 100)
        )
    }
    func testStartupWalksPastVideoForASealedUnusableAudioPrefix() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 100)
        )))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: CMTime(value: 1, timescale: 1)
        )))

        // The ten-millisecond prefix is sealed. Live-first recovery waits for
        // the first random-access unit at the new audio island and rejects old
        // decoded callbacks as evidence.
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 900,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 900,
                generation: generation,
                pts: CMTime(value: 1, timescale: 1),
                interlaced: false
            ),
        ], in: harness)

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        let anchor = try XCTUnwrap(harness.clock.snapshot().anchors.last?.0)
        XCTAssertGreaterThanOrEqual(
            CMTimeCompare(anchor, CMTime(value: 1, timescale: 1)),
            0
        )
    }
    func testStartupDemandAllowsFutureReferenceNeededByEarlierBFrame() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 0,
                generation: generation,
                pts: CMTime(value: 2, timescale: 5),
                interlaced: false
            ),
        ], in: harness)
        _ = await harness.pipeline.debugSnapshot()

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 600,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 3, timescale: 5)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 601,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 1, timescale: 5)
        )))

        try await eventually {
            let decodeIDs = harness.decoder.snapshot().compactMap { operation -> UInt64? in
                if case let .decode(id, decodedGeneration, _) = operation,
                   decodedGeneration == generation,
                   id >= 600 {
                    return id
                }
                return nil
            }
            return decodeIDs == [600, 601]
        }
    }
    func testAudioTimestampRoundingDoesNotBreakStartupContinuity() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)

        // MPEG-TS timestamps use a 90 kHz clock while AAC duration is exact at
        // 44.1 kHz. Rounding 1,024 samples to 2,090 transport ticks leaves a
        // harmless ~2 microsecond gap between some adjacent packets.
        let audioDuration = CMTime(value: 1_024, timescale: 44_100)
        for index in 0..<12 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index * 2_090), timescale: 90_000),
                duration: audioDuration
            )))
        }
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(harness.clock.snapshot().anchors.last?.0, .zero)
        XCTAssertEqual(harness.display.snapshot().last, "resume")
    }
    func testAudioAnchorPreparationFailureVetoesReadyRateAndDisplayResume() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        try await eventually { harness.audio.snapshot().samples.count == 1 }
        harness.audio.prepareAnchorError = .audioRendererFailed("anchor.prepare")
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)

        try await eventually {
            harness.events.snapshot().contains(.failed(.audioRendererFailed("anchor.prepare")))
        }
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)
        XCTAssertFalse(harness.display.snapshot().contains("resume"))
        let snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(snapshot.isTerminal)
    }
    func testExternalAudioAnchorPreparationWaitsForReadinessWithoutRepeatingForever() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        let initialPreparationCount = harness.audio.snapshot().anchorPreparations.count
        harness.audio.setSynchronousReadinessCallback(onPrepare: true) {
            [audio = harness.audio, pipeline = harness.pipeline] generation in
            audio.setReady(false)
            pipeline.receive(audioReadiness: .invalidated, generation: generation)
        }
        harness.audio.setReady(true)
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
        try await eventually {
            harness.audio.snapshot().anchorPreparations.count == initialPreparationCount + 1
        }
        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(
            harness.audio.snapshot().anchorPreparations.count,
            initialPreparationCount + 1,
            "fresh readiness must finish the in-flight preparation without flushing twice"
        )
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
    }
}
