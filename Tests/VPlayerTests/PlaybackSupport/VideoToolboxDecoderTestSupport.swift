// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

protocol VideoToolboxDecoderTestSupport {}

extension VideoToolboxDecoderTestSupport where Self: XCTestCase {
    func makeHDRFormat(transfer: CFString) throws -> CMVideoFormatDescription {
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC, width: 64, height: 32, extensions: [
                kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
                kCMFormatDescriptionExtension_TransferFunction: transfer,
            ] as CFDictionary, formatDescriptionOut: &format), noErr)
        return try XCTUnwrap(format)
    }

    func makeHarness(
        compatibilityCheck: @escaping PixelBufferCompatibilityCheck = VideoFormatMetadataReader.systemCompatibilityCheck,
        maximumInFlightDecodeCount: Int = 8,
        inFlightWaitInterval: TimeInterval = 0.25,
        tuning: PlaybackTuning = .default,
        submissionPolicy: VideoDecodeSubmissionPolicy = .realtimeDropping,
        submissionEpoch: SubmissionEpoch = SubmissionEpoch(),
        surfaceAdmission: (any DecodedVideoSurfaceAdmitting)? = nil
    ) -> DecoderHarness {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.decoder")
        let api = FakeVideoToolboxAPI()
        let events = DecoderEventRecorder(executor: executor)
        let submissionQueue = DispatchQueue(label: "org.vplayer.tests.decoder.submit")
        let decoder = VideoToolboxDecoder(
            executor: executor,
            eventSink: { events.record($0) },
            api: api,
            compatibilityCheck: compatibilityCheck,
            maximumInFlightDecodeCount: maximumInFlightDecodeCount,
            inFlightWaitInterval: inFlightWaitInterval,
            tuning: tuning,
            submissionPolicy: submissionPolicy,
            submissionQueue: submissionQueue,
            submissionEpoch: submissionEpoch,
            surfaceAdmission: surfaceAdmission
        )
        return DecoderHarness(
            executor: executor,
            api: api,
            events: events,
            decoder: decoder,
            submissionQueue: submissionQueue
        )
    }

    func configure(
        _ harness: DecoderHarness,
        generation: UInt64,
        codec: CMVideoCodecType = kCMVideoCodecType_H264
    ) throws {
        try configure(
            harness,
            format: makeFormat(codec: codec),
            generation: generation
        )
    }

    func configure(
        _ harness: DecoderHarness,
        format: CMVideoFormatDescription,
        generation: UInt64
    ) throws {
        let token = VideoDecoderTransitionToken()
        try perform(on: harness.executor) {
            harness.decoder.transition(.configure(
                token: token,
                format: format,
                generation: MediaGeneration(rawValue: generation)
            ))
        }
        harness.drainSubmissions()
        drain(harness.executor)
        guard let outcome = harness.events.takeTransitionOutcome(token: token) else {
            XCTFail("missing configure transition completion")
            return
        }
        if case let .failed(failure) = outcome {
            throw failure
        }
    }

    func invalidate(_ harness: DecoderHarness) throws {
        let token = VideoDecoderTransitionToken()
        try perform(on: harness.executor) {
            harness.decoder.transition(.invalidate(token: token))
        }
        harness.drainSubmissions()
        drain(harness.executor)
        guard let outcome = harness.events.takeTransitionOutcome(token: token) else {
            XCTFail("missing invalidate transition completion")
            return
        }
        if case let .failed(failure) = outcome {
            throw failure
        }
    }

    func decode(
        _ harness: DecoderHarness,
        id: UInt64,
        generation: UInt64,
        format sourceFormat: CMVideoFormatDescription? = nil,
        parserMetadata: VideoParserMetadata = VideoParserMetadata(
            fieldOrder: .progressive,
            pictureStructure: .frame,
            isInterlaced: false,
            repeatFirstField: false,
            topFieldFirst: nil,
            sourcePTS90k: nil
        ),
        flags: VTDecodeFrameFlags = ._EnableAsynchronousDecompression,
        drainSubmissionQueue: Bool = true
    ) throws {
        let format = try sourceFormat ?? makeFormat(codec: kCMVideoCodecType_H264)
        let sampleBuffer = try SampleBufferBuilder.makeVideo(
            data: Data([0]),
            formatDescription: format,
            presentationTimeStamp: CMTime(value: 9, timescale: 90),
            decodeTimeStamp: CMTime(value: 8, timescale: 90),
            duration: CMTime(value: 1, timescale: 30),
            isRandomAccess: true
        )
        let accessUnit = CompressedVideoAccessUnit(
            id: id,
            sampleBuffer: sampleBuffer,
            generation: MediaGeneration(rawValue: generation),
            isRandomAccess: true,
            parserMetadata: parserMetadata
        )
        try perform(on: harness.executor) {
            try harness.decoder.decode(accessUnit, flags: flags)
        }
        if drainSubmissionQueue { harness.drainSubmissions() }
    }

    func makeAccessUnit(
        id: UInt64,
        generation: UInt64,
        isRandomAccess: Bool
    ) throws -> CompressedVideoAccessUnit {
        let format = try makeFormat(codec: kCMVideoCodecType_H264)
        let sampleBuffer = try SampleBufferBuilder.makeVideo(
            data: Data([0]),
            formatDescription: format,
            presentationTimeStamp: CMTime(value: 9, timescale: 90),
            decodeTimeStamp: CMTime(value: 8, timescale: 90),
            duration: CMTime(value: 1, timescale: 30),
            isRandomAccess: isRandomAccess
        )
        return CompressedVideoAccessUnit(
            id: id,
            sampleBuffer: sampleBuffer,
            generation: MediaGeneration(rawValue: generation),
            isRandomAccess: isRandomAccess,
            parserMetadata: VideoParserMetadata(
                fieldOrder: .progressive,
                pictureStructure: .frame,
                isInterlaced: false,
                repeatFirstField: false,
                topFieldFirst: nil,
                sourcePTS90k: nil
            )
        )
    }

    func perform(
        on executor: PlaybackSerialExecutor,
        _ operation: @escaping @Sendable () throws -> Void
    ) throws {
        let result = LockedCallResult()
        let completed = expectation(description: "executor call completed")
        executor.submit {
            do {
                try operation()
                result.store(error: nil)
            } catch {
                result.store(error: error)
            }
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        if let error = result.error { throw error }
    }

    func drain(_ executor: PlaybackSerialExecutor) {
        let completed = expectation(description: "executor drained")
        executor.submit { completed.fulfill() }
        wait(for: [completed], timeout: 5)
    }

    func eventually(timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    func assertFailure(
        _ expected: VideoDecoderFailure,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        do {
            try operation()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let failure as VideoDecoderFailure {
            XCTAssertEqual(failure, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    func makeFormat(codec: CMVideoCodecType) throws -> CMVideoFormatDescription {
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codec,
            width: 64,
            height: 32,
            extensions: nil,
            formatDescriptionOut: &format
        )
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(format)
    }

    func makePixelBuffer(
        format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            32,
            format,
            attributes as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pixelBuffer)
    }

    func makeNonPlanarAllowedPixelBuffer() throws -> CVPixelBuffer {
        let byteCount = 64 * 32 * 2
        let baseAddress = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreateWithBytes(
            kCFAllocatorDefault,
            64,
            32,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            baseAddress,
            64,
            { _, releasedAddress in releasedAddress?.deallocate() },
            nil,
            nil,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess else {
            baseAddress.deallocate()
            XCTFail("failed to create nonplanar pixel buffer: \(status)")
            throw PlaybackFailure(code: "pixel-buffer", userMessage: "fixture creation failed")
        }
        return try XCTUnwrap(pixelBuffer)
    }

    func output(
        status: OSStatus = noErr,
        infoFlags: VTDecodeInfoFlags = [],
        imageBuffer: CVPixelBuffer? = nil,
        pts: CMTime = CMTime(value: 1, timescale: 30),
        duration: CMTime = CMTime(value: 1, timescale: 30)
    ) -> VTDecodeOutput {
        VTDecodeOutput(
            status: status,
            infoFlags: infoFlags,
            imageBuffer: imageBuffer,
            presentationTimeStamp: pts,
            duration: duration
        )
    }

    func parserMetadata(
        fieldOrder: CodedFieldOrder,
        sourcePTS90k: UInt64
    ) -> VideoParserMetadata {
        VideoParserMetadata(
            fieldOrder: fieldOrder,
            pictureStructure: .frame,
            isInterlaced: true,
            repeatFirstField: false,
            topFieldFirst: fieldOrder == .tt,
            sourcePTS90k: sourcePTS90k
        )
    }

    func mutableData(_ bytes: [UInt8]) throws -> CFMutableData {
        let data = try XCTUnwrap(CFDataCreateMutable(kCFAllocatorDefault, bytes.count))
        bytes.withUnsafeBufferPointer { buffer in
            if let baseAddress = buffer.baseAddress {
                CFDataAppendBytes(data, baseAddress, bytes.count)
            }
        }
        return data
    }

    func setAttachment(
        _ pixelBuffer: CVPixelBuffer,
        key: CFString,
        value: CFTypeRef
    ) {
        CVBufferSetAttachment(pixelBuffer, key, value, .shouldPropagate)
    }
}

struct DecoderHarness: @unchecked Sendable {
    let executor: PlaybackSerialExecutor
    let api: FakeVideoToolboxAPI
    let events: DecoderEventRecorder
    let decoder: VideoToolboxDecoder
    /// Submission no longer happens on the caller's thread, so a test that
    /// looks at the API right after `decode` would be racing it.
    let submissionQueue: DispatchQueue

    func drainSubmissions() {
        submissionQueue.sync {}
    }
}

enum ExpectedDisposition: Sendable, Equatable {
    case recoverable
    case fatal
    case submission
}

struct FailureRecord: Sendable, Equatable {
    let failure: VideoDecoderFailure
    let generation: MediaGeneration
    let disposition: ExpectedDisposition
}

struct CompletionRecord: Sendable, Hashable {
    let accessUnitID: UInt64
    let generation: MediaGeneration
}

struct TransitionCompletionRecord: Sendable, Equatable {
    let token: VideoDecoderTransitionToken
    let outcome: VideoDecoderTransitionOutcome
}

enum IdentifiedDecoderOutputEvent: Sendable, Equatable {
    case frame(accessUnitID: UInt64, identity: VideoDecoderEventIdentity)
    case completed(
        accessUnitID: UInt64,
        identity: VideoDecoderEventIdentity,
        disposition: VideoDecoderSubmissionDisposition
    )
}

final class DecoderEventRecorder: @unchecked Sendable {
    private let executor: PlaybackSerialExecutor
    private let lock = NSLock()
    private var storedEvents: [VideoDecoderEvent] = []
    private var storedIsolationChecks: [Bool] = []

    init(executor: PlaybackSerialExecutor) {
        self.executor = executor
    }

    func record(_ event: VideoDecoderEvent) {
        lock.lock()
        storedEvents.append(event)
        storedIsolationChecks.append(executor.isIsolated)
        lock.unlock()
    }

    var events: [VideoDecoderEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
    }

    func takeTransitionOutcome(
        token: VideoDecoderTransitionToken
    ) -> VideoDecoderTransitionOutcome? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storedEvents.firstIndex(where: { event in
            guard case let .transitionCompleted(eventToken, _) = event else { return false }
            return eventToken == token
        }),
        case let .transitionCompleted(_, outcome) = storedEvents.remove(at: index) else {
            return nil
        }
        storedIsolationChecks.remove(at: index)
        return outcome
    }

    var isolationChecks: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return storedIsolationChecks
    }

    var frames: [DecodedVideoFrame] {
        events.compactMap { event in
            guard case let .frame(frame, _) = event else { return nil }
            return frame
        }
    }

    var failures: [FailureRecord] {
        events.compactMap { event in
            switch event {
            case .frame, .submissionCompleted, .transitionCompleted:
                return nil
            case let .recoverableFailure(failure, identity):
                return FailureRecord(
                    failure: failure,
                    generation: identity.generation,
                    disposition: .recoverable
                )
            case let .fatalFailure(failure, identity):
                return FailureRecord(
                    failure: failure,
                    generation: identity.generation,
                    disposition: .fatal
                )
            case let .submissionFailure(_, failure, identity):
                return FailureRecord(
                    failure: failure,
                    generation: identity.generation,
                    disposition: .submission
                )
            }
        }
    }

    var completions: [CompletionRecord] {
        events.compactMap { event in
            guard case let .submissionCompleted(accessUnitID, identity, _) = event else {
                return nil
            }
            return CompletionRecord(
                accessUnitID: accessUnitID,
                generation: identity.generation
            )
        }
    }

    var transitionCompletions: [TransitionCompletionRecord] {
        events.compactMap { event in
            guard case let .transitionCompleted(token, outcome) = event else { return nil }
            return TransitionCompletionRecord(token: token, outcome: outcome)
        }
    }

    var transitionIsolationChecks: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return zip(storedEvents, storedIsolationChecks).compactMap { event, isIsolated in
            guard case .transitionCompleted = event else { return nil }
            return isIsolated
        }
    }


    var identifiedOutputEvents: [IdentifiedDecoderOutputEvent] {
        events.compactMap { event in
            switch event {
            case let .frame(frame, identity):
                return .frame(accessUnitID: frame.accessUnitID, identity: identity)
            case let .submissionCompleted(accessUnitID, identity, disposition):
                return .completed(
                    accessUnitID: accessUnitID,
                    identity: identity,
                    disposition: disposition
                )
            case .recoverableFailure,
                 .fatalFailure,
                 .submissionFailure,
                 .transitionCompleted:
                return nil
            }
        }
    }
}

final class LockedCallResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: (any Error)?

    func store(error: (any Error)?) {
        lock.lock()
        storedError = error
        lock.unlock()
    }

    var error: (any Error)? {
        lock.lock()
        defer { lock.unlock() }
        return storedError
    }
}
