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

protocol PlaybackPipelineTestSupport: AnyObject {}

extension PlaybackPipelineTestSupport where Self: XCTestCase {
    func assertDecoderRestartMetadata(sourceFrameRate: MediaRational?) async throws {
        let harness = makeHarness(automaticallyCompleteDecoderSubmissions: false)
        let generation = try await configure(harness, tracks: PlaybackFakeMedia.tracks(
            videoFrameRate: sourceFrameRate))
        harness.audio.setReady(true)
        harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
            id: 1,
            generation: generation,
            pts: .zero,
            duration: CMTime(value: 8, timescale: 1)
        )))

        let oldFrames = try (0..<7).map { index in
            try PlaybackFakeMedia.decodedFrame(
                id: UInt64(10 + index),
                generation: generation,
                pts: CMTime(value: Int64(index), timescale: 25),
                interlaced: true,
                duration: CMTime(value: 1, timescale: 25),
                pictureStructure: .topField
            )
        }
        try receiveAndReleaseNormalizedFrames(oldFrames, in: harness)
        try await eventually {
            harness.events.snapshot().contains { event in
                if case let .mediaInformation(information, eventGeneration) = event {
                    return information?.isSourceProbe == false && eventGeneration == generation
                }
                return false
            }
        }
        let oldInformation = try XCTUnwrap(harness.events.snapshot().compactMap { event -> PlaybackMediaInformation? in
            if case let .mediaInformation(information, eventGeneration) = event,
               eventGeneration == generation {
                return information
            }
            return nil
        }.last)
        XCTAssertEqual(try XCTUnwrap(oldInformation.outputFrameRate), 50, accuracy: 0.001)
        XCTAssertEqual(oldInformation.sourceFrameRate, sourceFrameRate)
        XCTAssertFalse(oldInformation.isSourceProbe)
        XCTAssertTrue(harness.events.snapshot().contains { event in
            if case let .mediaInformation(value?, eventGeneration) = event {
                return eventGeneration == generation && value.isSourceProbe &&
                    value.sourceFrameRate == sourceFrameRate && value.outputFrameRate == nil
            }
            return false
        })
        let beforeRepeatedFormat = harness.events.snapshot().count
        harness.pipeline.receive(video: .format(try PlaybackFakeMedia.videoFormat(), MediaFormatFingerprint(bytes: Data([1]))))
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertFalse(harness.events.snapshot().dropFirst(beforeRepeatedFormat).contains { event in
            if case let .mediaInformation(value?, eventGeneration) = event {
                return eventGeneration == generation && value.isSourceProbe
            }
            return false
        }, "Repeated source facts cannot downgrade confirmed 25→50 output")

        harness.pipeline.receive(decoder: harness.submissionFailureEvent(
            .malfunction(kVTVideoDecoderMalfunctionErr),
            generation: generation
        ))
        try await eventually {
            (await harness.pipeline.debugSnapshot()).generation > generation
        }
        let restartedGeneration = await harness.pipeline.debugSnapshot().generation
        try await eventually {
            harness.events.snapshot().contains { event in
                if case let .mediaInformation(information, eventGeneration) = event {
                    return information == nil && eventGeneration == restartedGeneration
                }
                return false
            }
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 20,
            generation: restartedGeneration,
            randomAccess: true
        )))
        _ = await harness.pipeline.debugSnapshot()
        _ = await harness.pipeline.debugSnapshot()
        XCTAssertNotNil(harness.decoder.activeIdentity)

        let newFrames = try (0..<7).map { index in
            try PlaybackFakeMedia.decodedFrame(
                id: UInt64(20 + index),
                generation: restartedGeneration,
                pts: CMTime(value: Int64(index), timescale: 20),
                interlaced: true,
                duration: CMTime(value: 1, timescale: 20),
                pictureStructure: .topField
            )
        }
        try receiveAndReleaseNormalizedFrames(newFrames, in: harness)
        try await eventually {
            harness.events.snapshot().contains { event in
                if case let .mediaInformation(information, eventGeneration) = event {
                    return information?.isSourceProbe == false && eventGeneration == restartedGeneration
                }
                return false
            }
        }

        let events = harness.events.snapshot()
        let nilIndex = try XCTUnwrap(events.firstIndex { event in
            if case let .mediaInformation(information, eventGeneration) = event {
                return information == nil && eventGeneration == restartedGeneration
            }
            return false
        })
        let rebuiltIndex = try XCTUnwrap(events.firstIndex { event in
            if case let .mediaInformation(information, eventGeneration) = event {
                return information?.isSourceProbe == false && eventGeneration == restartedGeneration
            }
            return false
        })
        XCTAssertLessThan(nilIndex, rebuiltIndex)
        let rebuiltInformation: PlaybackMediaInformation
        if case let .mediaInformation(information?, _) = events[rebuiltIndex] {
            rebuiltInformation = information
        } else {
            XCTFail("expected rebuilt media information")
            return
        }
        XCTAssertEqual(try XCTUnwrap(rebuiltInformation.outputFrameRate), 50, accuracy: 0.001)
    }
    func openRealAudioSupplyTimeline(_ harness: PlaybackPipelineHarness) async throws -> MediaGeneration {
        harness.pipeline.start(url: makeRequest().streamURL)
        _ = await harness.pipeline.debugSnapshot()
        harness.demux.emit(.tracks(PlaybackFakeMedia.audioOnlyTracks()))
        _ = await harness.pipeline.debugSnapshot()
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(
                fingerprint: MediaFormatFingerprint(bytes: Data([0xAD]))
            )
        ))
        let generation = await harness.pipeline.debugSnapshot().generation
        let audio = try XCTUnwrap(harness.compressedAudio)
        let renderer = try XCTUnwrap(audio.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        harness.pipeline.setPlaybackRate(1)
        for frame in UInt64(0)..<UInt64(16) {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: frame + 1, generation: generation,
                pts: CMTime(value: Int64(frame) * 1_024, timescale: 48_000),
                duration: CMTime(value: 1_024, timescale: 48_000)
            )))
        }
        // 用串行执行器屏障处理起播的后续回调，不等待真实播放时间。
        for _ in 0..<3 { _ = await harness.pipeline.debugSnapshot() }
        XCTAssertEqual(harness.clock.snapshot().rate, 1)
        XCTAssertTrue(audio.pipeline.isReadyForPlayback)
        XCTAssertNotNil(audio.pipeline.acceptedCoverage)
        return generation
    }
    func feedRealAACSupply(
        _ harness: PlaybackPipelineHarness,
        generation: MediaGeneration,
        virtualTime: PipelineAudioDiagnosticsClock,
        firstFrame: UInt64,
        frameCount: UInt64,
        firstObservationTime: TimeInterval,
        lead: CMTime = CMTime(value: 8, timescale: 100),
        onEachFrame: () -> Void = {}
    ) async throws -> UInt64 {
        let audio = try XCTUnwrap(harness.compressedAudio)
        let packetDuration = CMTime(value: 1_024, timescale: 48_000)
        defer { onEachFrame() }
        for frame in firstFrame..<(firstFrame + frameCount) {
            onEachFrame()
            let end = CMTime(value: Int64(frame + 1) * 1_024, timescale: 48_000)
            let clockTime = CMTimeSubtract(end, lead)
            harness.clock.setTime(clockTime)
            audio.synchronizer.setCurrentTime(clockTime)
            virtualTime.set(firstObservationTime
                + Double(frame - firstFrame) * packetDuration.seconds)
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: frame + 1, generation: generation,
                pts: CMTimeSubtract(end, packetDuration), duration: packetDuration
            )))
            _ = await harness.pipeline.debugSnapshot()
        }
        return firstFrame + frameCount
    }

    static func seconds(of interval: DispatchTimeInterval) -> Double? {
        switch interval {
        case let .seconds(value): Double(value)
        case let .milliseconds(value): Double(value) / 1_000
        case let .microseconds(value): Double(value) / 1_000_000
        case let .nanoseconds(value): Double(value) / 1_000_000_000
        case .never: nil
        @unknown default: nil
        }
    }
    func configure(
        _ harness: PlaybackPipelineHarness,
        initialRandomAccessPTS: CMTime? = .zero,
        tracks: DemuxTrackSet = PlaybackFakeMedia.tracks()
    ) async throws -> MediaGeneration {
        harness.pipeline.start(url: makeRequest().streamURL)
        try await eventually { harness.demux.snapshot().startedURLs.count == 1 }
        harness.demux.emit(.tracks(tracks))
        try await eventually { (await harness.pipeline.debugSnapshot()).hasTracks }
        let fingerprint = MediaFormatFingerprint(bytes: Data([1]))
        harness.pipeline.receive(audio: .format(
            try PlaybackFakeMedia.audioConfiguration(fingerprint: fingerprint)
        ))
        harness.pipeline.receive(video: .format(
            try PlaybackFakeMedia.videoFormat(), fingerprint
        ))
        try await eventually { (await harness.pipeline.debugSnapshot()).generation.rawValue == 1 }
        let generation = await harness.pipeline.debugSnapshot().generation
        guard let initialRandomAccessPTS else { return generation }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 0,
            generation: generation,
            randomAccess: true,
            pts: initialRandomAccessPTS
        )))
        try await eventually {
            harness.decoder.snapshot().containsConfiguration(generation)
        }
        return generation
    }
    func openInitialSharedTimeline(
        _ harness: PlaybackPipelineHarness,
        generation: MediaGeneration
    ) async throws {
        harness.audio.setReady(true)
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
                pts: .zero,
                interlaced: false
            ),
        ], in: harness)
        try await eventually { harness.clock.snapshot().anchors.count == 1 }
    }
    func assertBooleanAttachment(
        _ key: CFString,
        on sampleBuffer: CMSampleBuffer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        var mode = kCMAttachmentMode_ShouldNotPropagate
        let value = try XCTUnwrap(
            CMGetAttachment(sampleBuffer, key: key, attachmentModeOut: &mode),
            file: file,
            line: line
        )
        XCTAssertTrue(CFEqual(value, kCFBooleanTrue), file: file, line: line)
        XCTAssertEqual(mode, kCMAttachmentMode_ShouldPropagate, file: file, line: line)
    }
    func receiveAndReleaseNormalizedFrames(
        _ frames: [DecodedVideoFrame],
        in harness: PlaybackPipelineHarness
    ) throws {
        guard let last = frames.last else { return }
        for frame in frames {
            harness.pipeline.receive(decoder: harness.frameEvent(frame))
        }
        for offset in 1...2 {
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: last.accessUnitID &+ UInt64(offset),
                generation: last.generation,
                pts: CMTimeAdd(
                    last.presentationTimeStamp,
                    CMTimeMultiply(last.duration, multiplier: Int32(offset))
                ),
                interlaced: last.parserMetadata.isInterlaced ?? false
            )))
        }
    }
    func assertSameTimelineRestartCannotRewind(
        _ harness: PlaybackPipelineHarness,
        generation: MediaGeneration,
        recoveryFloor: CMTime,
        baselineAnchorCount: Int
    ) async throws {
        let packetDuration = CMTime(value: 1, timescale: 40)
        let staleStart = CMTimeSubtract(
            recoveryFloor,
            CMTime(value: 1, timescale: 2)
        )
        for index in 0..<40 {
            harness.pipeline.receive(audio: .frame(PlaybackFakeMedia.audioFrame(
                id: UInt64(20_000 + index),
                generation: generation,
                pts: CMTimeAdd(
                    staleStart,
                    CMTimeMultiply(packetDuration, multiplier: Int32(index))
                ),
                duration: packetDuration
            )))
        }
        harness.pipeline.receive(video: .accessUnit(try PlaybackFakeMedia.accessUnit(
            id: 30_000,
            generation: generation,
            randomAccess: true,
            pts: staleStart
        )))
        try await eventually {
            harness.decoder.snapshot().containsConfiguration(generation)
        }

        for index in 0..<8 {
            harness.pipeline.receive(decoder: harness.frameEvent(try PlaybackFakeMedia.decodedFrame(
                id: UInt64(30_000 + index),
                generation: generation,
                pts: CMTimeAdd(
                    staleStart,
                    CMTime(value: Int64(index), timescale: 25)
                ),
                interlaced: false
            )))
        }
        _ = await harness.pipeline.debugSnapshot()

        XCTAssertEqual(harness.clock.snapshot().anchors.count, baselineAnchorCount)
        XCTAssertTrue(harness.renderer.snapshot().frames.isEmpty)

        try receiveAndReleaseNormalizedFrames(try (0..<3).map { index in
            try PlaybackFakeMedia.decodedFrame(
                id: UInt64(31_000 + index),
                generation: generation,
                pts: CMTimeAdd(
                    recoveryFloor,
                    CMTime(value: Int64(index), timescale: 25)
                ),
                interlaced: false
            )
        }, in: harness)
        try await eventually {
            harness.clock.snapshot().anchors.count == baselineAnchorCount + 1
        }

        let recoveredAnchor = try XCTUnwrap(harness.clock.snapshot().anchors.last?.0)
        XCTAssertGreaterThanOrEqual(CMTimeCompare(recoveredAnchor, recoveryFloor), 0)
        XCTAssertTrue(harness.renderer.snapshot().frames.allSatisfy { frame in
            CMTimeCompare(frame.presentationTimeStamp, recoveryFloor) >= 0
        })
    }
    func makeHarness(
        requiredVideoFrames: Int = 1,
        tuning: PlaybackTuning = .default,
        classifierConfiguration: ScanClassifierConfiguration = ScanClassifierConfiguration(
            progressiveConfirmationFrames: 1,
            exitInterlacedConfirmationFrames: 1
        ),
        scanProbe: (any LumaScanProbing)? = nil,
        playbackAssemblerBuilder: (any PlaybackAssemblerBuilding)? = nil,
        metrics: PlaybackMetrics? = nil,
        audioDiagnostics: AudioRenderDiagnostics? = nil,
        mutableAudioDiagnostics: MutablePipelineAudioDiagnostics? = nil,
        eventForwarder: PipelineEventForwarder? = nil,
        useRealCompressedAudio: Bool = false,
        routeMonitor: (any AudioRouteMonitoring)? = nil,
        audioDiagnosticsNow: AudioRenderPipeline.DiagnosticsNow? = nil,
        audioSupplyHoldScheduler: PlaybackPipeline.VideoDecodeStallScheduler? = nil,
        automaticallyCompleteDecoderTransitions: Bool = true,
        automaticallyCompleteDecoderSubmissions: Bool = true,
        decoderTransitionEventsInline: Bool = false,
        videoDecodeStallTimeout: DispatchTimeInterval = .seconds(1),
        videoDecodeStallScheduler: PlaybackPipeline.VideoDecodeStallScheduler? = nil,
        pendingTrackAudioRetentionLimits: CompressedAudioRetentionLimits =
            CompressedAudioRetentionPolicy.pending,
        audioContinuityRetentionLimits: CompressedAudioRetentionLimits =
            CompressedAudioRetentionPolicy.continuity,
        clockOverride: RenderSynchronizerClock? = nil
    ) -> PlaybackPipelineHarness {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.pipeline")
        let demux = FakePipelineDemuxer()
        let assemblers = FakePlaybackAssemblerBuilder()
        let decoder = FakeVideoDecoder()
        let processor = FakePipelineVideoProcessor(requiredInputFrameCount: requiredVideoFrames)
        let yadifProcessor = FakePipelineYADIFProcessor()
        let renderer = FakePipelineVideoRenderer()
        let audio = FakePipelineAudio()
        let clock = FakePipelineClock()
        let display = FakePlaybackDisplay()
        let events = LockedPipelineEvents()
        let audioRelay = useRealCompressedAudio ? PipelineAudioRelay() : nil
        let compressedAudio: CompressedAudioPipelineHarness?
        let pipelineAudio: any AudioRenderPipelineProtocol
        if let audioRelay {
            let synchronizer = FakeAudioSynchronizer()
            let renderers = FakeAudioRendererFactory()
            let realAudioRouteMonitor = routeMonitor ?? FakeAudioRouteMonitor()
            let realAudio = AudioRenderPipeline(
                synchronizer: synchronizer,
                executor: executor,
                failureSink: { error, generation in
                    audioRelay.receive(failure: error, generation: generation)
                },
                rendererFactory: renderers,
                decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
                routeMonitor: realAudioRouteMonitor,
                decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
                pcmOutputValidator: FakeAudioFormatSupportChecker(),
                diagnosticsNow: audioDiagnosticsNow
                    ?? { ProcessInfo.processInfo.systemUptime },
                clockMode: .externallyManaged,
                readinessSink: { change, generation in
                    audioRelay.receive(readiness: change, generation: generation)
                }
            )
            compressedAudio = CompressedAudioPipelineHarness(
                pipeline: realAudio,
                synchronizer: synchronizer,
                renderers: renderers
            )
            pipelineAudio = realAudio
        } else {
            compressedAudio = nil
            if let mutableAudioDiagnostics {
                pipelineAudio = DiagnosticsPipelineAudio(
                    base: audio,
                    diagnosticsProvider: { mutableAudioDiagnostics.snapshot }
                )
            } else {
                pipelineAudio = audioDiagnostics.map {
                    DiagnosticsPipelineAudio(base: audio, diagnostics: $0)
                } ?? audio
            }
        }
        let pipeline = PlaybackPipeline(
            executor: executor,
            demuxer: demux,
            assemblerBuilder: playbackAssemblerBuilder ?? assemblers,
            decoder: decoder,
            processor: processor,
            yadifProcessor: yadifProcessor,
            scanProbe: scanProbe,
            classifierConfiguration: classifierConfiguration,
            tuning: tuning,
            videoDecodeStallTimeout: videoDecodeStallTimeout,
            videoDecodeStallScheduler: videoDecodeStallScheduler,
            rawReadinessRequirementOverride: requiredVideoFrames,
            pendingTrackAudioRetentionLimits: pendingTrackAudioRetentionLimits,
            audioContinuityRetentionLimits: audioContinuityRetentionLimits,
            renderer: renderer,
            audio: pipelineAudio,
            clock: clockOverride ?? clock,
            display: display,
            eventSink: { event in
                events.append(event)
                eventForwarder?.send(event)
            },
            metrics: metrics,
            audioSupplyHoldScheduler: audioSupplyHoldScheduler
        )
        audioRelay?.install(pipeline)
        decoder.setTransitionEventSink(
            automaticallyCompletes: automaticallyCompleteDecoderTransitions
        ) { [weak pipeline] event in
            if decoderTransitionEventsInline {
                pipeline?.receive(decoder: event)
            } else {
                executor.submit { [weak pipeline] in
                    pipeline?.receive(decoder: event)
                }
            }
        }
        if automaticallyCompleteDecoderSubmissions {
            decoder.setSubmissionCompletionSink {
                [weak pipeline] accessUnitID, identity, disposition in
                // Production decoders publish completions asynchronously. Queue
                // the fake completion too so it cannot re-enter a FIFO drain
                // while that drain is still mutating the pending array.
                executor.submit { [weak pipeline] in
                    pipeline?.receive(decoder: .submissionCompleted(
                        accessUnitID: accessUnitID,
                        identity: identity,
                        disposition: disposition
                    ))
                }
            }
        }
        return PlaybackPipelineHarness(
            executor: executor,
            pipeline: pipeline,
            demux: demux,
            decoder: decoder,
            processor: processor,
            yadif: yadifProcessor,
            renderer: renderer,
            audio: audio,
            assemblers: assemblers,
            clock: clock,
            display: display,
            events: events,
            compressedAudio: compressedAudio
        )
    }
    func makeRequest(title: String = "Channel") -> PlaybackRequest {
        PlaybackRequest(
            sourceProfileID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            channelID: title,
            streamURL: URL(string: "https://example.test/live.ts")!,
            title: title
        )
    }
    func makePendingAudioFrame(
        id: UInt64,
        payloadBytes: Int,
        pts: CMTime,
        duration: CMTime = CMTime(value: 1, timescale: 1),
        generation: MediaGeneration = MediaGeneration(rawValue: 0)
    ) -> CompressedAudioFrame {
        CompressedAudioFrame(
            id: id,
            payload: Data(repeating: UInt8(truncatingIfNeeded: id), count: payloadBytes),
            codec: .aac,
            generation: generation,
            presentationTimeStamp: pts,
            duration: duration,
            frameSampleCount: 1_024
        )
    }
    func eventually(
        timeout: Duration = .seconds(2),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition was not satisfied before timeout", file: file, line: line)
    }

    func drainPipeline(_ harness: PlaybackPipelineHarness) async {
        _ = await harness.pipeline.debugSnapshot()
        _ = await harness.pipeline.debugSnapshot()
    }

    func drainPipelineAfterScheduledPollTick(
        _ harness: PlaybackPipelineHarness,
        delay: DispatchTimeInterval = .milliseconds(30)
    ) async {
        await withCheckedContinuation { continuation in
            harness.executor.submit(after: delay) {
                continuation.resume()
            }
        }
        await drainPipeline(harness)
    }

    func drainControllerEvents(
        via pipeline: FakeControllerPipeline,
        on controller: PlaybackController,
        sentinelWidth: Int32
    ) async throws {
        let stream = await controller.playbackMediaInformation()
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        let sentinel = PlaybackMediaInformation(
            width: sentinelWidth,
            height: 1_080,
            scanMode: .progressive,
            sourceFrameRate: nil,
            outputFrameRate: nil,
            isSmoothMotionEnhanced: false
        )
        pipeline.emit(.mediaInformation(sentinel, generation: nil))
        let received = await iterator.next()
        XCTAssertEqual(received, sentinel)
    }
}

final class DiagnosticsPipelineAudio: AudioRenderPipelineProtocol, @unchecked Sendable {
    private let base: FakePipelineAudio
    private let diagnosticsProvider: @Sendable () -> AudioRenderDiagnostics

    init(base: FakePipelineAudio, diagnostics: AudioRenderDiagnostics) {
        self.base = base
        diagnosticsProvider = { diagnostics }
    }

    init(
        base: FakePipelineAudio,
        diagnosticsProvider: @escaping @Sendable () -> AudioRenderDiagnostics
    ) {
        self.base = base
        self.diagnosticsProvider = diagnosticsProvider
    }

    var diagnostics: AudioRenderDiagnostics { diagnosticsProvider() }
    var isReadyForPlayback: Bool { base.isReadyForPlayback }
    var isOutputRouteReadyForSharedAnchor: Bool {
        base.isOutputRouteReadyForSharedAnchor
    }
    var route: AudioRoute { base.route }
    var currentRouteSnapshot: AudioOutputRouteSnapshot? {
        base.currentRouteSnapshot
    }
    var recoveryCount: UInt64 { base.recoveryCount }

    func configure(
        _ configuration: CompressedAudioRenderConfiguration,
        generation: MediaGeneration
    ) throws {
        try base.configure(configuration, generation: generation)
    }

    func enqueue(_ sample: CompressedAudioSample) throws {
        try base.enqueue(sample)
    }

    func activateContinuityIsland(
        _ islandID: AudioContinuityIslandID,
        generation: MediaGeneration
    ) {
        base.activateContinuityIsland(islandID, generation: generation)
    }

    func updateRecoveryFloor(_ floor: CMTime?) {
        base.updateRecoveryFloor(floor)
    }

    func prepareAnchor(
        at commonPTS: CMTime,
        in islandID: AudioContinuityIslandID
    ) throws {
        try base.prepareAnchor(at: commonPTS, in: islandID)
    }

    func recoverFromAudioSessionReset() {
        base.recoverFromAudioSessionReset()
    }

    func setSharedTimelineOpened(_ opened: Bool) {
        base.setSharedTimelineOpened(opened)
    }

    func flush(to generation: MediaGeneration) {
        base.flush(to: generation)
    }

    func stop() {
        base.stop()
    }

    func stopAwaitingRendererRemoval() async {
        await base.stopAwaitingRendererRemoval()
    }
}

final class MutablePipelineAudioDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AudioRenderDiagnostics

    init(_ value: AudioRenderDiagnostics) {
        self.value = value
    }

    var snapshot: AudioRenderDiagnostics { lock.withLock { value } }

    func set(_ value: AudioRenderDiagnostics) {
        lock.withLock { self.value = value }
    }
}

final class PipelineEventForwarder: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (@Sendable (PlaybackPipelineEvent) -> Void)?

    func install(_ sink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) {
        lock.withLock { self.sink = sink }
    }

    func send(_ event: PlaybackPipelineEvent) {
        let installedSink: (@Sendable (PlaybackPipelineEvent) -> Void)? = lock.withLock {
            self.sink
        }
        installedSink?(event)
    }
}

final class InstalledPlaybackPipelineFactory: PlaybackPipelineFactory,
    @unchecked Sendable {
    private let pipeline: any PlaybackPipelineProtocol
    private let eventForwarder: PipelineEventForwarder

    init(
        pipeline: any PlaybackPipelineProtocol,
        eventForwarder: PipelineEventForwarder
    ) {
        self.pipeline = pipeline
        self.eventForwarder = eventForwarder
    }

    func makePipeline(
        tuning _: PlaybackTuning,
        channelID _: String,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void
    ) async throws -> any PlaybackPipelineProtocol {
        eventForwarder.install(eventSink)
        return pipeline
    }
}

struct PlaybackPipelineHarness: @unchecked Sendable {
    let executor: PlaybackSerialExecutor
    let pipeline: PlaybackPipeline
    let demux: FakePipelineDemuxer
    let decoder: FakeVideoDecoder
    let processor: FakePipelineVideoProcessor
    let yadif: FakePipelineYADIFProcessor
    let renderer: FakePipelineVideoRenderer
    let audio: FakePipelineAudio
    let assemblers: FakePlaybackAssemblerBuilder
    let clock: FakePipelineClock
    let display: FakePlaybackDisplay
    let events: LockedPipelineEvents
    let compressedAudio: CompressedAudioPipelineHarness?

    func frameEvent(_ frame: DecodedVideoFrame) -> VideoDecoderEvent {
        .frame(frame, identity: decoderIdentity(for: frame.generation))
    }

    func submissionCompletedEvent(
        accessUnitID: UInt64,
        generation: MediaGeneration
    ) -> VideoDecoderEvent {
        .submissionCompleted(
            accessUnitID: accessUnitID,
            identity: decoderIdentity(for: generation),
            disposition: .cancelled
        )
    }

    func submissionCompletedEvent(
        accessUnitID: UInt64,
        identity: VideoDecoderEventIdentity,
        disposition: VideoDecoderSubmissionDisposition
    ) -> VideoDecoderEvent {
        .submissionCompleted(
            accessUnitID: accessUnitID,
            identity: identity,
            disposition: disposition
        )
    }

    func submissionFailureEvent(
        _ failure: VideoDecoderFailure,
        accessUnitID: UInt64 = 0,
        generation: MediaGeneration
    ) -> VideoDecoderEvent {
        .submissionFailure(
            accessUnitID: accessUnitID,
            failure: failure,
            identity: decoderIdentity(for: generation)
        )
    }

    func submissionFailureEvent(
        accessUnitID: UInt64,
        failure: VideoDecoderFailure,
        identity: VideoDecoderEventIdentity
    ) -> VideoDecoderEvent {
        .submissionFailure(
            accessUnitID: accessUnitID,
            failure: failure,
            identity: identity
        )
    }

    private func decoderIdentity(
        for generation: MediaGeneration
    ) -> VideoDecoderEventIdentity {
        guard let identity = decoder.identity(for: generation) else {
            preconditionFailure("missing configured decoder identity for generation")
        }
        return identity
    }
}

final class ManualPipelineDelayScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var operations: [@Sendable () -> Void] = []
    private var requestedDelays: [DispatchTimeInterval] = []

    func schedule(
        after delay: DispatchTimeInterval,
        _ operation: @escaping @Sendable () -> Void
    ) {
        lock.withLock {
            requestedDelays.append(delay)
            operations.append(operation)
        }
    }

    var pendingCount: Int { lock.withLock { operations.count } }
    var delays: [DispatchTimeInterval] { lock.withLock { requestedDelays } }

    func fireNext() -> Bool {
        let operation = lock.withLock { () -> (@Sendable () -> Void)? in
            guard !operations.isEmpty else { return nil }
            return operations.removeFirst()
        }
        guard let operation else { return false }
        operation()
        return true
    }
}

struct CompressedAudioPipelineHarness: @unchecked Sendable {
    let pipeline: AudioRenderPipeline
    let synchronizer: FakeAudioSynchronizer
    let renderers: FakeAudioRendererFactory
}

extension Array where Element == FakeVideoDecoder.Operation {
    var configurationGenerations: [MediaGeneration] {
        compactMap { operation in
            guard case let .transitionConfigure(_, generation) = operation else {
                return nil
            }
            return generation
        }
    }

    func containsConfiguration(_ generation: MediaGeneration) -> Bool {
        contains { operation in
            guard case let .transitionConfigure(_, configuredGeneration) = operation else {
                return false
            }
            return configuredGeneration == generation
        }
    }
}

final class DeferredInitialAudioRouteMonitor: AudioRouteMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (AudioOutputRouteSnapshot) -> Void)?

    func start(_ handler: @escaping @Sendable (AudioOutputRouteSnapshot) -> Void) {
        lock.withLock { self.handler = handler }
    }

    func stop() {
        lock.withLock { handler = nil }
    }

    func resample(reason _: AudioRouteChangeReason) {}

    func deliverInitial(
        category: AudioOutputRouteCategory,
        outputLatency: TimeInterval,
        ioBufferDuration: TimeInterval
    ) {
        deliver(AudioOutputRouteSnapshot(
            category: category,
            reason: .initial,
            revision: 0,
            outputLatency: outputLatency,
            ioBufferDuration: ioBufferDuration
        ))
    }

    func deliver(_ snapshot: AudioOutputRouteSnapshot) {
        let handler = lock.withLock { self.handler }
        handler?(snapshot)
    }
}

final class PipelineAudioRelay: @unchecked Sendable {
    private let lock = NSLock()
    private weak var target: PlaybackPipeline?

    func install(_ target: PlaybackPipeline) {
        lock.withLock { self.target = target }
    }

    func receive(readiness: AudioRenderReadinessChange, generation: MediaGeneration) {
        lock.withLock { target }?.receive(audioReadiness: readiness, generation: generation)
    }

    func receive(failure: PlaybackCoreError, generation: MediaGeneration) {
        lock.withLock { target }?.receive(failure: failure, generation: generation)
    }
}

final class PipelineAudioDiagnosticsClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval

    init(value: TimeInterval) {
        self.value = value
    }

    func set(_ value: TimeInterval) {
        lock.withLock { self.value = value }
    }

    func now() -> TimeInterval {
        lock.withLock { value }
    }
}

final class LockedPipelineEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PlaybackPipelineEvent] = []
    func append(_ event: PlaybackPipelineEvent) { lock.withLock { events.append(event) } }
    func snapshot() -> [PlaybackPipelineEvent] { lock.withLock { events } }
}

final class PipelineLockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func set() { lock.withLock { stored = true } }
}

actor PresentationReplacementCapture {
    private(set) var value: PlaybackPresentationReplacement?

    func store(_ value: PlaybackPresentationReplacement?) {
        self.value = value
    }
}

struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        return state
    }
}

final class InconclusivePipelineScanProbe: LumaScanProbing, @unchecked Sendable {
    @discardableResult
    func submit(
        current _: CVPixelBuffer,
        previous _: CVPixelBuffer,
        generation _: MediaGeneration,
        completion: @escaping @Sendable (
            Result<ContentProbeSample, LumaScanProbeFailure>
        ) -> Void
    ) -> Bool {
        completion(.success(ContentProbeSample(
            combRatio: 0.04,
            motionRatio: 0,
            sampleCount: 2_304
        )))
        return true
    }

    func stop(generation _: MediaGeneration) {}
}
