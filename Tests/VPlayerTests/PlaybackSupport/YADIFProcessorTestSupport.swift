// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import Foundation
import Metal
import XCTest
@testable import VPlayerPlayback

protocol YADIFProcessorTestSupport {}

extension YADIFProcessorTestSupport where Self: XCTestCase {
    var generation: MediaGeneration { MediaGeneration(rawValue: 41) }

    var top: ResolvedFieldOrder {
        ResolvedFieldOrder(parity: .top, confidence: .signaled, source: .parser)
    }

    var bottom: ResolvedFieldOrder {
        ResolvedFieldOrder(parity: .bottom, confidence: .signaled, source: .parser)
    }

    func makeHarness(
        clock: TestYADIFClock = TestYADIFClock(),
        maximumInFlight: Int = 3,
        maximumPendingFrames: Int = 4
    ) throws -> YADIFProcessorHarness {
        let queue = FakeMetalCommandQueue()
        let results = YADIFProcessorResultRecorder()
        let drops = YADIFDropRecorder()
        let processor = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            clock: clock,
            maximumInFlight: maximumInFlight,
            maximumPendingFrames: maximumPendingFrames,
            dropSink: { drops.record($0) }
        )
        processor.reset(to: generation)
        return YADIFProcessorHarness(
            processor: processor,
            queue: queue,
            clock: clock,
            results: results,
            drops: drops
        )
    }

    func submit(
        _ frame: NormalizedDecodedFrame,
        order: ResolvedFieldOrder? = nil,
        discontinuity: Bool = false,
        to harness: YADIFProcessorHarness
    ) {
        harness.processor.submit(
            normalized: frame,
            order: order ?? top,
            discontinuity: discontinuity
        ) { harness.results.record(id: frame.frame.accessUnitID, result: $0) }
    }

    func normalized(
        id: UInt64,
        generation: MediaGeneration? = nil,
        pts: CMTime? = nil
    ) throws -> NormalizedDecodedFrame {
        let duration = CMTime(value: 1, timescale: 25)
        let timestamp = pts ?? CMTime(value: Int64(id - 1), timescale: 25)
        let frame = try decoded(
            id: id,
            pts: timestamp,
            duration: duration,
            generation: generation
        )
        return NormalizedDecodedFrame(
            frame: frame,
            presentationTimeStamp: timestamp,
            frameDuration: duration,
            fieldDuration: CMTime(value: 1, timescale: 50),
            timingWasSynthesized: false,
            provenance: .trustedPresentationCadence
        )
    }

    func decoded(
        id: UInt64,
        pts: CMTime? = nil,
        duration: CMTime = CMTime(value: 1, timescale: 25),
        generation: MediaGeneration? = nil,
        codedOrder: CodedFieldOrder = .tt,
        topFieldFirst: Bool? = true
    ) throws -> DecodedVideoFrame {
        let pixelBuffer = try makePixelBuffer()
        return DecodedVideoFrame(
            accessUnitID: id,
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: pts ?? CMTime(value: Int64(id - 1), timescale: 25),
            duration: duration,
            generation: generation ?? self.generation,
            parserMetadata: VideoParserMetadata(
                fieldOrder: codedOrder,
                pictureStructure: .frame,
                isInterlaced: true,
                repeatFirstField: false,
                topFieldFirst: topFieldFirst,
                sourcePTS90k: nil
            ),
            formatMetadata: VideoFormatMetadata(
                dimensions: .init(width: 64, height: 36),
                bitDepth: 8,
                range: .video,
                matrix: .bt709,
                transfer: .bt709,
                primaries: .bt709,
                cleanAperture: nil,
                chromaLocation: .init(topField: nil, bottomField: nil),
                hdrStaticMetadata: .init(
                    masteringDisplayColorVolume: nil,
                    contentLightLevelInfo: nil
                )
            )
        )
    }

    func makePixelBuffer() throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil,
            64,
            36,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [
                kCVPixelBufferIOSurfacePropertiesKey: [:],
                kCVPixelBufferMetalCompatibilityKey: true,
            ] as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pixelBuffer)
    }

    func producedFrames(
        _ result: VideoProcessingResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [VideoPresentationFrame] {
        guard case let .produced(batch) = result else {
            XCTFail("expected a produced frame batch, got \(result)", file: file, line: line)
            throw PlaybackFailure(
                code: "unexpected-processing-result",
                userMessage: "expected produced frames"
            )
        }
        return batch.frames
    }

    func producedBatch(
        _ result: VideoProcessingResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> VideoProcessingFrameBatch {
        guard case let .produced(batch) = result else {
            XCTFail("expected a produced frame batch, got \(result)", file: file, line: line)
            throw PlaybackFailure(
                code: "unexpected-processing-result",
                userMessage: "expected produced batch"
            )
        }
        return batch
    }

    func assertCancelled(
        _ result: VideoProcessingResult,
        reason: VideoProcessingCancellationReason,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .cancelled(actual) = result else {
            return XCTFail("expected cancellation, got \(result)", file: file, line: line)
        }
        XCTAssertEqual(actual, reason, file: file, line: line)
    }

    func assertTransientDrop(
        _ result: VideoProcessingResult,
        reason: VideoProcessingTransientDropReason,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .transientDrop(actual) = result else {
            return XCTFail("expected transient drop, got \(result)", file: file, line: line)
        }
        XCTAssertEqual(actual, reason, file: file, line: line)
    }

    func assertStructuralFailure(
        _ result: VideoProcessingResult,
        failure: VideoProcessingStructuralFailure,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .structuralFailure(actual) = result else {
            return XCTFail("expected structural failure, got \(result)", file: file, line: line)
        }
        XCTAssertEqual(actual, failure, file: file, line: line)
    }

    func pixelBuffer(from frame: VideoPresentationFrame) throws -> CVPixelBuffer {
        frame.pixelBuffer
    }
}

struct YADIFProcessorHarness: @unchecked Sendable {
    let processor: YADIFProcessor
    let queue: FakeMetalCommandQueue
    let clock: TestYADIFClock
    let results: YADIFProcessorResultRecorder
    let drops: YADIFDropRecorder
}

final class TestYADIFClock: PlaybackClock, @unchecked Sendable {
    private let lock = NSLock()
    private var storedTime = CMTime.zero

    var currentTime: CMTime { lock.withLock { storedTime } }
    func pause() {}
    func anchor(mediaTime: CMTime, atHostTime hostTime: CMTime, rate: Float) {
        set(mediaTime)
    }
    func setRate(_ rate: Float) {}
    func set(_ time: CMTime) { lock.withLock { storedTime = time } }
}

final class YADIFProcessorResultRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [UInt64: [VideoProcessingResult]] = [:]

    func record(
        id: UInt64,
        result: VideoProcessingResult
    ) {
        lock.withLock { stored[id, default: []].append(result) }
    }

    func results(
        for id: UInt64
    ) -> [VideoProcessingResult] {
        lock.withLock { stored[id] ?? [] }
    }

    func singleResult(
        for id: UInt64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> VideoProcessingResult {
        let values = results(for: id)
        XCTAssertEqual(values.count, 1, file: file, line: line)
        return values.first ?? .cancelled(.reset)
    }
}

final class YADIFDrainBarrierRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [UInt64: Int] = [:]

    func record(id: UInt64) {
        lock.withLock { counts[id, default: 0] += 1 }
    }

    func count(for id: UInt64) -> Int {
        lock.withLock { counts[id, default: 0] }
    }
}

final class YADIFLifecycleEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    var snapshot: [String] { lock.withLock { events } }
    func record(_ event: String) { lock.withLock { events.append(event) } }
}

final class YADIFDropRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [YADIFDropEvent] = []
    var snapshot: [YADIFDropEvent] { lock.withLock { events } }
    func record(_ event: YADIFDropEvent) { lock.withLock { events.append(event) } }
}

final class YADIFCommandResultRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [YADIFCommandCompletion] = []
    var snapshot: [YADIFCommandCompletion] { lock.withLock { results } }
    func record(_ result: YADIFCommandCompletion) { lock.withLock { results.append(result) } }
}

final class ImmediateYADIFCommandSubmitter: YADIFCommandSubmitting, @unchecked Sendable {
    private let lock = NSLock()
    private var storedSubmitCount = 0
    var submitCount: Int { lock.withLock { storedSubmitCount } }

    func submit(
        job: YADIFJob,
        outputs: (first: CVPixelBuffer, second: CVPixelBuffer),
        completion: @escaping @Sendable (YADIFCommandCompletion) -> Void
    ) throws(YADIFFailure) {
        lock.withLock { storedSubmitCount += 1 }
        completion(YADIFCommandCompletion(result: .completed))
    }
}

final class BlockingYADIFCommandSubmitter: YADIFCommandSubmitting, @unchecked Sendable {
    private struct Pending: @unchecked Sendable {
        let completion: @Sendable (YADIFCommandCompletion) -> Void
    }

    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private var pending: [Pending] = []

    func submit(
        job: YADIFJob,
        outputs: (first: CVPixelBuffer, second: CVPixelBuffer),
        completion: @escaping @Sendable (YADIFCommandCompletion) -> Void
    ) throws(YADIFFailure) {
        lock.withLock { pending.append(Pending(completion: completion)) }
        entered.signal()
        release.wait()
    }

    func waitUntilBlocked() -> Bool {
        entered.wait(timeout: .now() + 5) == .success
    }

    func unblock() { release.signal() }

    func completeNext(_ result: YADIFCommandResult) {
        let completion = lock.withLock {
            pending.isEmpty ? nil : pending.removeFirst().completion
        }
        completion?(YADIFCommandCompletion(result: result))
    }
}

final class BlockingYADIFOutputAllocator: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let pool = ProgressiveSurfacePool()

    func allocate(
        matching source: CVPixelBuffer
    ) throws(YADIFFailure) -> (first: CVPixelBuffer, second: CVPixelBuffer) {
        entered.signal()
        release.wait()
        return try pool.allocatePair(matching: source)
    }

    func waitUntilBlocked() -> Bool {
        entered.wait(timeout: .now() + 5) == .success
    }

    func unblock() { release.signal() }
}
