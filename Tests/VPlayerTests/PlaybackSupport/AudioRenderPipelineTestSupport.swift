// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

protocol AudioRenderPipelineTestSupport: AnyObject, Sendable {}

extension AudioRenderPipelineTestSupport where Self: XCTestCase {
    func eventuallyAsync(
        _ stage: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("native adapter/pipeline did not settle: \(stage)", file: file, line: line)
    }
    func makePCMRecoveryHarness() throws -> AudioHarness {
        let harness = try makeHarness(configure: false)
        harness.support.compressedSupported = false
        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                self.makeRenderConfiguration(codec: .aac, extradata: Data([0x11, 0x90]), fingerprint: self.fingerprint(1)),
                generation: MediaGeneration(rawValue: 1))
            harness.pipeline.activateContinuityIsland(AudioContinuityIslandID(rawValue: 1), generation: MediaGeneration(rawValue: 1))
        }
        return harness
    }
    func makeHarness(
        codec: VPlayerPlayback.AudioCodec = .aac,
        configure: Bool = true,
        canObserveConsumption: Bool = true,
        initialRouteCategory: AudioOutputRouteCategory = .other,
        fingerprint: MediaFormatFingerprint = MediaFormatFingerprint(bytes: Data([1])),
        replayRetentionLimits: CompressedAudioRetentionLimits =
            CompressedAudioRetentionPolicy.replay,
        replayHardCount: Int = CompressedAudioRetentionPolicy.replayHardCount,
        progressDeadlineTicketStart: UInt64? = nil,
        clockMode: AudioClockMode = .standalone
    ) throws -> AudioHarness {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        renderers.canObserveConsumption = canObserveConsumption
        let decoderFactory = FakePCMAudioDecoderFactory { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
        }
        let routeMonitor = FakeAudioRouteMonitor(initialCategory: initialRouteCategory)
        let recoveryScheduler = ManualAudioRecoveryScheduler()
        let diagnosticsClock = ManualAudioDiagnosticsClock()
        let support = FakeAudioFormatSupportChecker()
        let failures = LockedAudioFailures(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { error, generation in failures.append(error, generation: generation) },
            rendererFactory: renderers,
            decoderFactory: decoderFactory,
            routeMonitor: routeMonitor,
            decodeCapabilityChecker: support,
            pcmOutputValidator: support,
            recoveryScheduler: recoveryScheduler.schedule,
            diagnosticsNow: diagnosticsClock.now,
            clockMode: clockMode,
            replayRetentionLimits: replayRetentionLimits,
            replayHardCount: replayHardCount,
            testingProgressDeadlineTicketStart: progressDeadlineTicketStart
        )
        if configure {
            try perform(on: executor) {
                try pipeline.configure(
                    format: try self.makeFormat(codec: codec),
                    codec: codec,
                    generation: MediaGeneration(rawValue: 1),
                    fingerprint: fingerprint
                )
                pipeline.activateContinuityIsland(
                    AudioContinuityIslandID(rawValue: 1),
                    generation: MediaGeneration(rawValue: 1)
                )
            }
        }
        return AudioHarness(
            executor: executor, synchronizer: synchronizer, renderers: renderers,
            decoderFactory: decoderFactory, routeMonitor: routeMonitor,
            support: support, failures: failures, recoveryScheduler: recoveryScheduler,
            diagnosticsClock: diagnosticsClock,
            pipeline: pipeline
        )
    }
    func makeCapabilityHarness(
        initialRouteCategory: AudioOutputRouteCategory = .other
    ) -> CapabilityAudioHarness {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.capability")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let decoderFactory = FakePCMAudioDecoderFactory { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
        }
        let decodeCapability = FakeCoreAudioDecodeCapabilityChecker()
        let pcmValidator = FakePCMOutputFormatValidator()
        let failures = LockedAudioFailures(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { error, generation in failures.append(error, generation: generation) },
            rendererFactory: renderers,
            decoderFactory: decoderFactory,
            routeMonitor: FakeAudioRouteMonitor(initialCategory: initialRouteCategory),
            decodeCapabilityChecker: decodeCapability,
            pcmOutputValidator: pcmValidator,
            recoveryScheduler: ManualAudioRecoveryScheduler().schedule
        )
        return CapabilityAudioHarness(
            executor: executor,
            synchronizer: synchronizer,
            renderers: renderers,
            decoderFactory: decoderFactory,
            decodeCapability: decodeCapability,
            pcmValidator: pcmValidator,
            failures: failures,
            pipeline: pipeline
        )
    }
    func makeResetAttachmentHarness() throws -> ResetAttachmentAudioHarness {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.reset-attachment")
        let synchronizer = FakeAudioSynchronizer()
        let rendererFactory = ResetAttachmentAudioRendererFactory()
        let decoderFactory = FakePCMAudioDecoderFactory { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
        }
        let recoveryScheduler = ManualAudioRecoveryScheduler()
        let failures = LockedAudioFailures(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { error, generation in failures.append(error, generation: generation) },
            rendererFactory: rendererFactory,
            decoderFactory: decoderFactory,
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            recoveryScheduler: recoveryScheduler.schedule
        )
        try perform(on: executor) {
            try pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                fingerprint: self.fingerprint(1)
            )
            pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
        }
        return ResetAttachmentAudioHarness(
            executor: executor,
            synchronizer: synchronizer,
            renderer: try XCTUnwrap(rendererFactory.snapshot.first),
            renderers: rendererFactory,
            failures: failures,
            recoveryScheduler: recoveryScheduler,
            pipeline: pipeline
        )
    }
    func beginFallbackAfterCompressedRetry(
        initialRenderer: FakeAudioRenderer,
        renderers: FakeAudioRendererFactory,
        synchronizer: FakeAudioSynchronizer,
        executor: PlaybackSerialExecutor,
        reason: String
    ) throws -> (retryRenderer: FakeAudioRenderer, removalIndex: Int) {
        initialRenderer.emit(.failed("\(reason):retry"))
        drain(executor)
        let retryRemovalIndex = synchronizer.removalCount - 1
        synchronizer.completeRemoval(index: retryRemovalIndex, didRemove: true)
        drain(executor)
        let retryRenderer = try XCTUnwrap(renderers.snapshot.last)
        retryRenderer.emit(.failed("\(reason):fallback"))
        drain(executor)
        return (retryRenderer, synchronizer.removalCount - 1)
    }
    func beginFallbackAfterCompressedRetry(
        initialRenderer: FakeAudioRenderer,
        in harness: AudioHarness,
        reason: String
    ) throws -> (retryRenderer: FakeAudioRenderer, removalIndex: Int) {
        try beginFallbackAfterCompressedRetry(
            initialRenderer: initialRenderer,
            renderers: harness.renderers,
            synchronizer: harness.synchronizer,
            executor: harness.executor,
            reason: reason
        )
    }
    func fingerprint(_ value: UInt8) -> MediaFormatFingerprint {
        MediaFormatFingerprint(bytes: Data([value]))
    }
    func makeFormat(codec: VPlayerPlayback.AudioCodec) throws -> CMAudioFormatDescription {
        return try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: profileID(for: codec),
            codec: codec,
            formatID: formatID(for: codec),
            sampleRate: 48_000,
            channelCount: 2,
            framesPerPacket: framesPerPacket(for: codec),
            layout: .bitmap(AudioChannelBitmap(rawValue: 3)),
            magicCookie: codec == .aac ? Data([0x11, 0x90]) : nil
        )).description
    }
    func makeRenderConfiguration(
        codec: VPlayerPlayback.AudioCodec,
        extradata: Data,
        fingerprint: MediaFormatFingerprint
    ) throws -> CompressedAudioRenderConfiguration {
        CompressedAudioRenderConfiguration(
            formatDescription: try makeFormat(codec: codec),
            codec: codec,
            decoderExtradata: extradata,
            fingerprint: fingerprint
        )
    }
    func makeSample(
        id: UInt64,
        codec: VPlayerPlayback.AudioCodec = .aac,
        pts: CMTime = CMTime(value: 1, timescale: 10),
        duration: CMTime = CMTime(value: 1, timescale: 10),
        generation: MediaGeneration = MediaGeneration(rawValue: 1),
        continuityIslandID: AudioContinuityIslandID = AudioContinuityIslandID(rawValue: 1),
        payloadBytes: Int = 2
    ) throws -> CompressedAudioSample {
        let format = try makeFormat(codec: codec)
        let frame = CompressedAudioFrame(
            id: id,
            payload: Data(
                repeating: UInt8(truncatingIfNeeded: id),
                count: payloadBytes
            ),
            codec: codec,
            generation: generation,
            presentationTimeStamp: pts,
            duration: duration,
            frameSampleCount: Int32(framesPerPacket(for: codec) == 0
                ? 1_536
                : framesPerPacket(for: codec))
        )
        let buffer = try SampleBufferBuilder.makeAudio(
            frame: AdmittedAudioFrame(
                frame: frame,
                normalizedPresentationTimeStamp: pts,
                effectiveCoverageStartPTS: pts,
                duration: duration,
                continuityIslandID: continuityIslandID,
                startsNewIsland: false,
                gapBefore: nil,
                resetDecoderBeforeDecoding: false,
                fillDiscontinuitiesWithSilence: false
            ),
            formatDescription: format,
            forceResetDecoderBeforeDecoding: false
        )
        return CompressedAudioSample(
            id: id, sampleBuffer: buffer, codec: codec,
            generation: generation,
            presentationTimeStamp: pts, duration: duration,
            continuityIslandID: continuityIslandID
        )
    }
    func makePCMBuffer(
        pts: CMTime,
        frameCount: Int = 2,
        sampleRate: Int32 = 48_000
    ) throws -> CMSampleBuffer {
        let samples = [Float](repeating: 0, count: frameCount * 2)
        let bytes = samples.withUnsafeBytes { Data($0) }
        return try PCMSampleBufferBuilder.make(
            bytes: bytes,
            frameCount: frameCount,
            sampleRate: sampleRate,
            channels: 2,
            channelOrder: .native,
            channelLayoutMask: 3,
            presentationTimeStamp: pts
        )
    }
    func copiedData(_ sampleBuffer: CMSampleBuffer) throws -> Data {
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sampleBuffer))
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { destination in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: destination.baseAddress!)
        }
        XCTAssertEqual(status, kCMBlockBufferNoErr)
        return data
    }
    func copiedLayout(_ format: CMAudioFormatDescription) throws -> AudioToolbox.AudioChannelLayout {
        var size = 0
        let pointer = try XCTUnwrap(CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size))
        XCTAssertGreaterThanOrEqual(size, MemoryLayout<AudioToolbox.AudioChannelLayout>.size)
        return pointer.pointee
    }
    func perform(
        on executor: PlaybackSerialExecutor,
        _ operation: @escaping @Sendable () throws -> Void
    ) throws {
        let result = LockedAudioCallResult()
        let completed = expectation(description: "audio executor call")
        executor.submit {
            do { try operation(); result.store(nil) } catch { result.store(error) }
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        if let error = result.error { throw error }
    }
    func performWithoutThrow(
        on executor: PlaybackSerialExecutor,
        _ operation: @escaping @Sendable () -> Void
    ) {
        let completed = expectation(description: "audio executor call")
        executor.submit { operation(); completed.fulfill() }
        wait(for: [completed], timeout: 5)
    }
    func drain(_ executor: PlaybackSerialExecutor) {
        let completed = expectation(description: "audio executor fully drained")
        executor.submit {
            executor.submit { completed.fulfill() }
        }
        wait(for: [completed], timeout: 5)
    }
    func eventually(
        timeout: Duration = .seconds(2),
        _ condition: @escaping () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition was not satisfied before timeout")
    }
    func assertCoreError(
        _ expected: PlaybackCoreError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do { try body(); XCTFail("expected \(expected)", file: file, line: line) }
        catch let error as PlaybackCoreError { XCTAssertEqual(error, expected, file: file, line: line) }
        catch { XCTFail("unexpected \(error)", file: file, line: line) }
    }

    func formatID(for codec: VPlayerPlayback.AudioCodec) -> AudioFormatID {
        switch codec {
        case .aac: kAudioFormatMPEG4AAC
        case .ac3: kAudioFormatAC3
        case .eac3: kAudioFormatEnhancedAC3
        case .mp2: kAudioFormatMPEGLayer2
        case .mp1: kAudioFormatMPEGLayer1
        case .mp3: kAudioFormatMPEGLayer3
        }
    }

    func profileID(for codec: VPlayerPlayback.AudioCodec) -> AudioCodecProfileID {
        switch codec {
        case .aac: .aacLC
        case .ac3: .ac3
        case .eac3: .eac3
        case .mp1: .mpegLayer1
        case .mp2: .mpegLayer2
        case .mp3: .mpegLayer3
        }
    }

    func framesPerPacket(for codec: VPlayerPlayback.AudioCodec) -> UInt32 {
        switch codec {
        case .aac: 1_024
        case .ac3: 1_536
        case .eac3: 0
        case .mp1: 384
        case .mp2: 1_152
        case .mp3: 0
        }
    }
}

struct ResetAttachmentAudioHarness {
    let executor: PlaybackSerialExecutor
    let synchronizer: FakeAudioSynchronizer
    let renderer: ResetAttachmentAudioRenderer
    let renderers: ResetAttachmentAudioRendererFactory
    let failures: LockedAudioFailures
    let recoveryScheduler: ManualAudioRecoveryScheduler
    let pipeline: AudioRenderPipeline
}

final class ResetAttachmentAudioRendererFactory:
    AudioRendererFactory,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var nextIdentity: UInt64 = 1
    private var renderers: [ResetAttachmentAudioRenderer] = []

    func makeRenderer(mediaKind: AudioRendererMediaKind) throws -> any AudioRenderer {
        lock.withLock {
            let renderer = ResetAttachmentAudioRenderer(
                identity: AudioRendererIdentity(rawValue: nextIdentity),
                mediaKind: mediaKind
            )
            nextIdentity += 1
            renderers.append(renderer)
            return renderer
        }
    }

    var snapshot: [ResetAttachmentAudioRenderer] {
        lock.withLock { renderers }
    }
}

final class ResetAttachmentAudioRenderer: AudioRenderer, @unchecked Sendable {
    let identity: AudioRendererIdentity
    let mediaKind: AudioRendererMediaKind

    private let lock = NSLock()
    private var ready = true
    private var sufficient = false
    private var enqueueResults: [AudioRendererEnqueueResult] = []
    private var attemptedResetDecoder: [Bool] = []
    private var acceptedResetDecoder: [Bool] = []
    private var readyHandler: (@Sendable () -> Void)?
    private var eventHandler: (@Sendable (AudioRendererEvent) -> Void)?
    private var requestCount = 0
    private var stopRequestCount = 0

    init(identity: AudioRendererIdentity, mediaKind: AudioRendererMediaKind) {
        self.identity = identity
        self.mediaKind = mediaKind
    }

    var isReadyForMoreMediaData: Bool { lock.withLock { ready } }

    var hasSufficientMediaDataForReliablePlaybackStart: Bool {
        lock.withLock { sufficient }
    }

    func configureEnqueueResults(_ results: [AudioRendererEnqueueResult]) {
        lock.withLock { enqueueResults = results }
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer,
        completion: @escaping @Sendable (Result<AudioRendererEnqueueResult, any Error>) -> Void) {
        completion(Result { try enqueue(sampleBuffer) })
    }
    func cancelPendingEnqueue() {}
    func finishedEnqueuing() {}

    func enqueue(_ sampleBuffer: CMSampleBuffer) throws -> AudioRendererEnqueueResult {
        let resetDecoder = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
            attachmentModeOut: nil
        ).map { CFEqual($0, kCFBooleanTrue) } ?? false
        return lock.withLock {
            attemptedResetDecoder.append(resetDecoder)
            let scriptedResult = enqueueResults.isEmpty ? nil : enqueueResults.removeFirst()
            guard ready, scriptedResult != .backpressured else { return .backpressured }
            acceptedResetDecoder.append(resetDecoder)
            return .accepted
        }
    }

    func flush() {}

    func requestMediaDataWhenReady(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock {
            requestCount += 1
            readyHandler = handler
        }
    }

    func stopRequestingMediaData() {
        lock.withLock {
            stopRequestCount += 1
            readyHandler = nil
        }
    }

    func startObserving(_ handler: @escaping @Sendable (AudioRendererEvent) -> Void) {
        lock.withLock { eventHandler = handler }
    }

    func stopObserving() {
        lock.withLock { eventHandler = nil }
    }

    func fireReady() {
        lock.withLock { readyHandler }?()
    }

    func emit(_ event: AudioRendererEvent) {
        lock.withLock { eventHandler }?(event)
    }

    var attemptedResetDecoderSnapshot: [Bool] {
        lock.withLock { attemptedResetDecoder }
    }

    var acceptedResetDecoderSnapshot: [Bool] {
        lock.withLock { acceptedResetDecoder }
    }

    var requestCountSnapshot: Int { lock.withLock { requestCount } }
    var stopRequestCountSnapshot: Int { lock.withLock { stopRequestCount } }
}


struct AudioHarness {
    let executor: PlaybackSerialExecutor
    let synchronizer: FakeAudioSynchronizer
    let renderers: FakeAudioRendererFactory
    let decoderFactory: FakePCMAudioDecoderFactory
    let routeMonitor: FakeAudioRouteMonitor
    let support: FakeAudioFormatSupportChecker
    let failures: LockedAudioFailures
    let recoveryScheduler: ManualAudioRecoveryScheduler
    let diagnosticsClock: ManualAudioDiagnosticsClock
    let pipeline: AudioRenderPipeline
}

struct CapabilityAudioHarness {
    let executor: PlaybackSerialExecutor
    let synchronizer: FakeAudioSynchronizer
    let renderers: FakeAudioRendererFactory
    let decoderFactory: FakePCMAudioDecoderFactory
    let decodeCapability: FakeCoreAudioDecodeCapabilityChecker
    let pcmValidator: FakePCMOutputFormatValidator
    let failures: LockedAudioFailures
    let pipeline: AudioRenderPipeline
}

final class ManualAudioDiagnosticsClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0

    func set(_ value: TimeInterval) {
        lock.withLock { self.value = value }
    }

    func now() -> TimeInterval {
        lock.withLock { value }
    }
}

struct AudioFailureRecord: Sendable, Equatable {
    let error: PlaybackCoreError
    let generation: MediaGeneration
}

final class LockedAudioFailures: @unchecked Sendable {
    private let lock = NSLock()
    private let executor: PlaybackSerialExecutor
    private var records: [AudioFailureRecord] = []
    init(executor: PlaybackSerialExecutor) { self.executor = executor }
    func append(_ error: PlaybackCoreError, generation: MediaGeneration) {
        XCTAssertTrue(executor.isIsolated)
        lock.lock(); records.append(.init(error: error, generation: generation)); lock.unlock()
    }
    var snapshot: [AudioFailureRecord] { lock.lock(); defer { lock.unlock() }; return records }
}

struct AudioReadinessRecord: Sendable, Equatable {
    let change: AudioRenderReadinessChange
    let generation: MediaGeneration
}

final class LockedAudioReadinessChanges: @unchecked Sendable {
    private let lock = NSLock()
    private let executor: PlaybackSerialExecutor
    private var records: [AudioReadinessRecord] = []
    init(executor: PlaybackSerialExecutor) { self.executor = executor }
    func append(_ change: AudioRenderReadinessChange, generation: MediaGeneration) {
        XCTAssertTrue(executor.isIsolated)
        lock.withLock { records.append(.init(change: change, generation: generation)) }
    }
    var snapshot: [AudioReadinessRecord] { lock.withLock { records } }
}

final class SynchronousAudioReadinessAction: @unchecked Sendable {
    private let lock = NSLock()
    private weak var pipeline: AudioRenderPipeline?
    private var action: (@Sendable (AudioRenderPipeline) -> Void)?
    private var count = 0

    func install(_ pipeline: AudioRenderPipeline,
        action: @escaping @Sendable (AudioRenderPipeline) -> Void) {
        lock.withLock {
            self.pipeline = pipeline
            self.action = action
        }
    }

    func receive(_ change: AudioRenderReadinessChange) {
        guard change == .available else { return }
        let target = lock.withLock { () -> (AudioRenderPipeline, @Sendable (AudioRenderPipeline) -> Void)? in
            guard let pipeline, let action else { return nil }
            self.action = nil
            count += 1
            return (pipeline, action)
        }
        guard let (pipeline, action) = target else { return }
        action(pipeline)
    }

    var callCount: Int { lock.withLock { count } }
}

final class SynchronousAudioAnchorPreparation: @unchecked Sendable {
    private let lock = NSLock()
    private let executor: PlaybackSerialExecutor
    private weak var pipeline: AudioRenderPipeline?
    private var island: AudioContinuityIslandID?
    private var count = 0
    private var coverageBefore: AudioRendererAcceptedCoverage?
    private var error: (any Error)?

    init(executor: PlaybackSerialExecutor) { self.executor = executor }

    func install(_ pipeline: AudioRenderPipeline, island: AudioContinuityIslandID) {
        lock.withLock {
            self.pipeline = pipeline
            self.island = island
        }
    }

    func receive(_ change: AudioRenderReadinessChange) {
        XCTAssertTrue(executor.isIsolated)
        guard change == .available else { return }
        let target = lock.withLock { () -> (AudioRenderPipeline, AudioContinuityIslandID)? in
            guard count == 0, let pipeline, let island else { return nil }
            count += 1
            coverageBefore = pipeline.acceptedCoverage
            return (pipeline, island)
        }
        guard let (pipeline, island) = target else { return }
        do {
            try pipeline.prepareAnchor(at: .zero, in: island)
        } catch {
            lock.withLock { self.error = error }
        }
    }

    var snapshot: (count: Int, coverageBefore: AudioRendererAcceptedCoverage?, error: (any Error)?) {
        lock.withLock { (count, coverageBefore, error) }
    }
}

final class LockedRouteSnapshots: @unchecked Sendable {
    private let lock = NSLock()
    private let executor: PlaybackSerialExecutor
    private var snapshots: [AudioOutputRouteSnapshot] = []
    private var isolation: [Bool] = []
    init(executor: PlaybackSerialExecutor) { self.executor = executor }
    func append(_ snapshot: AudioOutputRouteSnapshot) {
        lock.lock(); snapshots.append(snapshot); isolation.append(executor.isIsolated); lock.unlock()
    }
    var snapshot: [AudioOutputRouteSnapshot] { lock.lock(); defer { lock.unlock() }; return snapshots }
    var isolationSnapshot: [Bool] { lock.lock(); defer { lock.unlock() }; return isolation }
}

final class LockedCallCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int {
        lock.withLock { count }
    }
}

final class MutableRouteLatency: @unchecked Sendable {
    private let lock = NSLock()
    private var outputLatency: TimeInterval
    private var ioBufferDuration: TimeInterval

    init(outputLatency: TimeInterval, ioBufferDuration: TimeInterval) {
        self.outputLatency = outputLatency
        self.ioBufferDuration = ioBufferDuration
    }

    func set(outputLatency: TimeInterval, ioBufferDuration: TimeInterval) {
        lock.withLock {
            self.outputLatency = outputLatency
            self.ioBufferDuration = ioBufferDuration
        }
    }

    func snapshot() -> (outputLatency: TimeInterval, ioBufferDuration: TimeInterval) {
        lock.withLock { (outputLatency, ioBufferDuration) }
    }
}

final class RouteChangesDuringObserverInstallationNotificationCenter:
    NotificationCenter,
    @unchecked Sendable
{
    override func addObserver(
        forName name: Notification.Name?,
        object objectToObserve: Any?,
        queue: OperationQueue?,
        using block: @Sendable @escaping (Notification) -> Void
    ) -> any NSObjectProtocol {
        let observer = super.addObserver(
            forName: name,
            object: objectToObserve,
            queue: queue,
            using: block
        )
        for reason in [
            AVAudioSession.RouteChangeReason.newDeviceAvailable,
            .oldDeviceUnavailable,
        ] {
            post(
                name: AVAudioSession.routeChangeNotification,
                object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue]
            )
        }
        return observer
    }
}

final class ManualAudioRecoveryScheduler: @unchecked Sendable {
    private struct ScheduledOperation: Sendable {
        let deadlineNanoseconds: Int64
        let sequence: UInt64
        let operation: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var nowNanoseconds: Int64 = 0
    private var nextSequence: UInt64 = 0
    private var scheduled: [ScheduledOperation] = []

    func schedule(
        after delay: DispatchTimeInterval,
        _ operation: @escaping @Sendable () -> Void
    ) {
        lock.withLock {
            scheduled.append(ScheduledOperation(
                deadlineNanoseconds: nowNanoseconds + delay.nanosecondsForAudioTests,
                sequence: nextSequence,
                operation: operation
            ))
            nextSequence += 1
        }
    }

    func advance(by interval: DispatchTimeInterval) {
        let ready = lock.withLock { () -> [ScheduledOperation] in
            nowNanoseconds += interval.nanosecondsForAudioTests
            let due = scheduled
                .filter { $0.deadlineNanoseconds <= nowNanoseconds }
                .sorted {
                    ($0.deadlineNanoseconds, $0.sequence) < ($1.deadlineNanoseconds, $1.sequence)
                }
            scheduled.removeAll { $0.deadlineNanoseconds <= nowNanoseconds }
            return due
        }
        for item in ready { item.operation() }
    }
}

final class ExecutorIsolatedManualAudioRecoveryScheduler: @unchecked Sendable {
    private let executor: PlaybackSerialExecutor
    private let lock = NSLock()
    private var scheduled: [@Sendable () -> Void] = []

    init(executor: PlaybackSerialExecutor) {
        self.executor = executor
    }

    func schedule(
        after _: DispatchTimeInterval,
        _ operation: @escaping @Sendable () -> Void
    ) {
        lock.withLock { scheduled.append(operation) }
    }

    var pendingCount: Int {
        lock.withLock { scheduled.count }
    }

    func runNextOnExecutor() {
        let operation = lock.withLock { scheduled.removeFirst() }
        executor.submit(operation)
    }
}

private extension DispatchTimeInterval {
    var nanosecondsForAudioTests: Int64 {
        switch self {
        case let .seconds(value): Int64(value) * 1_000_000_000
        case let .milliseconds(value): Int64(value) * 1_000_000
        case let .microseconds(value): Int64(value) * 1_000
        case let .nanoseconds(value): Int64(value)
        case .never: Int64.max
        @unknown default: Int64.max
        }
    }
}

final class LockedAudioCallResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    func store(_ error: Error?) { lock.lock(); stored = error; lock.unlock() }
    var error: Error? { lock.lock(); defer { lock.unlock() }; return stored }
}

final class LockedAudioCompletionCount: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int { lock.withLock { stored } }
    func increment() { lock.withLock { stored += 1 } }
}

final class LegacySynchronousAudioPipeline: AudioRenderPipelineProtocol {
    var isReadyForPlayback = false
    var isOutputRouteReadyForSharedAnchor = true
    var route = AudioRoute.systemCompressed
    var currentRouteSnapshot: AudioOutputRouteSnapshot? {
        AudioOutputRouteSnapshot(category: .other, reason: .initial, revision: 0)
    }
    private(set) var stopCount = 0

    func configure(
        _: CompressedAudioRenderConfiguration,
        generation _: MediaGeneration
    ) throws {}

    func enqueue(_: CompressedAudioSample) throws {}
    func activateContinuityIsland(_: AudioContinuityIslandID, generation _: MediaGeneration) {}
    func updateRecoveryFloor(_: CMTime?) {}
    func prepareAnchor(at _: CMTime, in _: AudioContinuityIslandID) throws {}
    func recoverFromAudioSessionReset() {}
    func flush(to _: MediaGeneration) {}
    func stop() { stopCount += 1 }
}

extension AudioRenderPipeline {
    func configure(
        format: CMAudioFormatDescription,
        codec: VPlayerPlayback.AudioCodec,
        generation: MediaGeneration,
        fingerprint: MediaFormatFingerprint
    ) throws {
        try configure(
            CompressedAudioRenderConfiguration(
                formatDescription: format,
                codec: codec,
                decoderExtradata: Data(),
                fingerprint: fingerprint
            ),
            generation: generation
        )
    }
}


final class AudioAsyncResult<Value>: @unchecked Sendable {
    private let condition = NSCondition()
    private var completed = false
    private var result: Result<Value, Error>?

    func finish(_ result: Result<Value, Error>) {
        condition.lock()
        self.result = result
        completed = true
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: DispatchTime) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !completed {
            let now = DispatchTime.now().uptimeNanoseconds
            guard timeout.uptimeNanoseconds > now else { return false }
            let remaining = Double(timeout.uptimeNanoseconds - now) / 1_000_000_000
            guard condition.wait(until: Date(timeIntervalSinceNow: remaining)) else {
                return completed
            }
        }
        return true
    }

    var outcome: Result<Value, Error>? {
        condition.lock(); defer { condition.unlock() }
        return result
    }
}

final class AudioPTSRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [CMTime] = []
    func append(_ value: CMTime) { lock.withLock { values.append(value) } }
    var snapshot: [CMTime] { lock.withLock { values } }
}

final class AudioDecoderReentryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder: FFmpegPCMAudioDecoder?
    private var sample: CompressedAudioSample?
    func install(_ decoder: FFmpegPCMAudioDecoder, sample: CompressedAudioSample) {
        lock.withLock { self.decoder = decoder; self.sample = sample }
    }
    func pushFromCallback() -> Error? {
        let values = lock.withLock { (decoder, sample) }
        guard let decoder = values.0, let sample = values.1 else { return nil }
        do { _ = try decoder.push(sample); return nil }
        catch { return error }
    }
}

final class AudioCoreErrorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [PlaybackCoreError] = []
    func append(_ error: Error) { if let core = error as? PlaybackCoreError { lock.withLock { errors.append(core) } } }
    var snapshot: [PlaybackCoreError] { lock.withLock { errors } }
}

extension DispatchQueue {
    func asyncResult<Value>(_ body: @escaping @Sendable () throws -> Value) -> AudioAsyncResult<Value> {
        let result = AudioAsyncResult<Value>()
        async { result.finish(Result(catching: body)) }
        return result
    }
}

final class AudioCAllocationProbe: @unchecked Sendable {
    struct Event: Sendable {
        let bytes: Int
        let role: VPFFAudioAllocationRole
    }

    private final class Token {}
    private let lock = NSLock()
    private var storedEvents: [Event] = []
    private var storedReleaseCount = 0
    private var storedLiveTokens = 0
    private var storedPCMCallbackCount = 0
    private var rejectedRole: VPFFAudioAllocationRole?
    private var storedRejectedRoles: [VPFFAudioAllocationRole] = []
    private var storedPCMTokens: [Int64] = []

    func reserve(bytes: Int, role: VPFFAudioAllocationRole) -> UnsafeMutableRawPointer? {
        guard bytes > 0 else { return nil }
        return lock.withLock { () -> UnsafeMutableRawPointer? in
            if rejectedRole == role {
                storedRejectedRoles.append(role)
                return nil
            }
            storedEvents.append(.init(bytes: bytes, role: role))
            storedLiveTokens += 1
            return Unmanaged.passRetained(Token()).toOpaque()
        }
    }

    func release(_ token: UnsafeMutableRawPointer) {
        Unmanaged<Token>.fromOpaque(token).release()
        lock.withLock {
            storedReleaseCount += 1
            storedLiveTokens -= 1
        }
    }

    func recordPCM(token: Int64? = nil) { lock.withLock {
        storedPCMCallbackCount += 1
        if let token { storedPCMTokens.append(token) }
    } }
    func rejectFuture(role: VPFFAudioAllocationRole) { lock.withLock { rejectedRole = role } }

    var events: [Event] { lock.withLock { storedEvents } }
    var reserveCount: Int { lock.withLock { storedEvents.count } }
    var releaseCount: Int { lock.withLock { storedReleaseCount } }
    var liveTokenCount: Int { lock.withLock { storedLiveTokens } }
    var pcmCallbackCount: Int { lock.withLock { storedPCMCallbackCount } }
    var rejectedRoles: [VPFFAudioAllocationRole] { lock.withLock { storedRejectedRoles } }
    var pcmTokens: [Int64] { lock.withLock { storedPCMTokens } }
}

struct ConfigurationSuggestionRendererFactory: AudioRendererFactory {
    let renderer: SystemAudioRenderer
    func makeRenderer(mediaKind: AudioRendererMediaKind) throws -> any AudioRenderer {
        guard mediaKind == renderer.mediaKind else {
            throw PlaybackCoreError.audioRendererFailed("configuration-test.unexpected-fallback")
        }
        return renderer
    }
}

actor ConfigurationSuggestionAudioEndpoint: AudioReceiverEndpoint {
    private(set) var flushCount = 0
    private(set) var queuedPTS: [CMTime] = []
    private var nextWarns = false
    func warnOnNextEnqueue() { nextWarns = true }
    func enqueue(_ sample: RendererReceiverSample) async throws -> AudioReceiverOutcome {
        queuedPTS.append(CMSampleBufferGetPresentationTimeStamp(sample.buffer))
        if nextWarns {
            nextWarns = false
            return .init(result: .acceptedWithSuggestedFlush, events: [.outputConfigurationChanged])
        }
        return .init(result: .accepted, events: [])
    }
    func flush() {
        flushCount += 1
        queuedPTS.removeAll()
    }
    func finishedEnqueuing(_ eventSink: @escaping @Sendable (AudioRendererEvent) -> Void) { _ = eventSink }
    func remove(from synchronizer: AVSampleBufferRenderSynchronizer, at time: CMTime) async -> Bool {
        _ = synchronizer; _ = time
        return true
    }
}
