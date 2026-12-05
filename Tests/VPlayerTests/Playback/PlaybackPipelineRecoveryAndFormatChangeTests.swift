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

final class PlaybackPipelineRecoveryAndFormatChangeTests: XCTestCase, PlaybackPipelineTestSupport {
    func testCompressedRetryBeforeSharedGateOpenRequiresReplacementAudioPreroll() async throws {
        let harness = makeHarness(useRealCompressedAudio: true)
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xB1]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        let configured = await harness.pipeline.debugSnapshot()
        let generation = configured.generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 0,
            generation: generation,
            randomAccess: true,
            pts: .zero
        )))
        _ = await harness.pipeline.debugSnapshot()

        let audio = try XCTUnwrap(harness.compressedAudio)
        let firstRenderer = try XCTUnwrap(audio.renderers.snapshot.first)
        firstRenderer.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(audio.pipeline.isReadyForPlayback)
        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)

        firstRenderer.emit(.failed("AVFoundation:-11819"))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(audio.synchronizer.removalCount, 1)
        audio.synchronizer.completeRemoval(index: 0, didRemove: true)
        _ = await harness.pipeline.debugSnapshot()

        let replacement = try XCTUnwrap(audio.renderers.snapshot.last)
        replacement.configureReadiness(ready: true, sufficient: false)
        replacement.fireReady()
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertFalse(
            audio.pipeline.isReadyForPlayback,
            "a replacement renderer cannot inherit audio-only preroll before shared playback opens"
        )

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(
            harness.clock.snapshot().anchors.isEmpty,
            "video availability must not open the gate while replacement audio is insufficient"
        )

        replacement.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 2),
            duration: CMTime(value: 1, timescale: 2)
        )))
        try await eventually {
            harness.clock.snapshot().anchors.count == 1
                && harness.events.snapshot().filter {
                    if case .ready = $0 { return true }
                    return false
                }.count == 1
        }

        if harness.clock.snapshot().anchors.count != 1 {
            let state = await harness.pipeline.debugSnapshot()
            let receiver = replacement.snapshot
            let coverage = audio.pipeline.acceptedCoverage
            print("RETRY_PREROLL_FAILURE terminal=\(state.isTerminal) paused=\(state.isPaused) "
                + "videoRequired=\(state.requiredVideoFrameCount) videoAdmission=\(state.videoAdmissionOpen) "
                + "pendingDecode=\(state.pendingVideoDecodeCount) outstandingDecode=\(state.outstandingVideoDecodeCount) "
                + "audioReady=\(audio.pipeline.isReadyForPlayback) "
                + "audioRouteReady=\(audio.pipeline.isOutputRouteReadyForSharedAnchor) "
                + "acceptedCount=\(receiver.enqueuedPTS.count) pendingCount=\(receiver.pendingPTS.count) "
                + "requestCount=\(receiver.requestCount) observationCount=\(receiver.observationStartCount) "
                + "coveragePresent=\(coverage != nil) anchors=\(harness.clock.snapshot().anchors.count)")
        }

        XCTAssertEqual(
            harness.events.snapshot().filter {
                if case .ready = $0 { return true }
                return false
            }.count,
            1
        )
    }
    func testRepeatedTracksKeepGenerationWhileChangedFormatAndDiscontinuityAdvanceAndFlush() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        await drainPipeline(harness)
        let repeatedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(repeatedSnapshot.generation, generation)

        let changedFingerprint = MediaFormatFingerprint(bytes: Data([9]))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), changedFingerprint
        ))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: changedFingerprint)
        ))
        try await eventually { (await harness.pipeline.debugSnapshot()).generation == MediaGeneration(rawValue: generation.rawValue + 1) }
        let changedGeneration = MediaGeneration(rawValue: generation.rawValue + 1)
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 40,
            generation: changedGeneration,
            randomAccess: true
        )))
        try await eventually {
            harness.decoder.snapshot().containsConfiguration(changedGeneration)
        }
        let operations = harness.decoder.snapshot()
        XCTAssertTrue(operations.contains { operation in
            if case .transitionDrainAndInvalidate = operation { return true }
            return false
        })
        XCTAssertTrue(operations.containsConfiguration(changedGeneration))
        XCTAssertTrue(operations.contains(
            .decode(40, changedGeneration, ._EnableAsynchronousDecompression)
        ))

        harness.demux.emit(.discontinuity(
            PlaybackFakeMedia.tracks(),
            reason: .timelineReset
        ))
        try await eventually { (await harness.pipeline.debugSnapshot()).generation == MediaGeneration(rawValue: generation.rawValue + 2) }
        XCTAssertEqual(harness.renderer.snapshot().flushes.last, MediaGeneration(rawValue: generation.rawValue + 2))
        XCTAssertEqual(harness.audio.snapshot().flushes.last, MediaGeneration(rawValue: generation.rawValue + 2))

        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), changedFingerprint
        ))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: changedFingerprint)
        ))
        await drainPipeline(harness)
        let postDiscontinuityFormat = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(postDiscontinuityFormat.generation, MediaGeneration(rawValue: generation.rawValue + 2))
    }
    func testSameFormatTimelineResetAdvancesPipelineEpochAndFlushes() async throws {
        let harness = makeHarness()
        let initial = try await configure(harness)
        let tracks = PlaybackFakeMedia.tracks()

        harness.demux.emit(.discontinuity(tracks, reason: .timelineReset))

        let expected = MediaGeneration(rawValue: initial.rawValue + 1)
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation == expected
        }
        XCTAssertEqual(harness.assemblers.videoInstances.count, 2)
        XCTAssertEqual(harness.assemblers.audioInstances.count, 2)
        XCTAssertEqual(harness.renderer.snapshot().flushes.last, expected)
        XCTAssertEqual(harness.audio.snapshot().flushes.last, expected)
    }
    func testAudioOnlySameFormatTimelineResetAdvancesOnceAndFlushesQueuedAudio() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        let tracks = PlaybackFakeMedia.audioOnlyTracks()
        harness.demux.emit(.tracks(tracks))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let fingerprint = MediaFormatFingerprint(bytes: Data([0xA6]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation == MediaGeneration(rawValue: 1)
        }
        let initial = (await harness.pipeline.debugSnapshot()).generation
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 61,
            generation: initial,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        try await eventually { harness.audio.snapshot().samples.map(\.id) == [61] }

        harness.demux.emit(.discontinuity(tracks, reason: .timelineReset))

        let expected = MediaGeneration(rawValue: initial.rawValue + 1)
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation == expected
        }
        let resetSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(resetSnapshot.generation, expected)
        XCTAssertEqual(harness.audio.snapshot().flushes, [expected])
        XCTAssertTrue(harness.audio.snapshot().samples.isEmpty)
    }
    func testFormatChangeDrainFailureCannotReconfigureAudioOrReopenAdmission() async throws {
        let harness = makeHarness()
        let oldGeneration = try await configure(harness)
        let audioConfigurationCount = harness.audio.snapshot().configured.count
        harness.decoder.drainTransitionOutcome = .failed(.malfunction(-211))
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD1]))

        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            fingerprint
        ))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))

        try await eventually {
            harness.events.snapshot().contains(.failed(.videoDecoderFailure(.malfunction(-211))))
        }
        XCTAssertEqual(
            harness.events.snapshot().filter {
                if case .failed = $0 { return true }
                return false
            }.count,
            1
        )
        XCTAssertEqual(
            harness.audio.snapshot().configured.count,
            audioConfigurationCount
        )
        let failedGeneration = await harness.pipeline.debugSnapshot().generation
        XCTAssertGreaterThan(failedGeneration, oldGeneration)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 99,
            generation: failedGeneration,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 4)
        )))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(harness.audio.snapshot().samples.contains { $0.id == 99 })
        let terminalSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(terminalSnapshot.isTerminal)
        XCTAssertFalse(terminalSnapshot.mediaAdmissionOpen)
        XCTAssertFalse(terminalSnapshot.videoAdmissionOpen)
    }
    func testRecoverableFormatDrainFailureCommitsLatestFormatsAndReplaysPendingMedia() async throws {
        let harness = makeHarness()
        let oldGeneration = try await configure(harness)
        _ = await harness.pipeline.debugSnapshot()
        let audioConfigurationCount = harness.audio.snapshot().configured.count
        harness.decoder.setAutomaticallyCompletesTransitions(false)
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD3]))

        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            fingerprint
        ))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        var snapshot = await harness.pipeline.debugSnapshot()
        let generation = snapshot.generation
        let invalidationToken = try XCTUnwrap(
            harness.decoder.latestInvalidatingTransitionToken
        )
        XCTAssertGreaterThan(generation, oldGeneration)

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 80,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 25)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 81,
            generation: generation,
            randomAccess: true
        )))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(snapshot.mediaAdmissionOpen)

        harness.decoder.completeTransition(
            token: invalidationToken,
            outcome: .failed(.badData(kVTVideoDecoderReferenceMissingErr))
        )
        snapshot = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(snapshot.mediaAdmissionOpen)
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(harness.audio.snapshot().configured.count, audioConfigurationCount + 1)
        XCTAssertTrue(harness.audio.snapshot().samples.contains { $0.id == 80 })
        XCTAssertNotNil(harness.decoder.latestConfigureTransitionToken)
        XCTAssertFalse(harness.events.snapshot().contains { event in
            if case .failed = event { return true }
            return false
        })
    }
    func testCanonicalFingerprintUsesLatestCompleteEventAfterDistinctPartialInEitherOrder() async throws {
        for videoFirst in [true, false] {
            let harness = makeHarness()
            harness.pipeline.start(url: makeRequest().streamURL)
            try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
            harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
            try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
            let partialFingerprint = MediaFormatFingerprint(bytes: Data([0x0A]))
            let completeFingerprint = MediaFormatFingerprint(bytes: Data([0x0B]))

            if videoFirst {
                harness.pipeline.receive(video: .format(
                    try PlaybackFakeMedia.videoFormat(), partialFingerprint
                ))
            } else {
                harness.pipeline.receive(audio: .format(
                    try PlaybackFakeMedia.audioConfiguration(fingerprint: partialFingerprint)
                ))
            }
            await drainPipeline(harness)
            let oneSidedGeneration = await harness.pipeline.debugSnapshot().generation
            XCTAssertEqual(oneSidedGeneration, MediaGeneration(rawValue: 0))
            XCTAssertTrue(harness.decoder.snapshot().isEmpty)
            XCTAssertTrue(harness.audio.snapshot().configured.isEmpty)

            if videoFirst {
                harness.pipeline.receive(audio: .format(
                    try PlaybackFakeMedia.audioConfiguration(fingerprint: completeFingerprint)
                ))
            } else {
                harness.pipeline.receive(video: .format(
                    try PlaybackFakeMedia.videoFormat(), completeFingerprint
                ))
            }
            try await eventually { (await harness.pipeline.debugSnapshot()).generation == MediaGeneration(rawValue: 1) }
            let generation = MediaGeneration(rawValue: 1)
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: 1,
                generation: generation,
                randomAccess: true
            )))
            try await eventually {
                harness.decoder.snapshot().containsConfiguration(generation)
            }
            XCTAssertEqual(
                harness.decoder.snapshot().configurationGenerations,
                [MediaGeneration(rawValue: 1)]
            )
            XCTAssertEqual(harness.audio.snapshot().configured.map(\.1), [MediaGeneration(rawValue: 1)])
        }
    }
    func testRealSharedStateAssemblersReplayFirstSideMediaAfterBothFormatsComplete() async throws {
        for videoFirst in [true, false] {
            let builder = AssemblerBackedPlaybackBuilder()
            let harness = makeHarness(
                tuning: PlaybackTuning(videoBufferSeconds: 1),
                playbackAssemblerBuilder: builder
            )
            harness.pipeline.start(url: makeRequest().streamURL)
            try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
            harness.demux.emit(.tracks(PlaybackFakeMedia.tracks(audioExtradata: Data())))
            try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

            harness.demux.emit(.packet(
                videoFirst
                    ? PlaybackFakeMedia.videoPacket(marker: 1, pts: 0)
                    : PlaybackFakeMedia.audioPacket(id: 1)
            ))
            try await eventually { builder.formatFingerprintsSnapshot.count == 1 }
            let firstSideSnapshot = await harness.pipeline.debugSnapshot()
            XCTAssertEqual(firstSideSnapshot.generation.rawValue, 0)
            XCTAssertFalse(harness.decoder.snapshot().contains {
                if case .decode = $0 { return true }
                return false
            })
            XCTAssertTrue(harness.audio.snapshot().samples.isEmpty)

            harness.demux.emit(.packet(
                videoFirst
                    ? PlaybackFakeMedia.audioPacket(id: 2)
                    : PlaybackFakeMedia.videoPacket(marker: 1, pts: 0)
            ))
            try await eventually { (await harness.pipeline.debugSnapshot()).generation.rawValue == 1 }
            let fingerprints = builder.formatFingerprintsSnapshot
            XCTAssertEqual(fingerprints.count, 2)
            XCTAssertNotEqual(fingerprints[0], fingerprints[1])

            let generation = (await harness.pipeline.debugSnapshot()).generation
            for index in 1...31 {
                harness.demux.emit(.packet(PlaybackFakeMedia.videoPacket(
                    marker: 1,
                    pts: Int64(index) * 3_000
                )))
            }
            try await eventually {
                harness.decoder.snapshot().contains {
                    if case let .decode(_, decodedGeneration, _) = $0 {
                        return decodedGeneration == generation
                    }
                    return false
                } && harness.audio.snapshot().samples.contains { $0.generation == generation }
            }
        }
    }
    func testCorruptVideoIsDroppedWhileCorruptAudioReachesItsProfile() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        harness.demux.emit(.packet(PlaybackFakeMedia.videoPacket(marker: 1, isCorrupt: true)))
        harness.demux.emit(.packet(PlaybackFakeMedia.audioPacket(id: 1, isCorrupt: true)))
        harness.demux.emit(.packet(PlaybackFakeMedia.videoPacket(marker: 2)))
        harness.demux.emit(.packet(PlaybackFakeMedia.audioPacket(id: 2)))

        try await eventually {
            harness.assemblers.video.packets.count == 1 &&
                harness.assemblers.audio.packets.count == 2
        }
        XCTAssertEqual(harness.assemblers.video.packets.map(\.data), [Data([2])])
        XCTAssertEqual(harness.assemblers.audio.packets.map(\.isCorrupt), [true, false])
        XCTAssertFalse(harness.events.snapshot().contains {
            if case .failed = $0 { return true }
            return false
        })
    }
    func testNegotiationAudioBufferIsBoundedAndKeepsNewestContiguousSamples() async throws {
        let harness = makeHarness()
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            MediaFormatFingerprint(bytes: Data([0x41]))
        ))
        let count = PlaybackPipeline.pendingTrackMediaCapacity + 20
        for id in 0..<count {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id),
                generation: MediaGeneration(rawValue: 0),
                pts: CMTime(value: CMTimeValue(id), timescale: 40),
                duration: CMTime(value: 1, timescale: 40)
            )))
        }
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(
                fingerprint: MediaFormatFingerprint(bytes: Data([0x42]))
            )
        ))

        try await eventually {
            harness.audio.snapshot().samples.count == PlaybackPipeline.pendingTrackMediaCapacity
        }
        let samples = harness.audio.snapshot().samples
        XCTAssertEqual(
            samples.first?.id,
            UInt64(count - PlaybackPipeline.pendingTrackMediaCapacity)
        )
        XCTAssertEqual(samples.last?.id, UInt64(count - 1))
        XCTAssertTrue(samples.allSatisfy {
            $0.generation == MediaGeneration(rawValue: 1)
        })
    }
    func testNegotiationAudioByteBudgetKeepsNewestTailBeforeCountCap() async throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 9,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = makeHarness(pendingTrackAudioRetentionLimits: limits)
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            MediaFormatFingerprint(bytes: Data([0x51]))
        ))
        for id in 0..<3 {
            harness.pipeline.receive(audio: .frame(makePendingAudioFrame(
                id: UInt64(id),
                payloadBytes: 4,
                pts: CMTime(value: Int64(id), timescale: 1)
            )))
        }
        harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(
            fingerprint: MediaFormatFingerprint(bytes: Data([0x52]))
        )))

        try await eventually { harness.audio.snapshot().samples.count == 2 }
        XCTAssertEqual(harness.audio.snapshot().samples.map(\.id), [1, 2])
        XCTAssertFalse(harness.events.snapshot().contains {
            if case .failed = $0 { return true }
            return false
        })
    }
    func testPendingAudioTimeHorizonKeepsNewestActualTail() async throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 2, timescale: 1)
        )
        let harness = makeHarness(pendingTrackAudioRetentionLimits: limits)
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            MediaFormatFingerprint(bytes: Data([0x61]))
        ))
        for id in 0..<3 {
            harness.pipeline.receive(audio: .frame(makePendingAudioFrame(
                id: UInt64(id),
                payloadBytes: 2,
                pts: CMTime(value: Int64(id), timescale: 1)
            )))
        }
        harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(
            fingerprint: MediaFormatFingerprint(bytes: Data([0x62]))
        )))

        try await eventually { harness.audio.snapshot().samples.count == 2 }
        XCTAssertEqual(harness.audio.snapshot().samples.map(\.id), [1, 2])
    }
    func testPendingAudioClearAndReplayResetOwnedBytesExactlyOnce() async throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 8,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = makeHarness(pendingTrackAudioRetentionLimits: limits)
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            MediaFormatFingerprint(bytes: Data([0x71]))
        ))
        for id in 0..<3 {
            harness.pipeline.receive(audio: .frame(makePendingAudioFrame(
                id: UInt64(id),
                payloadBytes: 4,
                pts: CMTime(value: Int64(id), timescale: 1)
            )))
        }
        harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(
            fingerprint: MediaFormatFingerprint(bytes: Data([0x72]))
        )))
        try await eventually { harness.audio.snapshot().samples.count == 2 }
        let initialGeneration = await harness.pipeline.debugSnapshot().generation
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks(
            audioExtradata: Data([0x13, 0x90])
        )))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation.rawValue
                == initialGeneration.rawValue + 1
        }
        let currentGeneration = await harness.pipeline.debugSnapshot().generation
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            MediaFormatFingerprint(bytes: Data([0x73]))
        ))
        harness.pipeline.receive(audio: .frame(makePendingAudioFrame(
            id: 9,
            payloadBytes: 8,
            pts: CMTime(value: 9, timescale: 1),
            generation: currentGeneration
        )))
        harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(
            fingerprint: MediaFormatFingerprint(bytes: Data([0x74]))
        )))

        try await eventually { harness.audio.snapshot().samples.contains { $0.id == 9 } }
        XCTAssertFalse(harness.events.snapshot().contains {
            if case .failed = $0 { return true }
            return false
        })
    }
    func testInEpochSingleSideFormatChangesImmediatelyRebuildWithCurrentOppositeDescription() async throws {
        let harness = makeHarness()
        let initial = try await configure(harness)

        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            MediaFormatFingerprint(bytes: Data([0x21]))
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation.rawValue == initial.rawValue + 1
        }
        let afterVideo = (await harness.pipeline.debugSnapshot()).generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 21,
            generation: afterVideo,
            randomAccess: true
        )))
        try await eventually {
            harness.decoder.snapshot().containsConfiguration(afterVideo)
        }
        XCTAssertEqual(harness.audio.snapshot().configured.map(\.1), [initial, afterVideo])

        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(
                fingerprint: MediaFormatFingerprint(bytes: Data([0x22]))
            )
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation.rawValue == afterVideo.rawValue + 1
        }
        let afterAudio = (await harness.pipeline.debugSnapshot()).generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 22,
            generation: afterAudio,
            randomAccess: true
        )))
        try await eventually {
            harness.decoder.snapshot().containsConfiguration(afterAudio)
        }
        XCTAssertEqual(harness.audio.snapshot().configured.map(\.1), [initial, afterVideo, afterAudio])
        XCTAssertEqual(harness.audio.snapshot().configured.map(\.2), [
            MediaFormatFingerprint(bytes: Data([1])),
            MediaFormatFingerprint(bytes: Data([0x21])),
            MediaFormatFingerprint(bytes: Data([0x22])),
        ])
        XCTAssertEqual(
            harness.decoder.snapshot().configurationGenerations,
            [initial, afterVideo, afterAudio]
        )
    }
    func testPendingTrackReplayRebindsAllVideoEvidenceIntoFreshGeneration() async throws {
        let harness = makeHarness(tuning: PlaybackTuning(videoBufferSeconds: 1))
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }

        let sourceGeneration = (await harness.pipeline.debugSnapshot()).generation
        let accessUnitID: UInt64 = 71
        let presentationTimeStamp = CMTime(value: 101, timescale: 1_000)
        let decodeTimeStamp = CMTime(value: 91, timescale: 1_000)
        let duration = CMTime(value: 40, timescale: 1_000)
        let sampleBuffer = try SampleBufferBuilder.makeVideo(
            data: Data([0, 0, 0, 1]),
            formatDescription: try PlaybackFakeMedia.videoFormat(),
            presentationTimeStamp: presentationTimeStamp,
            decodeTimeStamp: decodeTimeStamp,
            duration: duration,
            isRandomAccess: true
        )
        let parserMetadata = VideoParserMetadata(
            fieldOrder: .tt,
            pictureStructure: .topField,
            isInterlaced: true,
            repeatFirstField: true,
            topFieldFirst: true,
            sourcePTS90k: 9_090
        )
        let sourceBytes = Data([0xAA, 0xBB, 0, 0, 0, 1, 0x65, 0x88])
        let sourceBacking = try VideoAccessUnitBacking(
            identity: VideoAccessUnitBackingIdentity(
                generation: sourceGeneration,
                accessUnitID: accessUnitID
            ),
            bytes: sourceBytes
        )
        let sourceRange = try XCTUnwrap(VideoAccessUnitByteRange(offset: 2, length: 6))
        let original = try CompressedVideoAccessUnit(
            id: accessUnitID,
            sampleBuffer: sampleBuffer,
            generation: sourceGeneration,
            isRandomAccess: true,
            randomAccessKind: .h264IDR,
            scanClassification: .interlaced,
            parserMetadata: parserMetadata,
            sourceBacking: sourceBacking,
            sourceByteRange: sourceRange
        )
        let firstAccessUnitID = accessUnitID - 1
        let firstSourceBacking = try VideoAccessUnitBacking(
            identity: VideoAccessUnitBackingIdentity(
                generation: sourceGeneration,
                accessUnitID: firstAccessUnitID
            ),
            bytes: sourceBytes
        )
        let first = try CompressedVideoAccessUnit(
            id: firstAccessUnitID,
            sampleBuffer: try SampleBufferBuilder.makeVideo(
                data: Data([0, 0, 0, 1]),
                formatDescription: try PlaybackFakeMedia.videoFormat(),
                presentationTimeStamp: .zero,
                decodeTimeStamp: .invalid,
                duration: duration,
                isRandomAccess: true
            ),
            generation: sourceGeneration,
            isRandomAccess: true,
            randomAccessKind: .h264IDR,
            scanClassification: .interlaced,
            parserMetadata: parserMetadata,
            sourceBacking: firstSourceBacking,
            sourceByteRange: sourceRange
        )

        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(),
            MediaFormatFingerprint(bytes: Data([0x81]))
        ))
        harness.pipeline.receive(video: .accessUnit(first))
        harness.pipeline.receive(video: .accessUnit(original))
        await drainPipeline(harness)
        XCTAssertFalse(harness.decoder.decodedAccessUnitsSnapshot.contains { $0.id == accessUnitID })

        harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(
            fingerprint: MediaFormatFingerprint(bytes: Data([0x82]))
        )))
        let expectedGeneration = MediaGeneration(rawValue: sourceGeneration.rawValue + 1)
        for index in 1...26 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(100 + index),
                generation: expectedGeneration,
                randomAccess: false,
                pts: CMTimeAdd(
                    presentationTimeStamp,
                    CMTimeMultiply(duration, multiplier: Int32(index))
                ),
                duration: duration
            )))
        }
        try await eventually {
            harness.decoder.decodedAccessUnitsSnapshot.contains {
                $0.id == accessUnitID && $0.generation == expectedGeneration
            }
        }

        let replayed = try XCTUnwrap(harness.decoder.decodedAccessUnitsSnapshot.last(where: {
            $0.id == accessUnitID
        }))
        let replayedBacking = try XCTUnwrap(replayed.sourceBacking)
        let replayedRange = try XCTUnwrap(replayed.sourceByteRange)
        XCTAssertEqual(replayed.id, original.id)
        XCTAssertEqual(replayed.generation, expectedGeneration)
        XCTAssertEqual(replayed.isRandomAccess, original.isRandomAccess)
        XCTAssertEqual(replayed.randomAccessKind, original.randomAccessKind)
        XCTAssertEqual(replayed.scanClassification, original.scanClassification)
        XCTAssertEqual(replayed.parserMetadata, original.parserMetadata)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(replayed.sampleBuffer), presentationTimeStamp)
        XCTAssertEqual(CMSampleBufferGetDecodeTimeStamp(replayed.sampleBuffer), decodeTimeStamp)
        XCTAssertEqual(CMSampleBufferGetDuration(replayed.sampleBuffer), duration)
        XCTAssertEqual(replayedRange, sourceRange)
        XCTAssertEqual(replayed.sourceSHA256, original.sourceSHA256)
        XCTAssertEqual(replayedBacking.identity, VideoAccessUnitBackingIdentity(
            generation: expectedGeneration,
            accessUnitID: accessUnitID
        ))
        XCTAssertFalse(replayedBacking.ownerIdentity === sourceBacking.ownerIdentity)
        XCTAssertEqual(
            try replayedBacking.withBytes(in: replayedBacking.wholeRange) {
                $0.withUnsafeBytes { Data($0) }
            },
            sourceBytes
        )
        XCTAssertEqual(sourceBacking.identity.generation, sourceGeneration)
    }
    func testChangedTrackAndDiscontinuityEpochsReplayNegotiationMediaIntoFreshGeneration() async throws {
        for discontinuity in [false, true] {
            let harness = makeHarness()
            let initial = try await configure(harness)
            let updatedTracks = PlaybackFakeMedia.tracks(videoExtradata: Data([0x01]))
            harness.demux.emit(discontinuity
                ? .discontinuity(updatedTracks, reason: .timelineReset)
                : .tracks(updatedTracks))
            if discontinuity {
                try await eventually {
                    (await harness.pipeline.debugSnapshot()).generation.rawValue == initial.rawValue + 1
                }
            }
            let awaitingGeneration = (await harness.pipeline.debugSnapshot()).generation
            harness.pipeline.receive(video: .format(
                try PlaybackFakeMedia.videoFormat(),
                MediaFormatFingerprint(bytes: Data([0x31]))
            ))
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: 31,
                generation: awaitingGeneration,
                randomAccess: true,
                pts: .zero
            )))
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: 31,
                generation: awaitingGeneration,
                pts: .zero,
                duration: CMTime(value: 1, timescale: 4)
            )))
            await drainPipeline(harness)
            XCTAssertFalse(harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == 31 }
                return false
            })
            XCTAssertFalse(harness.audio.snapshot().samples.contains { $0.id == 31 })

            harness.pipeline.receive(audio: .format(
                try PlaybackFakeMedia.audioConfiguration(
                    fingerprint: MediaFormatFingerprint(bytes: Data([0x32]))
                )
            ))
            let expectedGeneration = MediaGeneration(rawValue: initial.rawValue + 1)
            try await eventually {
                (await harness.pipeline.debugSnapshot()).generation == expectedGeneration
                    && harness.audio.snapshot().configured.last?.1 == expectedGeneration
                    && harness.audio.snapshot().samples.contains {
                        $0.id == 31 && $0.generation == expectedGeneration
                    }
                    && harness.decoder.snapshot().contains(.decode(
                        31,
                        expectedGeneration,
                        ._EnableAsynchronousDecompression
                    ))
            }

            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: 32,
                generation: expectedGeneration,
                randomAccess: false,
                pts: CMTime(value: 1, timescale: 10)
            )))
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: 32,
                generation: expectedGeneration,
                pts: CMTime(value: 1, timescale: 4),
                duration: CMTime(value: 1, timescale: 4)
            )))
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: 33,
                generation: expectedGeneration,
                randomAccess: true,
                pts: CMTime(value: 1, timescale: 5)
            )))
            try await eventually {
                harness.audio.snapshot().samples.contains { $0.id == 32 }
                    && harness.decoder.snapshot().contains(.decode(
                        33,
                        expectedGeneration,
                        ._EnableAsynchronousDecompression
                    ))
            }
            XCTAssertTrue(harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == 32 }
                return false
            })
        }
    }
    func testAwaitingFreshTrackEpochRejectsPriorProcessorCompletionAndReadinessRefresh() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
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
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        harness.processor.setAutomaticallyCompletes(false)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 99,
                generation: generation,
                pts: CMTime(value: 3, timescale: 25),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.processor.snapshot().metadata.count == 4 }
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks(videoExtradata: Data([0x44]))))
        harness.processor.completePending()
        harness.pipeline.refreshReadiness()
        await drainPipeline(harness)

        XCTAssertFalse(harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 99 })
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
    }
    func testChangedTracksNeverMixStaleOppositeFormatAndConsumeCanonicalFingerprintOnce() async throws {
        for videoFirst in [true, false] {
            let harness = makeHarness()
            let generation = try await configure(harness)
            let decoderOperationCount = harness.decoder.snapshot().count
            let audioConfigurationCount = harness.audio.snapshot().configured.count

            harness.demux.emit(.tracks(PlaybackFakeMedia.tracks(videoExtradata: Data([0x01]))))
            try await eventually {
                (await harness.pipeline.debugSnapshot()).generation
                    == MediaGeneration(rawValue: generation.rawValue + 1)
            }
            let postTracksGeneration = await harness.pipeline.debugSnapshot().generation
            XCTAssertEqual(
                postTracksGeneration,
                MediaGeneration(rawValue: generation.rawValue + 1)
            )

            let fingerprint = MediaFormatFingerprint(bytes: Data([0x0B]))
            if videoFirst {
                harness.pipeline.receive(video: .format(try PlaybackFakeMedia.videoFormat(), fingerprint))
            } else {
                harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)))
            }
            await drainPipeline(harness)
            let oneSidedGeneration = await harness.pipeline.debugSnapshot().generation
            XCTAssertEqual(oneSidedGeneration, postTracksGeneration)
            XCTAssertEqual(harness.decoder.snapshot().count, decoderOperationCount + 1)
            XCTAssertEqual(harness.audio.snapshot().configured.count, audioConfigurationCount)

            if videoFirst {
                harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)))
            } else {
                harness.pipeline.receive(video: .format(try PlaybackFakeMedia.videoFormat(), fingerprint))
            }
            try await eventually {
                (await harness.pipeline.debugSnapshot()).generation
                    == MediaGeneration(rawValue: generation.rawValue + 1)
            }
            _ = await harness.pipeline.debugSnapshot()
            let rebuiltOperationCount = harness.decoder.snapshot().count
            let rebuiltAudioCount = harness.audio.snapshot().configured.count

            harness.pipeline.receive(video: .format(try PlaybackFakeMedia.videoFormat(), fingerprint))
            harness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)))
            await drainPipeline(harness)
            let repeatedGeneration = await harness.pipeline.debugSnapshot().generation
            XCTAssertEqual(repeatedGeneration, MediaGeneration(rawValue: generation.rawValue + 1))
            XCTAssertEqual(harness.decoder.snapshot().count, rebuiltOperationCount)
            XCTAssertEqual(harness.audio.snapshot().configured.count, rebuiltAudioCount)
        }
    }
    func testReplacedAssemblerTupleCannotDeliverLateFormatOrMediaEvents() async throws {
        let harness = makeHarness()
        let initial = try await configure(harness)
        let oldVideo = try XCTUnwrap(harness.assemblers.videoInstances.first)
        let oldAudio = try XCTUnwrap(harness.assemblers.audioInstances.first)
        let configuredAudioCount = harness.audio.snapshot().configured.count

        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks(videoExtradata: Data([0x44]))))
        let current = MediaGeneration(rawValue: initial.rawValue + 1)
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation == current
                && harness.assemblers.videoInstances.count == 2
                && harness.assemblers.audioInstances.count == 2
        }

        let staleFingerprint = MediaFormatFingerprint(bytes: Data([0xEE]))
        oldVideo.emit(.format(try PlaybackFakeMedia.videoFormat(), staleFingerprint))
        oldVideo.emit(.accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 900,
            generation: current,
            randomAccess: true
        )))
        oldAudio.emit(.format(try PlaybackFakeMedia.audioConfiguration(
            fingerprint: staleFingerprint
        )))
        oldAudio.emit(.frame(PlaybackFakeMedia.audioFrame(
            id: 900,
            generation: current,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 48_000)
        )))
        await drainPipeline(harness)

        let finalSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(finalSnapshot.generation, current)
        XCTAssertEqual(harness.audio.snapshot().configured.count, configuredAudioCount)
        XCTAssertFalse(harness.audio.snapshot().samples.contains { $0.id == 900 })
        XCTAssertFalse(harness.decoder.snapshot().contains { operation in
            if case let .decode(id, _, _) = operation { return id == 900 }
            return false
        })
    }
    func testReplacementDecoderAcceptsOnlyNextRandomAccessAndDropsOldCallback() async throws {
        let harness = makeHarness()
        let oldGeneration = try await configure(harness)
        let replacementFingerprint = MediaFormatFingerprint(bytes: Data([7]))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), replacementFingerprint
        ))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: replacementFingerprint)
        ))
        try await eventually { (await harness.pipeline.debugSnapshot()).generation.rawValue == oldGeneration.rawValue + 1 }
        let generation = (await harness.pipeline.debugSnapshot()).generation
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(id: 1, generation: generation, randomAccess: false)))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(id: 2, generation: generation, randomAccess: true)))
        harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(id: 99, generation: oldGeneration, pts: .zero, interlaced: false)))

        try await eventually {
            harness.decoder.snapshot().contains(.decode(
                2, generation, ._EnableAsynchronousDecompression
            ))
        }
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, decodedGeneration, _) = $0 {
                return id == 1 && decodedGeneration == generation
            }
            return false
        })
        let decodeOperations = harness.decoder.snapshot().compactMap {
            operation -> (UInt64, VTDecodeFrameFlags)? in
            guard case let .decode(id, _, flags) = operation else { return nil }
            return (id, flags)
        }
        XCTAssertEqual(decodeOperations.map(\.0), [0, 2])
        XCTAssertTrue(decodeOperations.allSatisfy {
            $0.1 == ._EnableAsynchronousDecompression
        })
        XCTAssertFalse(harness.renderer.snapshot().frames.contains { $0.sourceAccessUnitID == 99 })
    }
    func testRecoverySubmitsCRAHeadNeededByAnEarlierLeadingPicture() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 3, timescale: 1)
        )))

        let dimensions = CMVideoDimensions(width: 3_840, height: 2_160)
        for index in 0..<5 {
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: UInt64(index),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 25),
                interlaced: false,
                dimensions: dimensions,
                bitDepth: 10
            )))
        }
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))
        harness.clock.setTime(CMTime(value: 1, timescale: 1))
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)

        // Keep one ordinary submission in flight so recovery cannot jump its
        // anchor to the CRA. The following leading picture has an earlier PTS
        // and needs the CRA to be submitted first in decode order.
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 100,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 1, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 200,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 2, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 201,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 3, timescale: 2)
        )))

        try await eventually {
            let ids = harness.decoder.snapshot().compactMap { operation -> UInt64? in
                if case let .decode(id, decodedGeneration, _) = operation,
                   decodedGeneration == generation,
                   id >= 100 {
                    return id
                }
                return nil
            }
            return ids == [100, 200, 201]
        }
        await harness.pipeline.stop()
    }
    func testVideoStallRecoversAtTheClockWithoutReplayingRetainedMedia() async throws {
        let metrics = PlaybackMetrics(
            channelID: "video-resync-threshold",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 2, timescale: 1)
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
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        let opened = try XCTUnwrap(metrics.snapshot(window: .seconds(60)))

        // A few missed 25 fps frames are handled by normal late-frame dropping.
        harness.clock.setTime(CMTime(value: 8, timescale: 25))
        harness.pipeline.refreshReadiness()
        _ = await harness.pipeline.debugSnapshot()
        var snapshot = try XCTUnwrap(metrics.snapshot(window: .seconds(60)))
        XCTAssertEqual(snapshot.videoResyncCount, 0)
        XCTAssertEqual(snapshot.readinessCycleID, opened.readinessCycleID)
        XCTAssertEqual(
            snapshot.readinessCloseReasonCounts[Int(PlaybackReadinessCloseReason.buffering.rawValue)],
            opened.readinessCloseReasonCounts[Int(PlaybackReadinessCloseReason.buffering.rawValue)]
        )
        XCTAssertTrue(snapshot.readinessOpen)

        // A genuine stall pauses the clock so source-rate decode can catch up,
        // but it must not immediately reopen from the retained frame at zero.
        let recoveryFloor = CMTime(value: 6, timescale: 5)
        harness.clock.setTime(recoveryFloor)
        harness.pipeline.refreshReadiness()
        _ = await harness.pipeline.debugSnapshot()
        snapshot = try XCTUnwrap(metrics.snapshot(window: .seconds(60)))
        XCTAssertEqual(snapshot.videoResyncCount, 1)
        XCTAssertEqual(snapshot.readinessCycleID, opened.readinessCycleID + 1)
        XCTAssertEqual(
            snapshot.readinessCloseReasonCounts[Int(PlaybackReadinessCloseReason.buffering.rawValue)],
            opened.readinessCloseReasonCounts[Int(PlaybackReadinessCloseReason.buffering.rawValue)] + 1
        )
        XCTAssertFalse(snapshot.readinessOpen)
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
        XCTAssertEqual(harness.clock.currentTime, recoveryFloor)

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: recoveryFloor,
            duration: CMTime(value: 1, timescale: 2)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: recoveryFloor,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        let recoveredAnchor = try XCTUnwrap(harness.clock.snapshot().anchors.last?.0)
        XCTAssertGreaterThanOrEqual(CMTimeCompare(recoveredAnchor, recoveryFloor), 0)
        XCTAssertTrue(harness.renderer.snapshot().frames.allSatisfy {
            CMTimeCompare($0.presentationTimeStamp, recoveryFloor) >= 0
        })
    }
    func testSameTimelineRecoveryRejectsRetainedAndLateFramesBeforeTheClock() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        let packetDuration = CMTime(value: 1, timescale: 40)
        for index in 0..<80 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
                duration: packetDuration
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
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        let recoveryFloor = CMTime(value: 6, timescale: 5)
        harness.clock.setTime(recoveryFloor)
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        _ = await harness.pipeline.debugSnapshot()

        // Retained startup media must not immediately reopen at PTS zero.
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)

        try receiveAndReleaseNormalizedFrames(try (10..<15).map { index in
            try PlaybackFakeMedia.decodedFrame(
                id: UInt64(index),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 25),
                interlaced: false
            )
        }, in: harness)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 100,
                generation: generation,
                pts: recoveryFloor,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        let recoveredAnchor = try XCTUnwrap(harness.clock.snapshot().anchors.last?.0)
        XCTAssertGreaterThanOrEqual(CMTimeCompare(recoveredAnchor, recoveryFloor), 0)
        XCTAssertTrue(harness.renderer.snapshot().frames.allSatisfy { frame in
            CMTimeCompare(frame.presentationTimeStamp, recoveryFloor) >= 0
        })
    }
    func testAudioGapRecoverySkipsLaggingCurrentGOPForNewRandomAccess() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        let packetDuration = CMTime(value: 1, timescale: 40)
        for index in 0..<20 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
                duration: packetDuration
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
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        // Build a current-GOP compressed reservoir just beyond the active
        // presentation capacity while the running clock is still at zero. The
        // later recovery floor then overtakes its head without changing GOPs.
        let frameRate: Int64 = 25
        let capacityFrameCount = Int64(
            CMTimeGetSeconds(PlaybackTuning.default.videoBufferHorizon)
                * Double(frameRate)
        )
        let firstBufferedIndex = capacityFrameCount + 2
        let lastBufferedIndex = firstBufferedIndex + 25
        let recoveryIndex = lastBufferedIndex - 2
        for index in firstBufferedIndex...lastBufferedIndex {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(1_000 + index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: index, timescale: CMTimeScale(frameRate))
            )))
        }
        let expectedBufferedCount = Int(lastBufferedIndex - firstBufferedIndex + 1)
        try await eventually {
            (await harness.pipeline.debugSnapshot()).pendingVideoDecodeCount
                == expectedBufferedCount
        }

        let recoveryFloor = CMTime(value: recoveryIndex, timescale: CMTimeScale(frameRate))
        harness.clock.setTime(recoveryFloor)
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        _ = await harness.pipeline.debugSnapshot()

        let firstRecoveryAudioIndex = CMTimeConvertScale(
            recoveryFloor,
            timescale: 40,
            method: .default
        ).value
        for index in firstRecoveryAudioIndex..<(firstRecoveryAudioIndex + 24) {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(100 + index),
                generation: generation,
                pts: CMTime(value: index, timescale: 40),
                duration: packetDuration
            )))
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 2_000,
            generation: generation,
            randomAccess: true,
            pts: recoveryFloor
        )))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 2_000 && decodedGeneration == generation
                }
                return false
            }
        }

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2_000,
                generation: generation,
                pts: recoveryFloor,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        let recoveredAnchor = try XCTUnwrap(harness.clock.snapshot().anchors.last?.0)
        XCTAssertGreaterThanOrEqual(CMTimeCompare(recoveredAnchor, recoveryFloor), 0)
    }
    func testRecoverySkipsASealedAudioIslandAtTheClockFloorAndDecodesTheLaterRun() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        let packetDuration = CMTime(value: 1, timescale: 40)
        for index in 0..<20 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
                duration: packetDuration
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
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        let recoveryFloor = CMTime(value: 6, timescale: 5)
        harness.clock.setTime(recoveryFloor)
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 100,
            generation: generation,
            pts: recoveryFloor,
            duration: packetDuration
        )))
        for index in 0..<16 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(200 + index),
                generation: generation,
                pts: CMTimeAdd(CMTime(value: 3, timescale: 2),
                               CMTimeMultiply(packetDuration, multiplier: Int32(index))),
                duration: packetDuration
            )))
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 500,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 3, timescale: 2)
        )))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 500 && decodedGeneration == generation
                }
                return false
            }
        }
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 500,
                generation: generation,
                pts: CMTime(value: 3, timescale: 2),
                interlaced: false
            ),
        ], in: harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        XCTAssertEqual(
            harness.clock.snapshot().anchors.last?.0,
            CMTime(value: 3, timescale: 2)
        )
    }
    func testTwoFrameRouteLeavesSealedOneFrameIslandForLaterRandomAccess() async throws {
        let harness = makeHarness(
            requiredVideoFrames: 2,
            automaticallyCompleteDecoderSubmissions: false
        )
        let generation = try await configure(harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))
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
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 1, timescale: 25),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        let recoveryFloor = CMTime(value: 1, timescale: 1)
        harness.clock.setTime(recoveryFloor)
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 100,
            generation: generation,
            pts: recoveryFloor,
            duration: CMTime(value: 1, timescale: 25)
        )))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 200,
            generation: generation,
            pts: CMTime(value: 2, timescale: 1),
            duration: CMTime(value: 1, timescale: 1)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 100,
                generation: generation,
                pts: recoveryFloor,
                interlaced: false
            ),
        ], in: harness)

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 900,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 2, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 901,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 51, timescale: 25)
        )))
        try await eventually {
            let decodedIDs = harness.decoder.snapshot().compactMap { operation -> UInt64? in
                if case let .decode(id, decodedGeneration, _) = operation {
                    return decodedGeneration == generation && id >= 900 ? id : nil
                }
                return nil
            }
            return decodedIDs == [900, 901]
        }

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 900,
                generation: generation,
                pts: CMTime(value: 2, timescale: 1),
                interlaced: false
            ),
            PlaybackFakeMedia.decodedFrame(
                id: 901,
                generation: generation,
                pts: CMTime(value: 51, timescale: 25),
                interlaced: false
            ),
        ], in: harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 900,
            generation: generation
        ))
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 901,
            generation: generation
        ))
        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(
            harness.clock.snapshot().anchors.last?.0,
            CMTime(value: 2, timescale: 1)
        )
    }
    func testRecoveryAdvancesToRandomAccessAfterATimestampHole() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        let packetDuration = CMTime(value: 1, timescale: 40)
        for index in 0..<20 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
                duration: packetDuration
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
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        let recoveryFloor = CMTime(value: 6, timescale: 5)
        let randomAccessPTS = CMTimeAdd(
            recoveryFloor,
            CMTimeAdd(PlaybackTuning.default.videoBufferHorizon, packetDuration)
        )

        // The current GOP ends well before the future recovery floor. Put the
        // next independently decodable picture just beyond the active capacity
        // so this exercises gap alignment rather than ordinary decode pacing.
        for index in 10...15 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(1_000 + index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: Int64(index), timescale: 25)
            )))
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 2_000,
            generation: generation,
            randomAccess: true,
            pts: randomAccessPTS
        )))

        harness.clock.setTime(recoveryFloor)
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        let recoveryPacketCount = Int(ceil(
            CMTimeGetSeconds(CMTimeSubtract(randomAccessPTS, recoveryFloor))
                / CMTimeGetSeconds(packetDuration)
        )) + 8
        for index in 0..<recoveryPacketCount {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(200 + index),
                generation: generation,
                pts: CMTimeAdd(
                    recoveryFloor,
                    CMTimeMultiply(packetDuration, multiplier: Int32(index))
                ),
                duration: packetDuration
            )))
        }

        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 2_000 && decodedGeneration == generation
                }
                return false
            }
        }

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2_000,
                generation: generation,
                pts: randomAccessPTS,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(
            harness.clock.snapshot().anchors.last?.0,
            randomAccessPTS
        )
    }
    func testLateVideoBurstCannotBypassDecoderCompletionCredits() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))
        _ = await harness.pipeline.debugSnapshot()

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
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        harness.clock.setTime(CMTime(value: 6, timescale: 5))
        for index in 0..<40 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(3_000 + index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: Int64(1_200 + index), timescale: 1_000)
            )))
        }
        try await eventually {
            let decodeIDs = harness.decoder.snapshot().compactMap { operation -> UInt64? in
                if case let .decode(id, decodedGeneration, _) = operation,
                   decodedGeneration == generation,
                   id >= 3_000 {
                    return id
                }
                return nil
            }
            let snapshot = await harness.pipeline.debugSnapshot()
            return decodeIDs.count == 8 && snapshot.pendingVideoDecodeCount == 32
        }

        for id in 3_000..<3_003 {
            harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
                accessUnitID: UInt64(id),
                generation: generation
            ))
        }
        try await eventually {
            let decodeIDs = harness.decoder.snapshot().compactMap { operation -> UInt64? in
                if case let .decode(id, decodedGeneration, _) = operation,
                   decodedGeneration == generation,
                   id >= 3_000 {
                    return id
                }
                return nil
            }
            let snapshot = await harness.pipeline.debugSnapshot()
            return decodeIDs == Array(UInt64(3_000)...UInt64(3_010))
                && snapshot.pendingVideoDecodeCount == 29
        }
    }
    func testSaturatedDecoderWithoutACompletionRestartsInsteadOfDeadlocking() async throws {
        let harness = makeHarness(
            automaticallyCompleteDecoderSubmissions: false,
            videoDecodeStallTimeout: .milliseconds(20)
        )
        let generation = try await configure(harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 6, timescale: 1)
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

        let recoveryFloor = CMTime(value: 5, timescale: 1)
        harness.clock.setTime(recoveryFloor)

        for index in 0..<8 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(6_000 + index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: Int64(index), timescale: 100)
            )))
        }

        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation > generation
        }
        XCTAssertTrue(harness.decoder.snapshot().contains { operation in
            if case .transitionInvalidate = operation { return true }
            return false
        })
        let restartedGeneration = await harness.pipeline.debugSnapshot().generation
        try await assertSameTimelineRestartCannotRewind(
            harness,
            generation: restartedGeneration,
            recoveryFloor: recoveryFloor,
            baselineAnchorCount: 1
        )
    }
    func testDecoderCompletionBeforeManualWatchdogDeadlineCancelsRecovery() async throws {
        let scheduler = ManualPipelineDelayScheduler()
        let harness = makeHarness(
            automaticallyCompleteDecoderSubmissions: false,
            videoDecodeStallScheduler: scheduler.schedule
        )
        let generation = try await configure(harness)
        let identity = try XCTUnwrap(harness.decoder.activeIdentity)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            identity: identity,
            disposition: .produced
        ))
        _ = await harness.pipeline.debugSnapshot()

        for index in 0..<8 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(8_000 + index),
                generation: generation,
                randomAccess: false
            )))
        }
        var snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.outstandingVideoDecodeCount, 8)
        XCTAssertEqual(scheduler.pendingCount, 1)

        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 8_000,
            identity: identity,
            disposition: .produced
        ))
        XCTAssertTrue(scheduler.fireNext())
        snapshot = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(snapshot.generation, generation)
        XCTAssertEqual(harness.decoder.snapshot().filter {
            if case .transitionInvalidate = $0 { return true }
            return false
        }.count, 1, "only the initial format invalidation is allowed")
    }
    func testManualWatchdogDeadlineBeforeCompletionConsumesOneRecovery() async throws {
        let scheduler = ManualPipelineDelayScheduler()
        let harness = makeHarness(
            automaticallyCompleteDecoderSubmissions: false,
            videoDecodeStallScheduler: scheduler.schedule
        )
        let generation = try await configure(harness)
        let identity = try XCTUnwrap(harness.decoder.activeIdentity)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            identity: identity,
            disposition: .produced
        ))
        _ = await harness.pipeline.debugSnapshot()

        for index in 0..<8 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(8_100 + index),
                generation: generation,
                randomAccess: false
            )))
        }
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(scheduler.pendingCount, 1)

        XCTAssertTrue(scheduler.fireNext())
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 8_100,
            identity: identity,
            disposition: .noFrame
        ))
        var snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertGreaterThan(snapshot.generation, generation)
        let invalidationCount = harness.decoder.snapshot().filter {
            if case .transitionInvalidate = $0 { return true }
            return false
        }.count
        XCTAssertEqual(invalidationCount, 2)

        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 8_100,
            identity: identity,
            disposition: .noFrame
        ))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.decoder.snapshot().filter {
            if case .transitionInvalidate = $0 { return true }
            return false
        }.count, invalidationCount)
        XCTAssertFalse(harness.events.snapshot().contains { event in
            if case .failed = event { return true }
            return false
        })
    }
    func testDecoderTransitionDefersStallWatchdogUntilMatchingCompletion() async throws {
        let scheduler = ManualPipelineDelayScheduler()
        let harness = makeHarness(
            automaticallyCompleteDecoderSubmissions: false,
            videoDecodeStallScheduler: scheduler.schedule
        )
        let generation = try await configure(harness)
        _ = await harness.pipeline.debugSnapshot()
        let activeIdentity = try XCTUnwrap(harness.decoder.activeIdentity)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            identity: activeIdentity,
            disposition: .produced
        ))
        _ = await harness.pipeline.debugSnapshot()

        for index in 0..<7 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(8_200 + index),
                generation: generation,
                randomAccess: false
            )))
        }
        var snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.outstandingVideoDecodeCount, 7)
        XCTAssertEqual(scheduler.pendingCount, 0)

        harness.decoder.setAutomaticallyCompletesTransitions(false)
        harness.decoder.setTransitionRequirement(.reconfigure)
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 8_300,
            generation: generation,
            randomAccess: true
        )))
        snapshot = await harness.pipeline.debugSnapshot()
        let transitionToken = try XCTUnwrap(
            harness.decoder.latestConfigureTransitionToken
        )

        XCTAssertEqual(snapshot.outstandingVideoDecodeCount, 8)
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(
            scheduler.pendingCount,
            0,
            "retained random access is waiting on a transition, not a stalled decode"
        )

        harness.decoder.completeTransition(
            token: transitionToken,
            outcome: .completed
        )
        snapshot = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(snapshot.videoAdmissionOpen)
        XCTAssertEqual(snapshot.outstandingVideoDecodeCount, 8)
        XCTAssertEqual(
            scheduler.pendingCount,
            1,
            "the decode-stall deadline starts only after the retained unit is submitted"
        )
    }
    func testFormatTransitionRetainsMediaThenConfigureTransitionClosesOnlyVideo() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderTransitions: false)
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD1]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        var snapshot = await harness.pipeline.debugSnapshot()
        let generation = snapshot.generation
        let invalidationToken = try XCTUnwrap(
            harness.decoder.latestInvalidatingTransitionToken
        )

        for (id, randomAccess) in [(UInt64(60), true), (61, false), (62, false)] {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: id,
                generation: generation,
                randomAccess: randomAccess
            )))
        }

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 25)
        )))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(harness.audio.snapshot().samples.isEmpty)
        XCTAssertFalse(snapshot.mediaAdmissionOpen)
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 0)
        XCTAssertNil(harness.decoder.latestConfigureTransitionToken)

        harness.decoder.completeTransition(token: invalidationToken, outcome: .completed)
        snapshot = await harness.pipeline.debugSnapshot()
        let transitionToken = try XCTUnwrap(harness.decoder.latestConfigureTransitionToken)
        XCTAssertEqual(harness.audio.snapshot().samples.map(\.id), [1])
        XCTAssertTrue(snapshot.mediaAdmissionOpen)
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(
            snapshot.pendingVideoDecodeCount,
            2,
            "RA starts configure; later FIFO entries remain owned by the pipeline"
        )
        XCTAssertTrue(harness.decoder.decodedAccessUnitIDs(generation: generation).isEmpty)

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 25),
            duration: CMTime(value: 1, timescale: 25)
        )))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.audio.snapshot().samples.map(\.id), [1, 2])
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 2)

        harness.pipeline.receive(decoder: .transitionCompleted(
            token: VideoDecoderTransitionToken(),
            outcome: .completed
        ))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 2)

        harness.decoder.completeTransition(token: transitionToken, outcome: .completed)
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(snapshot.videoAdmissionOpen)
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 0)
        XCTAssertEqual(harness.decoder.snapshot().compactMap { operation -> UInt64? in
            guard case let .decode(id, decodedGeneration, _) = operation,
                  decodedGeneration == generation else { return nil }
            return id
        }, [60, 61, 62])
    }
    func testFreshTrackEpochWaitsForMatchingInvalidationBeforeCommitAndReplay() async throws {
        let harness = makeHarness()
        _ = try await configure(harness)
        _ = await harness.pipeline.debugSnapshot()
        let audioConfigurationCount = harness.audio.snapshot().configured.count
        harness.decoder.setAutomaticallyCompletesTransitions(false)

        let tracks = PlaybackFakeMedia.tracks()
        harness.demux.emit(.discontinuity(tracks, reason: .timelineReset))
        var snapshot = await harness.pipeline.debugSnapshot()
        let generation = snapshot.generation
        let invalidationToken = try XCTUnwrap(
            harness.decoder.latestInvalidatingTransitionToken
        )
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD2]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 70,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 25)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 71,
            generation: generation,
            randomAccess: true
        )))
        snapshot = await harness.pipeline.debugSnapshot()

        XCTAssertFalse(snapshot.mediaAdmissionOpen)
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(harness.audio.snapshot().configured.count, audioConfigurationCount)
        XCTAssertTrue(harness.audio.snapshot().samples.allSatisfy { $0.id != 70 })
        XCTAssertFalse(
            harness.decoder.decodedAccessUnitIDs(generation: generation).contains(71)
        )

        harness.decoder.completeTransition(token: invalidationToken, outcome: .completed)
        snapshot = await harness.pipeline.debugSnapshot()
        let configureToken = try XCTUnwrap(harness.decoder.latestConfigureTransitionToken)

        XCTAssertTrue(snapshot.mediaAdmissionOpen)
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(harness.audio.snapshot().configured.count, audioConfigurationCount + 1)
        XCTAssertTrue(harness.audio.snapshot().samples.contains { $0.id == 70 })

        harness.decoder.completeTransition(token: configureToken, outcome: .completed)
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(snapshot.videoAdmissionOpen)
        XCTAssertTrue(
            harness.decoder.decodedAccessUnitIDs(generation: generation).contains(71)
        )
    }
    func testInlineDecoderTransitionsCannotOutrunFormatContinuation() async throws {
        let harness = makeHarness(decoderTransitionEventsInline: true)
        let generation = try await configure(harness)
        let snapshot = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(snapshot.mediaAdmissionOpen)
        XCTAssertTrue(snapshot.videoAdmissionOpen)
        XCTAssertEqual(harness.audio.snapshot().configured.count, 1)
        XCTAssertEqual(harness.decoder.decodedAccessUnitIDs(generation: generation), [0])
    }
    func testDecoderCompletionRequiresExactIdentityBeforeReleasingCredit() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        let identity = try XCTUnwrap(harness.decoder.activeIdentity)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            identity: identity,
            disposition: .produced
        ))
        _ = await harness.pipeline.debugSnapshot()

        for index in 1...10 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(index),
                generation: generation,
                randomAccess: false
            )))
        }
        var snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 2)
        XCTAssertEqual(harness.decoder.decodedAccessUnitIDs(generation: generation),
                       Array(UInt64(0)...UInt64(8)))

        let staleIdentity = VideoDecoderEventIdentity(
            generation: generation,
            transitionToken: VideoDecoderTransitionToken()
        )
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 1,
            identity: staleIdentity,
            disposition: .noFrame
        ))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 2)
        XCTAssertEqual(harness.decoder.decodedAccessUnitIDs(generation: generation),
                       Array(UInt64(0)...UInt64(8)))

        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 1,
            identity: identity,
            disposition: .cancelled
        ))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 1)
        XCTAssertEqual(harness.decoder.decodedAccessUnitIDs(generation: generation),
                       Array(UInt64(0)...UInt64(9)))

        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 1,
            identity: identity,
            disposition: .noFrame
        ))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 1)
        XCTAssertEqual(harness.decoder.decodedAccessUnitIDs(generation: generation),
                       Array(UInt64(0)...UInt64(9)))
    }
    func testAcceptedFailureAndNoFrameCompletionConsumeOnlyOneRecoverySignal() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        let identity = try XCTUnwrap(harness.decoder.activeIdentity)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            identity: identity,
            disposition: .produced
        ))
        _ = await harness.pipeline.debugSnapshot()

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 70,
            generation: generation,
            randomAccess: false
        )))
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.receive(decoder: harness.submissionFailureEvent(
            accessUnitID: 999,
            failure: .backpressureTimeout,
            identity: identity
        ))
        var snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.generation, generation)

        harness.pipeline.receive(decoder: harness.submissionFailureEvent(
            accessUnitID: 70,
            failure: .backpressureTimeout,
            identity: identity
        ))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertGreaterThan(snapshot.generation, generation)
        let invalidationCount = harness.decoder.snapshot().filter {
            if case .transitionInvalidate = $0 { return true }
            return false
        }.count

        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 70,
            identity: identity,
            disposition: .noFrame
        ))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.decoder.snapshot().filter {
            if case .transitionInvalidate = $0 { return true }
            return false
        }.count, invalidationCount)
    }
    func testTwelveValidNoFrameCompletionsRecoverPerAttemptUntilEpochBudgetExhausts() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        var generation = try await configure(harness)
        var identity = try XCTUnwrap(harness.decoder.activeIdentity)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            identity: identity,
            disposition: .produced
        ))
        _ = await harness.pipeline.debugSnapshot()

        var nextAccessUnitID: UInt64 = 20_000
        for attempt in 1...5 {
            let attemptGeneration = generation
            for completionIndex in 1...12 {
                let accessUnitID = nextAccessUnitID
                nextAccessUnitID &+= 1
                harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                    id: accessUnitID,
                    generation: attemptGeneration,
                    randomAccess: false
                )))
                var snapshot = await harness.pipeline.debugSnapshot()
                XCTAssertEqual(snapshot.outstandingVideoDecodeCount, 1)
                harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
                    accessUnitID: accessUnitID,
                    identity: identity,
                    disposition: .noFrame
                ))
                snapshot = await harness.pipeline.debugSnapshot()
                if completionIndex < 12 {
                    XCTAssertEqual(
                        snapshot.generation,
                        attemptGeneration,
                        "attempt \(attempt) recovered before the twelfth legal no-frame"
                    )
                }
            }

            var snapshot = await harness.pipeline.debugSnapshot()
            if attempt <= 4 {
                XCTAssertGreaterThan(snapshot.generation, attemptGeneration)
                generation = snapshot.generation
                // The first barrier can precede the fake decoder's queued
                // transition completion; the second deterministically observes it.
                _ = await harness.pipeline.debugSnapshot()
                let randomAccessID = nextAccessUnitID
                nextAccessUnitID &+= 1
                harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                    id: randomAccessID,
                    generation: generation,
                    randomAccess: true
                )))
                _ = await harness.pipeline.debugSnapshot()
                _ = await harness.pipeline.debugSnapshot()
                identity = try XCTUnwrap(harness.decoder.activeIdentity)
                harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
                    accessUnitID: randomAccessID,
                    identity: identity,
                    disposition: .produced
                ))
                snapshot = await harness.pipeline.debugSnapshot()
                XCTAssertEqual(snapshot.outstandingVideoDecodeCount, 0)
            } else {
                // Exhaustion enters terminal emergency teardown. That teardown
                // owns its own generation fence/invalidation, but must not open
                // a fifth decoder attempt or publish more than one failure.
                XCTAssertGreaterThan(snapshot.generation, attemptGeneration)
                XCTAssertFalse(snapshot.videoAdmissionOpen)
                await harness.pipeline.stop()
                XCTAssertEqual(harness.events.snapshot().filter { event in
                    if case .failed = event { return true }
                    return false
                }.count, 1)
                XCTAssertEqual(harness.decoder.snapshot().filter {
                    if case .transitionConfigure = $0 { return true }
                    return false
                }.count, 5)
            }
        }

        XCTAssertEqual(harness.decoder.snapshot().filter {
            if case .transitionInvalidate = $0 { return true }
            return false
        }.count, 6, "format + four recoveries + terminal emergency teardown")
    }
    func testResumeReopensVideoAfterTransitionCompletedWhilePaused() async throws {
        let harness = makeHarness()
        _ = try await configure(harness)
        _ = await harness.pipeline.debugSnapshot()
        let initialConfigurationToken = try XCTUnwrap(
            harness.decoder.latestConfigureTransitionToken
        )
        harness.decoder.setAutomaticallyCompletesTransitions(false)

        let replacementFingerprint = MediaFormatFingerprint(bytes: Data([2]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: replacementFingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), replacementFingerprint
        ))
        var snapshot = await harness.pipeline.debugSnapshot()
        let replacementGeneration = snapshot.generation
        let invalidationToken = try XCTUnwrap(
            harness.decoder.latestInvalidatingTransitionToken
        )
        XCTAssertFalse(snapshot.videoAdmissionOpen)

        harness.pipeline.setPaused(true, readinessCycle: 1)
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 90,
            generation: replacementGeneration,
            randomAccess: true
        )))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(snapshot.isPaused)
        XCTAssertEqual(
            snapshot.pendingVideoDecodeCount,
            0,
            "the format transaction owns media until invalidation completes"
        )

        harness.decoder.completeTransition(token: invalidationToken, outcome: .completed)
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(snapshot.isPaused)
        XCTAssertFalse(snapshot.videoAdmissionOpen)
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 1)

        harness.pipeline.setPaused(false, readinessCycle: 2)
        _ = await harness.pipeline.debugSnapshot()
        let resumedConfigurationToken = try XCTUnwrap(
            harness.decoder.latestConfigureTransitionToken
        )
        XCTAssertNotEqual(resumedConfigurationToken, initialConfigurationToken)
        harness.decoder.completeTransition(
            token: resumedConfigurationToken,
            outcome: .completed
        )
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(snapshot.isPaused)
        XCTAssertTrue(snapshot.videoAdmissionOpen)
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 0)
        XCTAssertEqual(
            harness.decoder.decodedAccessUnitIDs(generation: replacementGeneration),
            [90]
        )
    }
    func testRetainedRandomAccessSynchronousRejectionRollsBackCreditAndReopens() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderTransitions: false)
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.tracks()))
        _ = await harness.pipeline.debugSnapshot()
        let fingerprint = MediaFormatFingerprint(bytes: Data([3]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        _ = await harness.pipeline.debugSnapshot()
        let initialInvalidation = try XCTUnwrap(
            harness.decoder.latestInvalidatingTransitionToken
        )
        harness.decoder.completeTransition(token: initialInvalidation, outcome: .completed)
        let generation = (await harness.pipeline.debugSnapshot()).generation

        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 100,
            generation: generation,
            randomAccess: true
        )))
        _ = await harness.pipeline.debugSnapshot()
        let configurationToken = try XCTUnwrap(
            harness.decoder.latestConfigureTransitionToken
        )
        harness.decoder.decodeError = .badData(kVTVideoDecoderBadDataErr)
        harness.decoder.completeTransition(token: configurationToken, outcome: .completed)
        var snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.outstandingVideoDecodeCount, 0)
        XCTAssertTrue(snapshot.videoAdmissionOpen)

        harness.decoder.decodeError = nil
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 101,
            generation: generation,
            randomAccess: false
        )))
        snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 0)
        XCTAssertTrue(
            harness.decoder.decodedAccessUnitIDs(generation: generation).contains(101)
        )
    }
    func testDecoderSessionFailureRestartCannotReanchorBeforeThePausedClock() async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 6, timescale: 1)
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

        let recoveryFloor = CMTime(value: 5, timescale: 1)
        harness.clock.setTime(recoveryFloor)
        harness.pipeline.receive(decoder: harness.submissionFailureEvent(
            .malfunction(kVTVideoDecoderMalfunctionErr),
            generation: generation
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation > generation
        }

        let restartedGeneration = await harness.pipeline.debugSnapshot().generation
        try await assertSameTimelineRestartCannotRewind(
            harness,
            generation: restartedGeneration,
            recoveryFloor: recoveryFloor,
            baselineAnchorCount: 1
        )
    }
    func testPausedDecoderSaturationStartsWatchdogOnlyAfterResume() async throws {
        let stallTimeout: DispatchTimeInterval = .milliseconds(500)
        let scheduler = ManualPipelineDelayScheduler()
        let harness = makeHarness(
            automaticallyCompleteDecoderSubmissions: false,
            videoDecodeStallTimeout: stallTimeout,
            videoDecodeStallScheduler: scheduler.schedule
        )
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 0,
                generation: generation,
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        harness.pipeline.setPaused(true, readinessCycle: 1)
        try await eventually { (await harness.pipeline.debugSnapshot()).isPaused }
        for index in 0..<8 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(6_100 + index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: Int64(index), timescale: 100)
            )))
        }
        try await eventually {
            harness.decoder.snapshot().filter { operation in
                if case let .decode(id, decodedGeneration, _) = operation {
                    return decodedGeneration == generation && id >= 6_100
                }
                return false
            }.count == 8
        }

        // Hold the media executor across the original timeout. Resume is queued
        // before that deadline, so a watchdog incorrectly armed while paused
        // would run immediately behind resume and advance the generation. The
        // correct watchdog starts when resume actually executes instead.
        await drainPipeline(harness)
        XCTAssertTrue(scheduler.delays.isEmpty, "Paused saturation must not arm the decode stall watchdog")

        let blockerEntered = DispatchSemaphore(value: 0)
        let releaseBlocker = DispatchSemaphore(value: 0)
        harness.executor.submit {
            blockerEntered.signal()
            _ = releaseBlocker.wait(timeout: .now() + 2)
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 1), .success)
        harness.pipeline.setPaused(false, readinessCycle: 2)
        XCTAssertTrue(scheduler.delays.isEmpty, "Queued resume must not arm watchdog before executing")
        releaseBlocker.signal()

        try await eventually { !(await harness.pipeline.debugSnapshot()).isPaused }
        let generationAtResume = await harness.pipeline.debugSnapshot().generation
        XCTAssertEqual(generationAtResume, generation)
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertEqual(scheduler.delays, [stallTimeout])

        XCTAssertTrue(scheduler.fireNext())
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation > generation
        }
    }
    func testAudioGapWaitsForInFlightGOPBeforeSelectingNewRandomAccess() async throws {
        let harness = makeHarness(
            automaticallyCompleteDecoderSubmissions: false,
            videoDecodeStallTimeout: .seconds(5)
        )
        let generation = try await configure(harness)
        harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
            accessUnitID: 0,
            generation: generation
        ))
        _ = await harness.pipeline.debugSnapshot()

        harness.audio.setReady(true)
        let packetDuration = CMTime(value: 1, timescale: 40)
        for index in 0..<20 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
                duration: packetDuration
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
        try await eventually { harness.clock.snapshot().anchors.count == 1 }

        let recoveryFloor = CMTime(value: 6, timescale: 5)
        harness.clock.setTime(recoveryFloor)
        for index in 0..<8 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(7_000 + index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: Int64(1_200 + index * 20), timescale: 1_000)
            )))
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 7_100,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 1_460, timescale: 1_000)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 7_200,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 5, timescale: 1)
        )))
        try await eventually {
            let decoded = harness.decoder.snapshot().compactMap { operation -> UInt64? in
                if case let .decode(id, decodedGeneration, _) = operation,
                   decodedGeneration == generation,
                   id >= 7_000 {
                    return id
                }
                return nil
            }
            let snapshot = await harness.pipeline.debugSnapshot()
            return decoded.count == 8 && snapshot.pendingVideoDecodeCount == 2
        }

        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        for index in 0..<180 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(400 + index),
                generation: generation,
                pts: CMTimeAdd(
                    recoveryFloor,
                    CMTimeMultiply(packetDuration, multiplier: Int32(index))
                ),
                duration: packetDuration
            )))
        }
        let closedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(closedSnapshot.pendingVideoDecodeCount, 2)

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        do {
            let normalizedFrames: [DecodedVideoFrame] = try (0..<8).map { (index: Int) throws -> DecodedVideoFrame in
                let frameID = UInt64(7_000 + index)
                let framePTS = CMTime(value: Int64(1_200 + index * 20), timescale: 1_000)
                return try PlaybackFakeMedia.decodedFrame(
                    id: frameID,
                    generation: generation,
                    pts: framePTS,
                    interlaced: false
                )
            }
            try receiveAndReleaseNormalizedFrames(normalizedFrames, in: harness)
        }
        for index in 0..<8 {
            harness.pipeline.receive(decoder: harness.submissionCompletedEvent(
                accessUnitID: UInt64(7_000 + index),
                generation: generation
            ))
        }
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 7_200 && decodedGeneration == generation
                }
                return false
            }
        }
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 7_200,
                generation: generation,
                pts: CMTime(value: 5, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, decodedGeneration, _) = $0 {
                return id == 7_100 && decodedGeneration == generation
            }
            return false
        })
    }
    func testRebufferingAdvancesAudioWindowToDeferredVideoAfterPlaybackOpened() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        let audioDuration = CMTime(value: 1, timescale: 40)

        for index in 0..<20 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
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

        let recoveryPTS = CMTime(value: 3, timescale: 1)
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 100,
            generation: generation,
            randomAccess: true,
            pts: recoveryPTS
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 200,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 25, timescale: 4)
        )))
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)

        for index in 20..<420 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
                duration: audioDuration
            )))
        }
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 100 && decodedGeneration == generation
                }
                return false
            }
        }

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 100,
                generation: generation,
                pts: recoveryPTS,
                interlaced: false
            ),
        ], in: harness)
        try await eventually {
            harness.events.snapshot().filter { $0 == .ready(readinessCycle: 0) }.count == 2
        }
        XCTAssertEqual(harness.display.snapshot().last, "resume")
    }
    func testAudioReplacementContinuesCurrentGOPWithoutWaitingForFutureRandomAccess() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        let audioDuration = CMTime(value: 1, timescale: 40)

        for index in 0..<20 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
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

        harness.audio.setReady(false)
        harness.pipeline.receive(
            audioReadiness: .rendererReplacementStarted,
            generation: generation
        )
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 100,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 3, timescale: 1)
        )))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 200,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 7, timescale: 2)
        )))

        // Audio replacement does not reset VideoToolbox's reference chain. Once
        // audio reaches this GOP, recovery must keep its non-random-access head
        // instead of freezing until the next (potentially five-second) IDR.
        for index in 20..<150 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 40),
                duration: audioDuration
            )))
        }

        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 100 && decodedGeneration == generation
                }
                return false
            }
        }

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 100,
                generation: generation,
                pts: CMTime(value: 3, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        harness.clock.setTime(CMTime(value: 33, timescale: 10))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 200 && decodedGeneration == generation
                }
                return false
            }
        }
        let snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 0)
    }
    func testRendererRecoveryPausesSharedTimelineAndSeedsRetainedAndTrailingFrames() async throws {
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
        try await eventually { harness.events.snapshot().contains(.ready(readinessCycle: 0)) }
        let baselineAnchorCount = harness.clock.snapshot().anchors.count

        harness.renderer.setAutomaticallyCompletesResets(false)
        harness.pipeline.receive(videoRendererRecovery: generation)
        try await eventually { harness.renderer.pendingResetRequest != nil }
        let recovery = try XCTUnwrap(harness.renderer.pendingResetRequest)
        XCTAssertEqual(recovery.seedFrames.map(\.sourceAccessUnitID), [1])
        XCTAssertEqual(harness.display.snapshot().last { $0 == "pause" || $0 == "resume" }, "pause")

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 1, timescale: 25),
                interlaced: false
            ),
        ], in: harness)
        harness.renderer.completePendingReset()

        try await eventually {
            harness.clock.snapshot().anchors.count == baselineAnchorCount + 1
        }
        let deliveredIDs = Set(harness.renderer.snapshot().frames.map(\.sourceAccessUnitID))
        XCTAssertTrue(deliveredIDs.contains(1), "恢复前已接受的帧必须重新播种")
        XCTAssertTrue(deliveredIDs.contains(2), "物理刷新期间到达的帧不得丢失")
        XCTAssertEqual(harness.display.snapshot().last { $0 == "pause" || $0 == "resume" }, "resume")
    }
    func testRendererReplacementSupersedesAsynchronousAnchorPreparation() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.renderer.setAutomaticallyCompletesResets(false)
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
        try await eventually { harness.renderer.pendingResetRequest != nil }
        let preparationCount = harness.audio.snapshot().anchorPreparations.count

        harness.audio.setReady(false)
        harness.pipeline.receive(
            audioReadiness: .rendererReplacementStarted,
            generation: generation
        )
        _ = await harness.pipeline.debugSnapshot()
        harness.renderer.completePendingReset()
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try await eventually { harness.renderer.pendingResetRequest != nil }
        XCTAssertEqual(
            harness.audio.snapshot().anchorPreparations.count,
            preparationCount + 1,
            "新 renderer 必须重新准备共同 PTS，不能复用旧 renderer 的锚定事务"
        )

        harness.renderer.completePendingReset()
        try await eventually {
            harness.clock.snapshot().anchors.count == 1
                && harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
    }
    func testExternalAudioInvalidationClosesAndReopensTheSoleReadinessGate() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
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
            harness.events.snapshot().filter { $0 == .ready(readinessCycle: 0) }.count == 1
        }

        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        try await eventually { harness.display.snapshot().last == "pause" }
        let anchorsAfterInvalidation = harness.clock.snapshot().anchors.count
        XCTAssertEqual(anchorsAfterInvalidation, 1)

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try await eventually {
            harness.events.snapshot().filter { $0 == .ready(readinessCycle: 0) }.count == 2
        }
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 2)
        XCTAssertGreaterThanOrEqual(harness.renderer.snapshot().resets, 3)
    }
}
