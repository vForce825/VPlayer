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

final class PlaybackPipelineVideoAndDeinterlaceTests: XCTestCase, PlaybackPipelineTestSupport {
    func testControllerForwardsSourceProbeBeforeReadyAndRejectsOlderGenerationMetadata() async throws {
        let pipeline = FakeControllerPipeline()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([pipeline]))
        let informationStream = await controller.playbackMediaInformation()
        let stateStream = await controller.events()
        let information = PlaybackStreamRecorder<PlaybackMediaInformation?>()
        let states = PlaybackStreamRecorder<PlaybackState>()
        let collector = Task { for await value in informationStream { information.append(value) } }
        let stateCollector = Task { for await value in stateStream { states.append(value) } }
        defer { collector.cancel(); stateCollector.cancel() }
        addTeardownBlock { await controller.stop() }
        let request = makeRequest(title: "source-before-output")
        await controller.play(request)
        func probe(width: Int32) -> PlaybackMediaInformation {
            PlaybackMediaInformation(sourceWidth: width, sourceHeight: 1_080, scanMode: nil,
                sourceFrameRate: MediaRational(num: 25, den: 1))
        }
        pipeline.emit(.mediaInformation(probe(width: 1_920), generation: .init(rawValue: 0)))
        try await eventually { information.snapshot.last.flatMap { $0 }?.width == 1_920 }
        XCTAssertFalse(states.snapshot.contains { if case .playing = $0 { return true }; return false })
        XCTAssertTrue(information.snapshot.last.flatMap { $0 }?.isSourceProbe == true)
        pipeline.emit(.mediaInformation(probe(width: 1_280), generation: .init(rawValue: 1)))
        try await eventually { information.snapshot.last.flatMap { $0 }?.width == 1_280 }
        let beforeStale = information.snapshot.count
        pipeline.emit(.mediaInformation(probe(width: 640), generation: .init(rawValue: 0)))
        pipeline.emit(.mediaInformation(nil, generation: .init(rawValue: 0)))
        pipeline.emit(.mediaInformation(probe(width: 1_440), generation: .init(rawValue: 1)))
        try await eventually { information.snapshot.last.flatMap { $0 }?.width == 1_440 }
        XCTAssertEqual(information.snapshot.count, beforeStale + 1)
        XCTAssertFalse(information.snapshot.compactMap { $0 }.contains { $0.width == 640 })
        XCTAssertFalse(states.snapshot.contains { if case .playing = $0 { return true }; return false })
        await controller.stop()
        collector.cancel(); stateCollector.cancel()
        await collector.value; await stateCollector.value
    }
    func testControllerClearsMediaInformationAcrossReplacementAndFailure() async throws {
        let first = FakeControllerPipeline()
        let second = FakeControllerPipeline()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([first, second]))
        let stream = await controller.playbackMediaInformation()
        let info = PlaybackStreamRecorder<PlaybackMediaInformation?>()
        let collector = Task {
            for await value in stream { info.append(value) }
        }
        defer { collector.cancel() }
        try await eventually { info.snapshot.count == 1 }
        XCTAssertNil(try XCTUnwrap(info.snapshot.first))

        await controller.play(makeRequest(title: "first"))
        first.emit(.mediaInformation(PlaybackMediaInformation(
            width: 1_920,
            height: 1_080,
            scanMode: .interlaced,
            sourceFrameRate: MediaRational(num: 25, den: 1),
            outputFrameRate: 50,
            isSmoothMotionEnhanced: true
        )))
        try await eventually { info.snapshot.count == 2 }
        let published = try XCTUnwrap(info.snapshot.last.flatMap { $0 })
        XCTAssertEqual(published.width, 1_920)

        await controller.play(makeRequest(title: "second"))
        try await eventually { info.snapshot.count == 3 }
        XCTAssertNil(try XCTUnwrap(info.snapshot.last))

        second.emit(.mediaInformation(PlaybackMediaInformation(
            width: 1_280,
            height: 720,
            scanMode: .progressive,
            sourceFrameRate: MediaRational(num: 30, den: 1),
            outputFrameRate: 30,
            isSmoothMotionEnhanced: false
        )))
        try await eventually { info.snapshot.count == 4 }
        let secondPublished = try XCTUnwrap(info.snapshot.last.flatMap { $0 })
        XCTAssertEqual(secondPublished.width, 1_280)

        second.emit(.failed(.demuxRead(-1)))
        try await eventually { info.snapshot.count == 5 }
        XCTAssertNil(try XCTUnwrap(info.snapshot.last))
        await controller.stop()
        collector.cancel()
        await collector.value
    }
    func testSelectedTrackSourceFactsPublishBeforeFormatsFramesAndReadiness() async throws {
        let harness = makeHarness()
        addTeardownBlock { await harness.pipeline.stop() }
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        let selected = PlaybackFakeMedia.tracks(videoFrameRate: MediaRational(num: 25, den: 1), videoFieldOrder: .tt)
        harness.demux.emit(.tracks(selected))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        let current = await harness.pipeline.debugSnapshot().generation
        let facts = try XCTUnwrap(harness.events.snapshot().compactMap { event -> PlaybackMediaInformation? in
            guard case let .mediaInformation(value, generation) = event, generation == current else { return nil }
            return value
        }.last)
        XCTAssertTrue(facts.isSourceProbe)
        XCTAssertEqual(facts.width, 1_920)
        XCTAssertEqual(facts.height, 1_080)
        XCTAssertEqual(facts.sourceFrameRate, MediaRational(num: 25, den: 1))
        XCTAssertNil(facts.scanMode)
        XCTAssertNil(facts.outputFrameRate)
        XCTAssertFalse(facts.isSmoothMotionEnhanced)
        XCTAssertNil(facts.airPlayOutputMode)
        XCTAssertNil(facts.sourceCategory)
        XCTAssertNil(facts.plannedTransport)
        XCTAssertTrue(harness.decoder.snapshot().isEmpty)
        XCTAssertTrue(harness.renderer.snapshot().frames.isEmpty)
        XCTAssertFalse(harness.events.snapshot().contains { if case .ready = $0 { return true }; return false })
        await harness.pipeline.stop()
    }
    func testSourceFactsSurviveFirstFormatGenerationWithoutClaimingOutputCadence() async throws {
        let harness = makeHarness()
        addTeardownBlock { await harness.pipeline.stop() }
        let generation = try await configure(harness, initialRandomAccessPTS: nil,
            tracks: PlaybackFakeMedia.tracks(videoFrameRate: MediaRational(num: 25, den: 1), videoFieldOrder: .tt))
        let source = try XCTUnwrap(harness.events.snapshot().compactMap { event -> PlaybackMediaInformation? in
            guard case let .mediaInformation(value, eventGeneration) = event,
                  eventGeneration == generation else { return nil }
            return value
        }.last)
        XCTAssertEqual(generation.rawValue, 1)
        XCTAssertTrue(source.isSourceProbe)
        XCTAssertEqual(source.sourceFrameRate, MediaRational(num: 25, den: 1))
        XCTAssertNil(source.scanMode)
        XCTAssertNil(source.outputFrameRate)
        XCTAssertFalse(source.isSmoothMotionEnhanced)
        XCTAssertTrue(harness.yadif.snapshot().orders.isEmpty)
        XCTAssertFalse(harness.events.snapshot().contains { if case .ready = $0 { return true }; return false })
        await harness.pipeline.stop()
    }
    func testSelectedSourceReplacementAndAudioOnlyClearRejectLateOldAssemblyFacts() async throws {
        let harness = makeHarness()
        addTeardownBlock { await harness.pipeline.stop() }
        let initial = try await configure(harness, initialRandomAccessPTS: nil,
            tracks: PlaybackFakeMedia.tracks(videoFrameRate: MediaRational(num: 25, den: 1)))
        let oldVideo = try XCTUnwrap(harness.assemblers.videoInstances.first)
        let base = PlaybackFakeMedia.tracks()
        let replacement = DemuxTrackSet(selectedProgramID: 2,
            video: VideoTrackDescriptor(streamIndex: 202, codec: .h264,
                timeBase: MediaRational(num: 1, den: 90_000)!, width: 1_280, height: 720,
                videoDelay: 0, extradata: Data([0x44]), frameRate: MediaRational(num: 30, den: 1)),
            audio: base.audio)
        harness.demux.emit(.tracks(replacement))
        try await eventually { harness.assemblers.videoInstances.count == 2 }
        let current = await harness.pipeline.debugSnapshot().generation
        XCTAssertGreaterThan(current, initial)
        let replacementEvents = harness.events.snapshot().compactMap { event -> PlaybackMediaInformation? in
            guard case let .mediaInformation(value, eventGeneration) = event,
                  eventGeneration == current else { return nil }
            return value
        }
        let source = try XCTUnwrap(replacementEvents.last)
        XCTAssertTrue(replacementEvents.allSatisfy { $0.width == 1_280 && $0.height == 720 && $0.isSourceProbe })
        XCTAssertEqual(source.sourceFrameRate, MediaRational(num: 30, den: 1))
        let beforeLate = harness.events.snapshot().count
        oldVideo.emit(.format(try PlaybackFakeMedia.videoFormat(), MediaFormatFingerprint(bytes: Data([0xEE]))))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.events.snapshot().count, beforeLate)

        let secondVideo = try XCTUnwrap(harness.assemblers.videoInstances.last)
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        try await eventually { (await harness.pipeline.debugSnapshot()).generation > current }
        let afterAudioOnly = harness.events.snapshot()
        let lastMetadata = afterAudioOnly.last { if case .mediaInformation = $0 { return true }; return false }
        XCTAssertTrue(lastMetadata.map { event in
            if case .mediaInformation(nil, _) = event { return true }
            return false
        } ?? false, "Audio-only replacement must clear source video facts")
        secondVideo.emit(.format(try PlaybackFakeMedia.videoFormat(), MediaFormatFingerprint(bytes: Data([0xEF]))))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.events.snapshot().count, afterAudioOnly.count)
        await harness.pipeline.stop()
    }
    func testRepeatedFormatFactsDeduplicateSourceProbeAndInvalidSourceValuesStayUnknown() async throws {
        let harness = makeHarness()
        addTeardownBlock { await harness.pipeline.stop() }
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        let base = PlaybackFakeMedia.tracks()
        let unknown = DemuxTrackSet(selectedProgramID: 1,
            video: VideoTrackDescriptor(streamIndex: 100, codec: .h264,
                timeBase: MediaRational(num: 1, den: 90_000)!, width: 0, height: 0,
                videoDelay: 0, extradata: Data(), frameRate: MediaRational(num: 1_000, den: 1)),
            audio: base.audio)
        harness.demux.emit(.tracks(unknown))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        XCTAssertFalse(harness.events.snapshot().contains { if case .mediaInformation = $0 { return true }; return false })
        let format = try PlaybackFakeMedia.videoFormat()
        let fingerprint = MediaFormatFingerprint(bytes: Data([0x57]))
        for _ in 0..<64 { harness.pipeline.receive(video: .format(format, fingerprint)) }
        _ = await harness.pipeline.debugSnapshot()
        let snapshots = harness.events.snapshot().compactMap { event -> PlaybackMediaInformation? in
            if case let .mediaInformation(value, _) = event { return value }
            return nil
        }
        XCTAssertEqual(snapshots.count, 1, "Duplicate provisional facts must not flood the bounded event relay")
        let information = try XCTUnwrap(snapshots.first)
        XCTAssertTrue(information.isSourceProbe)
        XCTAssertEqual(information.width, 1_920)
        XCTAssertEqual(information.height, 1_080)
        XCTAssertNil(information.sourceFrameRate)
        XCTAssertNil(information.scanMode)
        XCTAssertNil(information.outputFrameRate)
    }
    func testVideoReadinessWaitsForClassificationAndMediaInformation() async throws {
        let harness = makeHarness(
            classifierConfiguration: ScanClassifierConfiguration(
                progressiveConfirmationFrames: 2,
                exitInterlacedConfirmationFrames: 2
            )
        )
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 1, timescale: 2)
        )))

        let first = try PlaybackFakeMedia.decodedFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            interlaced: false
        )
        harness.pipeline.receive(decoder: harness.frameEvent(first))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.processor.snapshot().metadata.count, 0)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        XCTAssertFalse(harness.events.snapshot().contains {
            if case let .mediaInformation(value?, _) = $0 { return !value.isSourceProbe }
            return false
        })

        let second = try PlaybackFakeMedia.decodedFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 25),
            interlaced: false
        )
        harness.pipeline.receive(decoder: harness.frameEvent(second))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.processor.snapshot().metadata.count, 0)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))

        let third = try PlaybackFakeMedia.decodedFrame(
            id: 3,
            generation: generation,
            pts: CMTime(value: 2, timescale: 25),
            interlaced: false
        )
        harness.pipeline.receive(decoder: harness.frameEvent(third))
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }

        let events = harness.events.snapshot()
        let informationIndex = try XCTUnwrap(events.firstIndex {
            if case let .mediaInformation(information?, _) = $0 { return !information.isSourceProbe }
            return false
        })
        let readyIndex = try XCTUnwrap(events.firstIndex(of: .ready(readinessCycle: 0)))
        XCTAssertLessThan(informationIndex, readyIndex)
        XCTAssertEqual(events.filter { $0 == .ready(readinessCycle: 0) }.count, 1)
    }
    func testStartupKeepsDecodingUntilFieldScanClassificationCanOpenReadiness() async throws {
        let harness = makeHarness(scanProbe: InconclusivePipelineScanProbe())
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 2, timescale: 1)
        )))

        harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
            id: 0,
            generation: generation,
            pts: .zero,
            interlaced: true
        )))
        _ = await harness.pipeline.debugSnapshot()

        for id in 1...6 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(id),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: Int64(id), timescale: 25)
            )))
            try await eventually {
                harness.decoder.snapshot().contains(.decode(
                    UInt64(id),
                    generation,
                    ._EnableAsynchronousDecompression
                ))
            }
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: UInt64(id),
                generation: generation,
                pts: CMTime(value: Int64(id), timescale: 25),
                interlaced: true
            )))
            _ = await harness.pipeline.debugSnapshot()
        }

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        let information = try XCTUnwrap(harness.events.snapshot().compactMap {
            event -> PlaybackMediaInformation? in
            guard case let .mediaInformation(information, eventGeneration) = event,
                  eventGeneration == generation else { return nil }
            return information
        }.last)
        XCTAssertEqual(information.scanMode, .interlaced)
        XCTAssertTrue(information.isSmoothMotionEnhanced)
    }
    func testInterlacedStartupUsesConfiguredVideoBufferDurationBeforeDecode() async throws {
        let harness = makeHarness(tuning: PlaybackTuning(videoBufferSeconds: 2))
        let generation = try await configure(harness, initialRandomAccessPTS: nil)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 3, timescale: 1)
        )))

        func interlacedUnit(index: Int) throws -> CompressedVideoAccessUnit {
            let base = try PlaybackFakeMedia.accessUnit(
                id: UInt64(index + 1),
                generation: generation,
                randomAccess: index == 0 || index == 25,
                pts: CMTime(value: Int64(index), timescale: 25)
            )
            return CompressedVideoAccessUnit(
                id: base.id,
                sampleBuffer: base.sampleBuffer,
                generation: base.generation,
                isRandomAccess: base.isRandomAccess,
                parserMetadata: VideoParserMetadata(
                    fieldOrder: .tt,
                    pictureStructure: .frame,
                    isInterlaced: true,
                    repeatFirstField: false,
                    topFieldFirst: true,
                    sourcePTS90k: nil
                )
            )
        }

        for index in 0..<74 {
            harness.pipeline.receive(video: .accessUnit(try interlacedUnit(index: index)))
        }
        await drainPipeline(harness)
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case .transitionConfigure = $0 { return true }
            return false
        })

        harness.pipeline.receive(video: .accessUnit(try interlacedUnit(index: 74)))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case .transitionConfigure = $0 { return true }
                return false
            }
        }
    }
    func testInterlacedStartupPrerollSkipsHEVCAndReleasesEarlyOnAudioBackpressure() async throws {
        // Part A: HEVC interlaced streams do not skip the initial GOP and must NOT
        // be delayed by H.264 interlaced startup preroll.
        let hevcHarness = makeHarness(tuning: PlaybackTuning(videoBufferSeconds: 2))
        let hevcTracks = DemuxTrackSet(
            selectedProgramID: 1,
            video: VideoTrackDescriptor(
                streamIndex: 100,
                codec: .hevc,
                timeBase: MediaRational(num: 1, den: 90_000)!,
                width: 1_920,
                height: 1_080,
                videoDelay: 0,
                extradata: Data(),
                frameRate: MediaRational(num: 25, den: 1),
                fieldOrder: .tt
            ),
            audio: PlaybackFakeMedia.tracks().audio
        )
        hevcHarness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { hevcHarness.demux.snapshot().startedURLs.count == 1 }
        hevcHarness.demux.emit(.tracks(hevcTracks))
        try await eventually { (await hevcHarness.pipeline.debugSnapshot()).hasTracks }
        let fp = MediaFormatFingerprint(bytes: Data([0xE1]))
        var hevcFormat: CMVideoFormatDescription?
        XCTAssertEqual(
            CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_HEVC,
                width: 1_920,
                height: 1_080,
                extensions: nil,
                formatDescriptionOut: &hevcFormat
            ),
            noErr
        )
        hevcHarness.pipeline.receive(audio: .format(try PlaybackFakeMedia.audioConfiguration(fingerprint: fp)))
        hevcHarness.pipeline.receive(video: .format(try XCTUnwrap(hevcFormat), fp))
        try await eventually { (await hevcHarness.pipeline.debugSnapshot()).generation.rawValue == 1 }
        let hevcGen = await hevcHarness.pipeline.debugSnapshot().generation
        let baseHEVC = try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: hevcGen,
            randomAccess: true,
            pts: .zero
        )
        let interlacedHEVC = CompressedVideoAccessUnit(
            id: baseHEVC.id,
            sampleBuffer: baseHEVC.sampleBuffer,
            generation: baseHEVC.generation,
            isRandomAccess: true,
            parserMetadata: VideoParserMetadata(
                fieldOrder: .tt,
                pictureStructure: .frame,
                isInterlaced: true,
                repeatFirstField: false,
                topFieldFirst: true,
                sourcePTS90k: nil
            )
        )
        hevcHarness.pipeline.receive(video: .accessUnit(interlacedHEVC))
        try await eventually {
            hevcHarness.decoder.snapshot().contains {
                if case .transitionConfigure = $0 { return true }
                return false
            }
        }

        // Part B: H.264 interlaced startup preroll must release early when audio becomes
        // backpressured so long-GOP live streams cannot overflow audio.replay.capacity.
        let h264Harness = makeHarness(tuning: PlaybackTuning(videoBufferSeconds: 4))
        let h264Gen = try await configure(h264Harness, initialRandomAccessPTS: nil)
        let firstBase = try PlaybackFakeMedia.accessUnit(id: 1, generation: h264Gen, randomAccess: true, pts: .zero)
        let firstInterlaced = CompressedVideoAccessUnit(
            id: firstBase.id,
            sampleBuffer: firstBase.sampleBuffer,
            generation: firstBase.generation,
            isRandomAccess: true,
            parserMetadata: VideoParserMetadata(
                fieldOrder: .tt,
                pictureStructure: .frame,
                isInterlaced: true,
                repeatFirstField: false,
                topFieldFirst: true,
                sourcePTS90k: nil
            )
        )
        h264Harness.pipeline.receive(video: .accessUnit(firstInterlaced))
        await drainPipeline(h264Harness)
        XCTAssertFalse(h264Harness.decoder.snapshot().contains {
            if case .transitionConfigure = $0 { return true }
            return false
        })

        h264Harness.audio.setInputBackpressured(true)
        let secondBase = try PlaybackFakeMedia.accessUnit(
            id: 2,
            generation: h264Gen,
            randomAccess: true,
            pts: CMTime(value: 1, timescale: 1)
        )
        let secondInterlaced = CompressedVideoAccessUnit(
            id: secondBase.id,
            sampleBuffer: secondBase.sampleBuffer,
            generation: secondBase.generation,
            isRandomAccess: true,
            parserMetadata: VideoParserMetadata(
                fieldOrder: .tt,
                pictureStructure: .frame,
                isInterlaced: true,
                repeatFirstField: false,
                topFieldFirst: true,
                sourcePTS90k: nil
            )
        )
        h264Harness.pipeline.receive(video: .accessUnit(secondInterlaced))
        try await eventually {
            h264Harness.decoder.snapshot().contains {
                if case .transitionConfigure = $0 { return true }
                return false
            }
        }
    }
    func testDemuxNotThrottledByAudioBackpressureWhileReadinessIsClosedDuringRecovery() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)

        // Close readiness (simulating display mode switch / recovery) while audio is backpressured.
        harness.pipeline.displayModeSwitchStarted()
        harness.audio.setInputBackpressured(true)

        let admitted = PipelineLockedFlag()
        let packet = PlaybackFakeMedia.videoPacket(marker: 77)
        DispatchQueue.global().async {
            harness.demux.emit(.packet(packet))
            admitted.set()
        }
        try await eventually { admitted.value }
        try await eventually {
            harness.assemblers.video.packets.last?.data == packet.data
        }
    }
    func testPlaybackPipelineAndControllerDeduplicateIdenticalMediaInformation() async throws {
        // Part A: PlaybackPipeline emits .mediaInformation once per generation when unchanged.
        let harness = makeHarness()
        let generation = try await configure(harness)
        try await openInitialSharedTimeline(harness, generation: generation)
        try await eventually {
            harness.events.snapshot().contains {
                if case let .mediaInformation(info?, gen) = $0 { return !info.isSourceProbe && gen == generation }
                return false
            }
        }
        for index in 3...8 {
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: UInt64(index),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 25),
                interlaced: false
            )))
        }
        await drainPipeline(harness)
        let resolvedInfoCount = harness.events.snapshot().filter {
            if case let .mediaInformation(info?, gen) = $0 { return !info.isSourceProbe && gen == generation }
            return false
        }.count
        XCTAssertEqual(resolvedInfoCount, 1)

        // Part B: PlaybackController deduplicates identical consecutive .mediaInformation events.
        let pipeline = FakeControllerPipeline()
        let controller = makeRoutedPlaybackController(factory: FakeControllerPipelineFactory([pipeline]))
        let stream = await controller.playbackMediaInformation()
        let recorder = PlaybackStreamRecorder<PlaybackMediaInformation?>()
        let collector = Task { for await value in stream { recorder.append(value) } }
        defer { collector.cancel() }
        try await eventually { recorder.snapshot.count == 1 }

        let request = makeRequest(title: "dedup-info")
        await controller.play(request)
        let info = PlaybackMediaInformation(
            width: 1_920,
            height: 1_080,
            scanMode: .progressive,
            sourceFrameRate: MediaRational(num: 60_000, den: 1_001),
            outputFrameRate: 60_000.0 / 1_001.0,
            isSmoothMotionEnhanced: false
        )
        for _ in 0..<5 {
            pipeline.emit(.mediaInformation(info, generation: MediaGeneration(rawValue: 1)))
        }
        pipeline.emit(.ready(readinessCycle: 0))
        try await eventually { await controller.currentStateForTesting == .playing(request) }
        XCTAssertEqual(recorder.snapshot.count, 2)
        await controller.stop()
    }
    func testDecoderSessionRestartClearsMediaInformationAndPreservesTimelineCadence() async throws {
        try await assertDecoderRestartMetadata(sourceFrameRate: nil)
    }
    func testSource25ProbeProgressesToOutput50WithoutDowngrade() async throws {
        try await assertDecoderRestartMetadata(sourceFrameRate: MediaRational(num: 25, den: 1))
    }
    func testBypassWithoutTrustedSourceFrameRateLeavesOutputFrameRateUnknown() async throws {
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
                interlaced: false,
                duration: CMTime(value: 1, timescale: 25)
            ),
        ], in: harness)

        var information: PlaybackMediaInformation?
        try await eventually {
            information = harness.events.snapshot().compactMap { event -> PlaybackMediaInformation? in
                if case let .mediaInformation(information, eventGeneration) = event,
                   eventGeneration == generation, information?.isSourceProbe == false {
                    return information
                }
                return nil
            }.first
            return information != nil
        }
        let resolvedInformation = try XCTUnwrap(information)
        XCTAssertNil(resolvedInformation.sourceFrameRate)
        XCTAssertNil(resolvedInformation.outputFrameRate)
        XCTAssertFalse(resolvedInformation.isSmoothMotionEnhanced)
    }
    func testProgressiveUsesPassthroughAndSignalledInterlaceUsesYADIF() async throws {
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
                id: 1, generation: generation, pts: .zero, interlaced: false
            ),
        ], in: harness)
        try await eventually { !harness.processor.snapshot().metadata.isEmpty }
        let passthroughCount = harness.processor.snapshot().metadata.count

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 10,
                generation: generation,
                pts: CMTime(value: 10, timescale: 25),
                interlaced: true
            ),
        ], in: harness)
        try await eventually { !harness.yadif.snapshot().orders.isEmpty }

        XCTAssertEqual(harness.processor.snapshot().metadata.count, passthroughCount)
        XCTAssertTrue(harness.processor.snapshot().metadata.allSatisfy { $0.isInterlaced == false })
        let routedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(routedSnapshot.requiredVideoFrameCount, 2)
    }
    func testTrackFieldOrderSelectsYADIFBeforeTheFirstDecodedFrame() async throws {
        let harness = makeHarness()

        _ = try await configure(
            harness,
            tracks: PlaybackFakeMedia.tracks(videoFieldOrder: .tt)
        )

        let snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.requiredVideoFrameCount, 2)
        XCTAssertTrue(harness.processor.snapshot().metadata.isEmpty)
        XCTAssertTrue(harness.yadif.snapshot().orders.isEmpty)
    }
    func testPipelineReadinessRequirementTracksCurrentCoordinatorRoute() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        let initialSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(initialSnapshot.requiredVideoFrameCount, 1)

        let base = try PlaybackFakeMedia.decodedFrame(
            id: 10,
            generation: generation,
            pts: .zero,
            interlaced: true
        )
        harness.pipeline.receive(decoder: harness.frameEvent(DecodedVideoFrame(
            accessUnitID: base.accessUnitID,
            pixelBuffer: base.pixelBuffer,
            presentationTimeStamp: base.presentationTimeStamp,
            duration: base.duration,
            generation: base.generation,
            parserMetadata: VideoParserMetadata(
                fieldOrder: .tt,
                pictureStructure: .topField,
                isInterlaced: true,
                repeatFirstField: false,
                topFieldFirst: true,
                sourcePTS90k: 0
            ),
            formatMetadata: base.formatMetadata
        )))

        try await eventually {
            await harness.pipeline.debugSnapshot().requiredVideoFrameCount == 2
        }
        let routedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(routedSnapshot.generation, generation)
        XCTAssertEqual(harness.display.snapshot().last, "pause")
        XCTAssertEqual(harness.renderer.snapshot().flushes.last, generation)
    }
    func testClosedReadinessPreservesEarliestBoundedVideoWindowUntilLaggingAudioCatchesUp() async throws {
        let metrics = PlaybackMetrics(
            channelID: "video-lead",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        // Keep this bounded-window regression on the production classifier
        // cadence: route selection after the eighth progressive observation
        // is what makes the first post-classification frame the 1.1s anchor.
        let harness = makeHarness(
            classifierConfiguration: .init(),
            metrics: metrics
        )
        let generation = try await configure(harness)
        harness.audio.setReady(true)

        let frames = try (0..<24).map { index in
            try PlaybackFakeMedia.decodedFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: 50 + Int64(index), timescale: 50),
                interlaced: false
            )
        }
        try receiveAndReleaseNormalizedFrames(frames, in: harness)
        await drainPipeline(harness)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
        let closedSnapshot = try XCTUnwrap(metrics.snapshot(window: .seconds(60)))
        XCTAssertEqual(
            closedSnapshot.retainedVideoCount,
            PlaybackPipeline.startupRetainedVideoCapacity
        )
        XCTAssertEqual(closedSnapshot.videoFirstPTSSeconds ?? -1, 1.1, accuracy: 0.001)

        for index in 0..<6 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 4),
                duration: CMTime(value: 1, timescale: 4)
            )))
        }

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(harness.clock.snapshot().anchors.last?.0, CMTime(value: 55, timescale: 50))
        XCTAssertEqual(harness.display.snapshot().last, "resume")
    }
    func testClosedReadinessPreservesEarlyAudioWhenIngestOutrunsVideoDecode() async throws {
        let metrics = PlaybackMetrics(
            channelID: "audio-leads-video-decode",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)
        harness.audio.setReady(true)

        let audioDuration = CMTime(value: 1, timescale: 50)
        let continuityCapacity = 512
        for index in 0..<continuityCapacity {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 50),
                duration: audioDuration
            )))
        }
        try await eventually {
            metrics.snapshot(window: .seconds(60)).retainedAudioCount
                == continuityCapacity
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
    func testRetentionBudgetCannotAdvertiseUnretainedAudioCoverage() async throws {
        let metrics = PlaybackMetrics(
            channelID: "retained-audio-coverage",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 2,
            maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = makeHarness(
            metrics: metrics,
            audioContinuityRetentionLimits: limits
        )
        let generation = try await configure(harness)

        for id in 0..<3 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id + 1),
                generation: generation,
                pts: CMTime(value: Int64(id), timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            )))
        }

        try await eventually {
            metrics.snapshot(window: .seconds(60)).retainedAudioCount == 2
        }
        let snapshot = metrics.snapshot(window: .seconds(60))
        XCTAssertEqual(snapshot.audioFirstPTSSeconds, 1)
        XCTAssertEqual(snapshot.audioDurationSeconds, 2)
        XCTAssertFalse(snapshot.readinessOpen)
    }
    func testSmallContinuityBudgetWithRecoveryFloorEventuallyReopensOnFutureVideo() async throws {
        let metrics = PlaybackMetrics(
            channelID: "small-retention-recovery",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 2,
            maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = makeHarness(
            metrics: metrics,
            audioContinuityRetentionLimits: limits
        )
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

        let floor = CMTime(value: 1, timescale: 2)
        harness.clock.setTime(floor)
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        for id in 1...3 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id + 1),
                generation: generation,
                pts: CMTime(value: Int64(id), timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            )))
        }
        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 3, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }

        XCTAssertEqual(harness.clock.snapshot().anchors.last?.0, CMTime(value: 3, timescale: 1))
        XCTAssertEqual(metrics.snapshot(window: .seconds(60)).audioFirstPTSSeconds, 3)
        let floorUpdates = harness.audio.snapshot().recoveryFloors
        guard !floorUpdates.isEmpty else {
            return XCTFail("renderer recovery floor was never synchronized")
        }
        XCTAssertNil(floorUpdates[floorUpdates.index(before: floorUpdates.endIndex)])
        XCTAssertFalse(harness.events.snapshot().contains {
            if case .failed = $0 { return true }
            return false
        })
    }
    func testGateNeverReceivesOrOpensAcrossDisconnectedAudioRetention() async throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 2,
            maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = makeHarness(audioContinuityRetentionLimits: limits)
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

        harness.clock.setTime(CMTime(value: 1, timescale: 2))
        harness.audio.setReady(false)
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        for id in 1...3 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(id + 1),
                generation: generation,
                pts: CMTime(value: Int64(id), timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            )))
        }
        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 3, timescale: 2),
                interlaced: false
            ),
        ], in: harness)
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)

        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 3,
                generation: generation,
                pts: CMTime(value: 3, timescale: 1),
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 2 }
        XCTAssertEqual(harness.clock.snapshot().anchors.last?.0, CMTime(value: 3, timescale: 1))
    }
    func testFiveSecondAudioSegmentBurstPreservesRecoveryWindowAtPlaybackClock() async throws {
        let metrics = PlaybackMetrics(
            channelID: "five-second-audio-burst",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        let packetDuration = CMTime(value: 1_024, timescale: 44_100)

        for index in 0..<12 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTimeMultiply(packetDuration, multiplier: Int32(index)),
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
        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        harness.clock.setTime(CMTime(value: 1, timescale: 1))

        // HLS delivers this whole five-second segment in a short burst. The
        // recovery history must not slide to the final ~3 seconds while video
        // callbacks are still close to the playback clock.
        for index in 12..<216 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTimeMultiply(packetDuration, multiplier: Int32(index)),
                duration: packetDuration
            )))
        }

        try await eventually {
            metrics.snapshot(window: .seconds(60)).retainedAudioCount > 128
        }
        let snapshot = try XCTUnwrap(metrics.snapshot(window: .seconds(60)))
        XCTAssertLessThanOrEqual(snapshot.audioFirstPTSSeconds ?? .infinity, 1)
        XCTAssertTrue(snapshot.readinessOpen)
    }
    func testFiveSecondVideoSegmentStaysCompressedAndDrainsAsClockAdvances() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        let audioDuration = CMTime(value: 1_024, timescale: 44_100)
        for index in 0..<216 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTimeMultiply(audioDuration, multiplier: Int32(index)),
                duration: audioDuration
            )))
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true,
            pts: .zero
        )))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 1 && decodedGeneration == generation
                }
                return false
            }
        }
        harness.audio.setReady(true)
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

        for index in 2...150 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: Int64(index - 1), timescale: 30)
            )))
        }
        let capacityFrameCount = Int64(
            CMTimeGetSeconds(PlaybackTuning.default.videoBufferHorizon) * 30
        )
        let lastUnitInsideCapacity = UInt64(capacityFrameCount + 1)
        let firstUnitBeyondCapacity = lastUnitInsideCapacity + 1
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == lastUnitInsideCapacity
                        && decodedGeneration == generation
                }
                return false
            }
        }
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, _, _) = $0 {
                return id == firstUnitBeyondCapacity
            }
            return false
        })
        let bufferedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertGreaterThan(bufferedSnapshot.pendingVideoDecodeCount, 0)

        harness.clock.setTime(CMTime(value: 1, timescale: 1))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 30 && decodedGeneration == generation
                }
                return false
            }
        }
        let drainedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertLessThan(drainedSnapshot.pendingVideoDecodeCount, 140)
        await harness.pipeline.stop()
    }
    func testRunningDecodeAdmissionFillsTheActualPresentationCapacity() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 3, timescale: 1)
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

        // The default presentation capacity spans two seconds for this small
        // test format. Feed a 25 fps decoder all the way to that real capacity;
        // a fixed quarter-second lead would starve a frame-threaded decoder well
        // before it had enough reference pictures to produce continuously.
        let frameRate: Int64 = 25
        let lastIndexInsideCapacity = Int64(
            CMTimeGetSeconds(PlaybackTuning.default.videoBufferHorizon)
                * Double(frameRate)
        )
        let firstIndexBeyondCapacity = lastIndexInsideCapacity + 1
        for index in 1...firstIndexBeyondCapacity {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(1_000 + index),
                generation: generation,
                randomAccess: false,
                pts: CMTime(value: index, timescale: CMTimeScale(frameRate))
            )))
        }

        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == UInt64(1_000 + lastIndexInsideCapacity)
                        && decodedGeneration == generation
                }
                return false
            }
        }
        await drainPipeline(harness)
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, _, _) = $0 {
                return id == UInt64(1_000 + firstIndexBeyondCapacity)
            }
            return false
        })
        await harness.pipeline.stop()
    }
    func testTwoFiveSecondHLSSegmentsFitCompressedReservoirAndDrainWithoutDroppingTail() async throws {
        let metrics = PlaybackMetrics(
            channelID: "two-five-second-segments",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)
        let audioDuration = CMTime(value: 1_024, timescale: 44_100)

        // Starting one segment behind the live edge makes FFmpeg deliver about
        // ten seconds immediately: 300 video access units at 30 fps and 431 AAC
        // packets at 44.1 kHz. Both segment tails must remain compressed while
        // the clock is still at the beginning of the first segment.
        for index in 0..<431 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTimeMultiply(audioDuration, multiplier: Int32(index)),
                duration: audioDuration
            )))
        }
        for index in 1...300 {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(index),
                generation: generation,
                randomAccess: index == 1 || index == 151,
                pts: CMTime(value: Int64(index - 1), timescale: 30)
            )))
        }

        try await eventually {
            (await harness.pipeline.debugSnapshot()).pendingVideoDecodeCount > 280
        }
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, decodedGeneration, _) = $0 {
                return id == 300 && decodedGeneration == generation
            }
            return false
        })
        XCTAssertEqual(
            metrics.snapshot(window: .seconds(60)).videoDropCountsBySource[
                VideoDropSource.decodeSubmissionBacklog.rawValue
            ],
            0
        )

        harness.audio.setReady(true)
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

        // The final AU is at 299/30 seconds. Advancing the clock puts it inside
        // the active presentation capacity and proves it was retained rather
        // than silently shed when the two-segment burst arrived.
        harness.clock.setTime(CMTime(value: 39, timescale: 4))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 300 && decodedGeneration == generation
                }
                return false
            }
        }
        try await eventually {
            (await harness.pipeline.debugSnapshot()).pendingVideoDecodeCount == 0
        }
        XCTAssertEqual(
            metrics.snapshot(window: .seconds(60)).videoDropCountsBySource[
                VideoDropSource.decodeSubmissionBacklog.rawValue
            ],
            0
        )
        await harness.pipeline.stop()
    }
    func testOpenPlaybackPacesVideoFromClockNotAudioRecoveryHistory() async throws {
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
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }

        // The compressed audio renderer can already own later samples even
        // when the bounded recovery history ends here. Running video follows
        // the shared clock; using this stale history as a second ceiling would
        // strand every access unit after 0.75 seconds.
        harness.clock.setTime(CMTime(value: 10, timescale: 1))
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 100,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 101, timescale: 10)
        )))

        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, decodedGeneration, _) = $0 {
                    return id == 100 && decodedGeneration == generation
                }
                return false
            }
        }
        let snapshot = await harness.pipeline.debugSnapshot()
        XCTAssertEqual(snapshot.pendingVideoDecodeCount, 0)
    }
    func testClosedReadinessPreservesDeferredHeadWhenBacklogIsFull() async throws {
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
        harness.pipeline.receive(audioReadiness: .invalidated, generation: generation)
        for index in 0..<PlaybackPipeline.pendingVideoDecodeCapacity {
            harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
                id: UInt64(1_000 + index),
                generation: generation,
                randomAccess: index == 0,
                pts: CMTime(value: Int64(120 + index), timescale: 40)
            )))
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 9_999,
            generation: generation,
            randomAccess: true,
            pts: CMTime(value: 9, timescale: 1)
        )))

        for index in 20..<160 {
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
                    return id == 1_000 && decodedGeneration == generation
                }
                return false
            }
        }
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, _, _) = $0 { return id == 9_999 }
            return false
        })
    }
    func testClosedReadinessKeepsDecoderPoolHeadroomAndDefersDisplaySubmission() async throws {
        let metrics = PlaybackMetrics(
            channelID: "decoder-pool-headroom",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)

        // A full horizon of 25 fps video.
        let framesPerHorizon = 25
        let frames = try (0..<framesPerHorizon).map { index in
            try PlaybackFakeMedia.decodedFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 25),
                interlaced: false
            )
        }
        try receiveAndReleaseNormalizedFrames(frames, in: harness)

        try await eventually {
            metrics.snapshot(window: .seconds(60)).retainedVideoCount ==
                PlaybackPipeline.startupRetainedVideoCapacity
        }
        XCTAssertLessThan(PlaybackPipeline.startupRetainedVideoCapacity, framesPerHorizon)
        XCTAssertTrue(harness.renderer.snapshot().frames.isEmpty)
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
    }
    func testFourKDecodeWaitsForInterleavedAudioInsteadOfOverflowingDecodedSurfaces() async throws {
        let metrics = PlaybackMetrics(
            channelID: "4k-compressed-video-pacing",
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
            duration: CMTime(value: 1, timescale: 2)
        )))

        let duration = CMTime(value: 1, timescale: 50)
        let dimensions = CMVideoDimensions(width: 3_840, height: 2_160)
        for index in 0..<8 {
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 50),
                interlaced: false,
                duration: duration,
                dimensions: dimensions,
                bitDepth: 10
            )))
        }
        try await eventually {
            metrics.snapshot(window: .seconds(60)).retainedVideoCount > 0
        }

        let futureID: UInt64 = 900
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: futureID,
            generation: generation,
            randomAccess: false,
            pts: CMTime(value: 1, timescale: 1),
            duration: duration
        )))
        await drainPipeline(harness)
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, _, _) = $0 { return id == futureID }
            return false
        })

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 2),
            duration: CMTime(value: 1, timescale: 2)
        )))
        await drainPipeline(harness)
        XCTAssertFalse(harness.decoder.snapshot().contains {
            if case let .decode(id, _, _) = $0 { return id == futureID }
            return false
        })
        harness.clock.setTime(CMTime(value: 4, timescale: 5))
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 3,
            generation: generation,
            pts: CMTime(value: 1, timescale: 1),
            duration: duration
        )))
        try await eventually {
            harness.decoder.snapshot().contains {
                if case let .decode(id, _, _) = $0 { return id == futureID }
                return false
            }
        }
    }
    func testLateStartingAudioReleasesBoundedEarlyVideoWindowBeforeAnotherDecoderCallback() async throws {
        let metrics = PlaybackMetrics(
            channelID: "late-audio",
            now: { 1 },
            residentMemoryProvider: { 1 }
        )
        let harness = makeHarness(metrics: metrics)
        let generation = try await configure(harness)
        harness.audio.setReady(true)

        let earlyFrames = try (0..<50).map { index in
            try PlaybackFakeMedia.decodedFrame(
                id: UInt64(index + 1),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 25),
                interlaced: false
            )
        }
        try receiveAndReleaseNormalizedFrames(earlyFrames, in: harness)
        try await eventually {
            metrics.snapshot(window: .seconds(60)).retainedVideoCount ==
                PlaybackPipeline.startupRetainedVideoCapacity
        }

        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: CMTime(value: 5, timescale: 1),
            duration: CMTime(value: 1, timescale: 4)
        )))

        try await eventually {
            metrics.snapshot(window: .seconds(60)).retainedVideoCount == 0
        }
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 0)))
    }
    func testPauseDuringAsynchronousVideoResetCanReanchorAfterResume() async throws {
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

        harness.pipeline.setPaused(true, readinessCycle: 1)
        try await eventually { (await harness.pipeline.debugSnapshot()).isPaused }
        harness.renderer.completePendingReset()
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(harness.events.snapshot().contains(.ready(readinessCycle: 1)))

        harness.pipeline.setPaused(false, readinessCycle: 2)
        try await eventually { harness.renderer.pendingResetRequest != nil }
        harness.renderer.completePendingReset()

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 2))
        }
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
    }
    func testDisplayModeSwitchDuringAsynchronousVideoResetCanReanchorAfterSwitch() async throws {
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

        harness.pipeline.displayModeSwitchStarted()
        _ = await harness.pipeline.debugSnapshot()
        harness.renderer.completePendingReset()
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertTrue(harness.clock.snapshot().anchors.isEmpty)

        harness.pipeline.displayModeSwitchEnded()
        try await eventually { harness.renderer.pendingResetRequest != nil }
        harness.renderer.completePendingReset()

        try await eventually {
            harness.events.snapshot().contains(.ready(readinessCycle: 0))
        }
        XCTAssertEqual(harness.clock.snapshot().anchors.count, 1)
    }
    func testDisplayModeSwitchWaitsForLaterReadinessThenResetsBeforeTheOnlyResume() async throws {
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
                id: 1, generation: generation, pts: .zero, interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.display.snapshot().last == "resume" }
        let phasesBeforeModeSwitch = harness.events.snapshot().filter {
            if case .phase = $0 { return true }
            return false
        }.count

        harness.pipeline.displayModeSwitchStarted()
        harness.pipeline.receive(videoRendererRecovery: generation)
        harness.audio.setReady(false)
        harness.pipeline.displayModeSwitchEnded()
        try await eventually { harness.display.snapshot().last == "pause" }
        let operationsWhileClosed = harness.display.snapshot()
        XCTAssertFalse(operationsWhileClosed.suffix(2).contains("reset"))

        harness.audio.setReady(true)
        harness.pipeline.receive(audioReadiness: .available, generation: generation)
        try await eventually { harness.display.snapshot().suffix(2) == ["reset", "resume"] }
        XCTAssertEqual(
            harness.display.snapshot().dropFirst(operationsWhileClosed.count).filter {
                $0 == "resume"
            }.count,
            1
        )
        XCTAssertEqual(
            harness.events.snapshot().filter {
                if case .phase = $0 { return true }
                return false
            }.count,
            phasesBeforeModeSwitch,
            "display output configuration must not surface as playback recovery"
        )
    }
    func testRepeatedFramesWithSameFormatRouteAndCadenceRequestCriteriaOnlyOnce() async throws {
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
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 1, timescale: 25),
                interlaced: false
            ),
            PlaybackFakeMedia.decodedFrame(
                id: 3,
                generation: generation,
                pts: CMTime(value: 2, timescale: 25),
                interlaced: false
            ),
        ], in: harness)
        try await eventually {
            harness.renderer.snapshot().frames.count >= 3
        }

        XCTAssertEqual(
            harness.display.snapshot().filter { $0.hasPrefix("criteria:") }.count,
            1
        )
    }
    func testAudioBackpressureWaitsForRendererAndStopReleasesBlockedDemux() async throws {
        for releaseByStopping in [false, true] {
            let harness = makeHarness()
            addTeardownBlock { await harness.pipeline.stop() }
            let generation = try await configure(harness)
            try await openInitialSharedTimeline(harness, generation: generation)
            harness.audio.setInputBackpressured(true)
            let started = PipelineLockedFlag()
            let finished = PipelineLockedFlag()
            let emitter = Task.detached {
                started.set()
                harness.demux.emit(.packet(DemuxPacket(
                    streamIndex: 100, codec: .video(.h264), data: Data([0]),
                    presentationTimeStamp: CMTime(value: 8, timescale: 1),
                    decodeTimeStamp: .invalid, duration: CMTime(value: 1, timescale: 25),
                    isKey: false, isCorrupt: false
                )))
                finished.set()
            }
            try await eventually { started.value }
            await drainPipelineAfterScheduledPollTick(harness)
            XCTAssertFalse(finished.value, "音频背压期间应暂停读取，保留尚未播放的音频")
            if releaseByStopping { await harness.pipeline.stop() }
            else { harness.audio.setInputBackpressured(false) }
            try await eventually { finished.value }
            await emitter.value
            await harness.pipeline.stop()
        }
    }
    func testPauseKeepsBoundedPacketsAndBackpressuresUntilResume() async throws {
        let harness = makeHarness()
        _ = try await configure(harness)
        harness.pipeline.setPaused(true, readinessCycle: 1)
        try await eventually { (await harness.pipeline.debugSnapshot()).isPaused }

        let finished = PipelineLockedFlag()
        let emitter = Task.detached {
            for id in 0..<PlaybackPipeline.deferredPacketCapacity + 1 {
                harness.demux.emit(.packet(DemuxPacket(
                    streamIndex: 100,
                    codec: .video(.h264),
                    data: Data([UInt8(id & 0xff)]),
                    presentationTimeStamp: CMTime(value: Int64(id), timescale: 25),
                    decodeTimeStamp: .invalid,
                    duration: CMTime(value: 1, timescale: 25),
                    isKey: false,
                    isCorrupt: false
                )))
            }
            finished.set()
        }
        try await eventually { (await harness.pipeline.debugSnapshot()).deferredPacketCount == PlaybackPipeline.deferredPacketCapacity }
        XCTAssertFalse(finished.value)
        XCTAssertEqual(harness.demux.snapshot().cancelCount, 0)

        harness.pipeline.setPaused(false, readinessCycle: 2)
        _ = await emitter.value
        try await eventually { finished.value }
        let resumedSnapshot = await harness.pipeline.debugSnapshot()
        XCTAssertLessThanOrEqual(resumedSnapshot.deferredPacketCount, PlaybackPipeline.deferredPacketCapacity)
    }
    func testDisplaySubmissionResumesOnEveryReadinessOpenNotJustTheFirst() async throws {
        let harness = makeHarness()
        let generation = try await configure(harness)
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1, generation: generation, pts: .zero, duration: CMTime(value: 1, timescale: 4)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 1, generation: generation, pts: .zero, interlaced: false
            ),
        ], in: harness)
        // `updateDisplayCriteria` also records operations, so compare only the
        // submission transitions.
        func lastSubmissionOperation() -> String? {
            harness.display.snapshot().last { $0 == "pause" || $0 == "resume" }
        }
        try await eventually { lastSubmissionOperation() == "resume" }

        // An audio renderer replacement closes the gate and pauses submission.
        harness.pipeline.receive(
            audioReadiness: .invalidated,
            generation: generation
        )
        try await eventually { lastSubmissionOperation() == "pause" }

        // Reopening must resume submission again. Leaving it paused strands the
        // presentation queue: frames keep arriving and overflow without ever
        // being selected for display.
        harness.pipeline.receive(
            audioReadiness: .available,
            generation: generation
        )
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 2,
            generation: generation,
            pts: CMTime(value: 1, timescale: 4),
            duration: CMTime(value: 1, timescale: 4)
        )))
        try receiveAndReleaseNormalizedFrames([
            PlaybackFakeMedia.decodedFrame(
                id: 2,
                generation: generation,
                pts: CMTime(value: 1, timescale: 25),
                interlaced: false
            ),
        ], in: harness)

        try await eventually { lastSubmissionOperation() == "resume" }
    }
}
