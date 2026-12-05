// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Metal
import VideoToolbox
import VPlayerCore
import XCTest
@testable import VPlayerPlayback

final class BranchHarness: @unchecked Sendable {
    let generation = MediaGeneration(rawValue: 9)
    let format: VideoEncodingInputFormatSignature
    let reliableTopFirst = ResolvedFieldOrder(
        parity: .top,
        confidence: .signaled,
        source: .parser
    )
    let encoder = BranchFakeVideoEncoder()
    let leaseRecorder = BranchLeaseRecorder()
    let workQueue = DispatchQueue(label: "org.vplayer.tests.hls-video-transcode-branch")
    let applicationLedger: HLSDeliveryApplicationChargeLedger
    let admission: HLSDataPlaneAdmission
    let branch: HLSVideoTranscodeBranch

    private let outputRecorder = BranchOutputRecorder()
    private let retainedOutputRecorder = BranchAdmittedOutputRecorder()

    var outputs: [VideoEncodingFrameIdentity] { outputRecorder.values }

    init(
        capacity: Int,
        retainOutputEnvelopes: Bool = false,
        gapPolicy: HLSVideoGapPolicy = .strict,
        cadencePolicy: HLSVideoTranscodeCadencePolicy = .preserveAllFields,
        outputFrameRate: MediaRational? = nil,
        applicationLedger: HLSDeliveryApplicationChargeLedger = .init()
    ) throws {
        format = VideoEncodingInputFormatSignature(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            width: 1_920,
            height: 1_080,
            bitDepth: 10,
            range: .video,
            primaries: .bt2020,
            transfer: .pq,
            matrix: .bt2020,
            cleanAperture: nil,
            sampleAspectRatio: MediaRational(num: 4, den: 3),
            chromaLocation: .init(topField: "Left", bottomField: "Left"),
            masteringDisplayColorVolume: Data(repeating: 0x2A, count: 24),
            contentLightLevelInfo: Data([0x03, 0xE8, 0x01, 0x90])
        )
        self.applicationLedger = applicationLedger
        admission = HLSDataPlaneAdmission(
            capacity: capacity,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: applicationLedger
        )
        branch = HLSVideoTranscodeBranch(
            generation: generation,
            inputFormat: format,
            maximumPendingFrameCount: capacity,
            gapPolicy: gapPolicy,
            cadencePolicy: cadencePolicy,
            outputFrameRate: outputFrameRate,
            admission: admission,
            encoder: encoder,
            workQueue: workQueue,
            surfaceLeaseFactory: { [leaseRecorder] output in
                leaseRecorder.makeLease(sequenceNumber: output.frame.sequenceNumber)
            },
            outputSink: { [outputRecorder, retainedOutputRecorder] envelope in
                envelope.withBorrowedOutput { outputRecorder.record($0.sourceIdentity) }
                if retainOutputEnvelopes { retainedOutputRecorder.append(envelope) }
            }
        )
    }

    func releaseOutputEnvelopes() { retainedOutputRecorder.removeAll() }

    func drain() { workQueue.sync {} }

    func makeYADIFBatch(
        accessUnitID: UInt64,
        firstSequence: UInt64,
        presentationTimeStamp: CMTime = .zero,
        sourceDuration: CMTime = CMTime(value: 1, timescale: 25),
        firstParity: FieldParity = .top,
        metadata: VideoFormatMetadata? = nil,
        reusingSurfacesFrom reused: VideoProcessingFrameBatch? = nil
    ) throws -> VideoProcessingFrameBatch {
        let fieldDuration = CMTimeMultiplyByRatio(
            sourceDuration,
            multiplier: 1,
            divisor: 2
        )
        let order = ResolvedFieldOrder(
            parity: firstParity,
            confidence: .signaled,
            source: .parser
        )
        let secondParity: FieldParity = firstParity == .top ? .bottom : .top
        return VideoProcessingFrameBatch(
            first: VideoProcessingOutputFrame(
                frame: try makeFrame(
                    accessUnitID: accessUnitID,
                    sequence: firstSequence,
                    presentationTimeStamp: presentationTimeStamp,
                    duration: fieldDuration,
                    generation: generation,
                    metadata: metadata,
                    pixelBuffer: reused?.outputs.first?.frame.pixelBuffer
                ),
                origin: .metalYADIF(field: firstParity),
                resolvedFieldOrder: order
            ),
            remaining: [VideoProcessingOutputFrame(
                frame: try makeFrame(
                    accessUnitID: accessUnitID,
                    sequence: firstSequence + 1,
                    presentationTimeStamp: CMTimeAdd(presentationTimeStamp, fieldDuration),
                    duration: fieldDuration,
                    generation: generation,
                    metadata: metadata,
                    pixelBuffer: reused?.outputs.last?.frame.pixelBuffer
                ),
                origin: .metalYADIF(field: secondParity),
                resolvedFieldOrder: order
            )]
        )
    }

    func makeRawBatch(
        accessUnitID: UInt64,
        sequence: UInt64,
        presentationTimeStamp: CMTime = .zero,
        generation: MediaGeneration? = nil
    ) throws -> VideoProcessingFrameBatch {
        VideoProcessingFrameBatch(first: VideoProcessingOutputFrame(
            frame: try makeFrame(
                accessUnitID: accessUnitID,
                sequence: sequence,
                presentationTimeStamp: presentationTimeStamp,
                duration: CMTime(value: 1, timescale: 25),
                generation: generation ?? self.generation,
                metadata: nil
            ),
            origin: .raw,
            resolvedFieldOrder: nil
        ))
    }

    func makeMetadata(
        sampleAspectRatio: MediaRational? = MediaRational(num: 4, den: 3),
        contentLightLevelInfo: Data? = Data([0x03, 0xE8, 0x01, 0x90])
    ) -> VideoFormatMetadata {
        VideoFormatMetadata(
            dimensions: CMVideoDimensions(width: format.width, height: format.height),
            bitDepth: Int(format.bitDepth),
            range: format.range,
            matrix: format.matrix,
            transfer: format.transfer,
            primaries: format.primaries,
            cleanAperture: nil,
            chromaLocation: format.chromaLocation,
            hdrStaticMetadata: .init(
                masteringDisplayColorVolume: format.masteringDisplayColorVolume,
                contentLightLevelInfo: contentLightLevelInfo
            ),
            sampleAspectRatio: sampleAspectRatio
        )
    }

    private func makeFrame(
        accessUnitID: UInt64,
        sequence: UInt64,
        presentationTimeStamp: CMTime,
        duration: CMTime,
        generation: MediaGeneration,
        metadata: VideoFormatMetadata?,
        pixelBuffer: CVPixelBuffer? = nil
    ) throws -> VideoPresentationFrame {
        VideoPresentationFrame(
            pixelBuffer: try pixelBuffer ?? makePixelBuffer(),
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            generation: generation,
            sequenceNumber: sequence,
            sourceAccessUnitID: accessUnitID,
            formatMetadata: metadata ?? makeMetadata()
        )
    }

    private func makePixelBuffer() throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(format.width),
            Int(format.height),
            format.pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw VTVideoEncoderFailure.invalidPixelBuffer
        }
        return pixelBuffer
    }
}

final class BranchAdmittedOutputRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [HLSVideoEncodedOutputEnvelope] = []

    func append(_ value: HLSVideoEncodedOutputEnvelope) {
        lock.withLock { values.append(value) }
    }

    func removeAll() {
        lock.withLock { values.removeAll(keepingCapacity: false) }
    }
}

enum FinishReceiptCorruption {
    case count
    case hardwareSession
}

final class BranchFakeVideoEncoder: HLSVideoEncoding, @unchecked Sendable {
    private struct Pending: @unchecked Sendable {
        let frame: VideoEncodingFrame
        let completion: @Sendable (
            Result<HLSVideoEncodedOutput, VTVideoEncoderFailure>
        ) -> Void
    }

    private let lock = NSLock()
    private let cancelCallbackDelivered = DispatchSemaphore(value: 0)
    private var submitted: [VideoEncodingFrame] = []
    private var pending: [Pending] = []
    private var retainedLate: Pending?
    private var finishCompletions: [@Sendable (
        Result<HLSVideoEncoderFinishReceipt, VTVideoEncoderFailure>
    ) -> Void] = []
    private var retainedFinishCompletions: [@Sendable (
        Result<HLSVideoEncoderFinishReceipt, VTVideoEncoderFailure>
    ) -> Void] = []
    private var retainedCancelCompletion: (@Sendable (Bool) -> Void)?
    private var storedTerminal: HLSVideoEncoderTerminal?
    private var finishedNativeWorkCompleted = false
    private var storedFinishCallCount = 0
    private var storedCancelCallCount = 0
    var retainsLateCallback = false
    var retainsLateFinishCompletion = false
    var delaysCancelCompletion = false

    var submittedFrames: [VideoEncodingFrame] { lock.withLock { submitted } }
    var finishCallCount: Int { lock.withLock { storedFinishCallCount } }
    var cancelCallCount: Int { lock.withLock { storedCancelCallCount } }
    var terminal: HLSVideoEncoderTerminal? { lock.withLock { storedTerminal } }

    func clearSubmittedHistory() {
        lock.withLock { submitted.removeAll(keepingCapacity: false) }
    }

    func encode(
        frame: VideoEncodingFrame,
        completion: @escaping @Sendable (
            Result<HLSVideoEncodedOutput, VTVideoEncoderFailure>
        ) -> Void
    ) {
        lock.withLock {
            submitted.append(frame)
            pending.append(Pending(frame: frame, completion: completion))
        }
    }

    func finish(
        completion: @escaping @Sendable (
            Result<HLSVideoEncoderFinishReceipt, VTVideoEncoderFailure>
        ) -> Void
    ) {
        lock.withLock {
            storedFinishCallCount += 1
            finishCompletions.append(completion)
        }
    }

    func cancel(completion: @escaping @Sendable (Bool) -> Void) {
        let cancellation: ([Pending], Bool) = lock.withLock {
            storedCancelCallCount += 1
            if storedTerminal == .finished, finishedNativeWorkCompleted { return ([], true) }
            guard storedTerminal == nil else { return ([], false) }
            storedTerminal = .cancelled
            if retainsLateFinishCompletion {
                retainedFinishCompletions = finishCompletions
                finishCompletions.removeAll(keepingCapacity: false)
            }
            let cancelled = pending
            pending.removeAll(keepingCapacity: false)
            if retainsLateCallback { retainedLate = cancelled.first }
            if delaysCancelCompletion {
                retainedLate = cancelled.first
                guard retainedCancelCompletion == nil else { return ([], false) }
                retainedCancelCompletion = completion
                return ([], false)
            }
            return (cancelled, true)
        }
        for item in cancellation.0 {
            item.frame.surfaceLease.release()
            item.completion(.failure(.cancelled))
        }
        if cancellation.1 {
            completion(true)
            cancelCallbackDelivered.signal()
        }
    }

    func waitUntilCancelCallbackDelivered(timeout: TimeInterval = 2) -> Bool {
        cancelCallbackDelivered.wait(timeout: .now() + timeout) == .success
    }

    func completeFirstSuccessfully(
        presentationOrigin: PresentationOrigin? = nil,
        hardwareSessionID: UInt64 = 99,
        hardwareFirstOutputIdentity: VideoEncodingFrameIdentity? = nil
    ) {
        let item: Pending? = lock.withLock {
            guard !pending.isEmpty else { return nil }
            return pending.removeFirst()
        }
        guard let item else { return }
        item.frame.surfaceLease.release()
        item.completion(.success(makeOutput(
            for: item.frame,
            presentationOrigin: presentationOrigin,
            hardwareSessionID: hardwareSessionID,
            hardwareFirstOutputIdentity: hardwareFirstOutputIdentity
        )))
    }

    func completeFirst(with result: Result<HLSVideoEncodedOutput, VTVideoEncoderFailure>) {
        let item: Pending? = lock.withLock {
            guard !pending.isEmpty else { return nil }
            return pending.removeFirst()
        }
        guard let item else { return }
        item.frame.surfaceLease.release()
        item.completion(result)
    }

    func deliverRetainedLateSuccess() {
        let item = lock.withLock { retainedLate }
        guard let item else { return }
        item.completion(.success(makeOutput(for: item.frame)))
    }

    func completeFirstDelayedSuccessfully() {
        let delivery: (Pending?, (@Sendable (Bool) -> Void)?) = lock.withLock {
            defer { retainedLate = nil }
            let callback = retainedCancelCompletion
            retainedCancelCompletion = nil
            return (retainedLate, callback)
        }
        if let item = delivery.0 {
            item.frame.surfaceLease.release()
            item.completion(.success(makeOutput(for: item.frame)))
        }
        if let callback = delivery.1 {
            callback(true)
            cancelCallbackDelivered.signal()
        }
    }

    func completeFinishSuccessfully(
        encodedFrameCount: UInt64? = nil,
        hardwareSessionID: UInt64 = 99
    ) {
        let delivery: (
            [@Sendable (Result<HLSVideoEncoderFinishReceipt, VTVideoEncoderFailure>) -> Void],
            HLSVideoEncoderFinishReceipt
        )? = lock.withLock {
            guard storedTerminal == nil, let first = submitted.first else { return nil }
            storedTerminal = .finished
            finishedNativeWorkCompleted = true
            let callbacks = finishCompletions
            finishCompletions.removeAll(keepingCapacity: false)
            return (callbacks, HLSVideoEncoderFinishReceipt(
                generation: first.identity.generation,
                encodedFrameCount: encodedFrameCount ?? UInt64(submitted.count),
                hardwareProof: VTHardwareEncoderProof(
                    sessionID: VTCompressionSessionID(rawValue: hardwareSessionID),
                    generation: first.identity.generation,
                    firstOutputIdentity: first.identity,
                    profile: .hevcMain10
                )
            ))
        }
        guard let delivery else { return }
        for callback in delivery.0 { callback(.success(delivery.1)) }
    }

    /// 模拟已向 encoder 注册、但 cancel 后才从硬件返回的 finish success；这不
    /// 改写 fake 的 cancelled terminal，也不让正常 finish API 复活。
    func deliverRetainedLateFinishSuccessfully() {
        let delivery: (
            [@Sendable (Result<HLSVideoEncoderFinishReceipt, VTVideoEncoderFailure>) -> Void],
            HLSVideoEncoderFinishReceipt
        )? = lock.withLock {
            guard let first = submitted.first, !retainedFinishCompletions.isEmpty else { return nil }
            let callbacks = retainedFinishCompletions
            retainedFinishCompletions.removeAll(keepingCapacity: false)
            return (callbacks, HLSVideoEncoderFinishReceipt(
                generation: first.identity.generation,
                encodedFrameCount: UInt64(submitted.count),
                hardwareProof: VTHardwareEncoderProof(
                    sessionID: VTCompressionSessionID(rawValue: 99),
                    generation: first.identity.generation,
                    firstOutputIdentity: first.identity,
                    profile: .hevcMain10
                )
            ))
        }
        guard let delivery else { return }
        for callback in delivery.0 { callback(.success(delivery.1)) }
    }

    private func makeOutput(
        for frame: VideoEncodingFrame,
        presentationOrigin: PresentationOrigin? = nil,
        hardwareSessionID: UInt64 = 99,
        hardwareFirstOutputIdentity: VideoEncodingFrameIdentity? = nil
    ) -> HLSVideoEncodedOutput {
        HLSVideoEncodedOutput(
            sourceIdentity: frame.identity,
            sampleBuffer: Self.makePlaceholderSampleBuffer(),
            presentationOrigin: presentationOrigin ?? frame.presentationOrigin,
            inputFormatSignature: frame.inputFormatSignature,
            hardwareProof: VTHardwareEncoderProof(
                sessionID: VTCompressionSessionID(rawValue: hardwareSessionID),
                generation: frame.identity.generation,
                firstOutputIdentity: hardwareFirstOutputIdentity
                    ?? submittedFrames.first?.identity
                    ?? frame.identity,
                profile: .hevcMain10
            )
        )
    }

    private static func makePlaceholderSampleBuffer() -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        precondition(CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: 1,
            height: 1,
            extensions: nil,
            formatDescriptionOut: &format
        ) == noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            formatDescription: format!,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sample
        ) == noErr)
        return sample!
    }
}

final class BranchLeaseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var acquisitions: [UInt64: Int] = [:]
    private var releases: [UInt64: Int] = [:]
    private var liveCount = 0
    private var maximumStoredLiveCount = 0

    var totalAcquisitionCount: Int { lock.withLock { acquisitions.values.reduce(0, +) } }

    func makeLease(sequenceNumber: UInt64) -> VideoEncodingSurfaceLease {
        lock.withLock {
            acquisitions[sequenceNumber, default: 0] += 1
            liveCount += 1
            maximumStoredLiveCount = max(maximumStoredLiveCount, liveCount)
        }
        return VideoEncodingSurfaceLease { [weak self] in
            self?.lock.withLock {
                self?.releases[sequenceNumber, default: 0] += 1
                self?.liveCount -= 1
            }
        }
    }

    func acquisitionCount(for sequenceNumber: UInt64) -> Int {
        lock.withLock { acquisitions[sequenceNumber, default: 0] }
    }

    func releaseCount(for sequenceNumber: UInt64) -> Int {
        lock.withLock { releases[sequenceNumber, default: 0] }
    }

    var totalReleaseCount: Int {
        lock.withLock { releases.values.reduce(0, +) }
    }

    var maximumLiveCount: Int { lock.withLock { maximumStoredLiveCount } }
}

final class BranchOutputRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [VideoEncodingFrameIdentity] = []
    func record(_ identity: VideoEncodingFrameIdentity) { lock.withLock { stored.append(identity) } }
    var values: [VideoEncodingFrameIdentity] { lock.withLock { stored } }
}

final class BranchFinishRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [
        Result<HLSVideoEncoderFinishReceipt, HLSVideoTranscodeBranchFailure>
    ] = []

    func record(
        _ result: Result<HLSVideoEncoderFinishReceipt, HLSVideoTranscodeBranchFailure>
    ) {
        lock.withLock { stored.append(result) }
    }

    var values: [Result<HLSVideoEncoderFinishReceipt, HLSVideoTranscodeBranchFailure>] {
        lock.withLock { stored }
    }

    var failures: [HLSVideoTranscodeBranchFailure] {
        values.compactMap { result in
            guard case let .failure(failure) = result else { return nil }
            return failure
        }
    }
}

enum OwnerVideoTestSupport {
    static let inputFormat = VideoEncodingInputFormatSignature(
        pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        width: 16,
        height: 16,
        bitDepth: 8,
        range: .video,
        primaries: .bt709,
        transfer: .bt709,
        matrix: .bt709,
        cleanAperture: nil,
        sampleAspectRatio: nil,
        chromaLocation: .init(topField: nil, bottomField: nil),
        masteringDisplayColorVolume: nil,
        contentLightLevelInfo: nil
    )

    static func makeOwner(
        generation: MediaGeneration,
        decoderBox: OwnerDecoderBox,
        transcodeBranch: HLSVideoTranscodeBranch,
        inputAdmission: HLSDataPlaneAdmission? = nil,
        executor: PlaybackSerialExecutor? = nil,
        yadif: any YADIFFrameProcessing = OwnerYADIFProcessor(),
        decoderTransitionDeadline: DispatchTimeInterval = .seconds(5),
        decoderTransitionDeadlineScheduler: VideoPipelineCoordinator.DecoderTransitionDeadlineScheduler? = nil,
        failureSink: @escaping HLSVideoBranch.FailureSink = { _, _ in }
    ) -> HLSVideoBranch {
        HLSVideoBranch(
            executor: executor ?? PlaybackSerialExecutor(label: "org.vplayer.tests.hls-video-owner"),
            decoderFactory: { _, sink in
                let decoder = OwnerVideoDecoder(eventSink: sink)
                decoderBox.decoder = decoder
                return decoder
            },
            passthrough: PassthroughVideoProcessor(),
            yadif: yadif,
            probe: nil,
            initialGeneration: generation,
            transcodeBranch: transcodeBranch,
            inputAdmission: inputAdmission,
            decoderTransitionDeadline: decoderTransitionDeadline,
            decoderTransitionDeadlineScheduler: decoderTransitionDeadlineScheduler,
            failureSink: failureSink
        )
    }

    static func submit(
        _ owner: HLSVideoBranch,
        id: UInt64,
        generation: MediaGeneration,
        expected: Bool
    ) throws {
        let completion = XCTestExpectation(description: "AU \(id) accepted=\(expected)")
        owner.submit(try PlaybackFakeMedia.accessUnit(
            id: id, generation: generation, randomAccess: true
        )) { result in
            XCTAssertEqual(result, expected, "AU \(id) expected=\(expected) actual=\(result)")
            completion.fulfill()
        }
        XCTWaiter().wait(for: [completion], timeout: 2)
    }

    static func submit(
        _ owner: HLSVideoBranch,
        accessUnit: CompressedVideoAccessUnit,
        expected: Bool
    ) throws {
        let completion = XCTestExpectation(description: "AU \(accessUnit.id) accepted=\(expected)")
        owner.submit(accessUnit) { result in
            XCTAssertEqual(result, expected, "AU \(accessUnit.id) expected=\(expected) actual=\(result)")
            completion.fulfill()
        }
        XCTWaiter().wait(for: [completion], timeout: 2)
    }

    static func interlacedAccessUnit(
        id: UInt64,
        generation: MediaGeneration
    ) throws -> CompressedVideoAccessUnit {
        let source = try PlaybackFakeMedia.accessUnit(
            id: id, generation: generation, randomAccess: true
        )
        return try CompressedVideoAccessUnit(
            id: source.id,
            sampleBuffer: source.sampleBuffer,
            generation: source.generation,
            isRandomAccess: source.isRandomAccess,
            randomAccessKind: source.randomAccessKind,
            scanClassification: source.scanClassification,
            parserMetadata: VideoParserMetadata(
                fieldOrder: .tt,
                pictureStructure: .frame,
                isInterlaced: true,
                repeatFirstField: false,
                topFieldFirst: true,
                sourcePTS90k: nil
            ),
            sourceBacking: try XCTUnwrap(source.sourceBacking),
            sourceByteRange: try XCTUnwrap(source.sourceByteRange)
        )
    }

    static func conversionHighWaterHeadroom(
        source: CVPixelBuffer,
        accessUnit: CompressedVideoAccessUnit
    ) throws -> Int {
        let surface = try XCTUnwrap(CVPixelBufferGetIOSurface(source),
                                    "真实 conversion source 必须有 IOSurface backing")
        let inputBytes = IOSurfaceGetAllocSize(surface.takeUnretainedValue())
        let outputLayout = try XCTUnwrap(HLSYADIFOutputAllocator.Layout(source: source))
        let metadataBytes = 4 * HLSDataPlaneAdmission.applicationLeaseOverheadBytes + 3 * 512
        let accessUnitBytes = try XCTUnwrap(accessUnit.sourceByteRange).length
            + HLSDataPlaneAdmission.applicationLeaseOverheadBytes
        let fourNativeCredits = 4 * (inputBytes + 2 * outputLayout.allocationSize + metadataBytes)
        let boundedEncodedMargin = 2 * HLSDataPlaneAdmission.applicationLeaseOverheadBytes
        return fourNativeCredits + accessUnitBytes + boundedEncodedMargin
    }

    static func eventually(
        timeout: TimeInterval = 2,
        _ condition: @escaping () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }
}

final class OwnerDecoderBox: @unchecked Sendable {
    var decoder: OwnerVideoDecoder?
}

final class OwnerFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: YADIFProcessor?
    var processor: YADIFProcessor? { lock.withLock { value } }
    func store(_ processor: YADIFProcessor) { lock.withLock { value = processor } }
}

final class OwnerSurfaceAdmissionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any DecodedVideoSurfaceAdmitting)?
    var provider: (any DecodedVideoSurfaceAdmitting)? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class OwnerWeakReference: @unchecked Sendable {
    weak var value: HLSVideoBranch?
    init(_ value: HLSVideoBranch?) { self.value = value }
}

final class OwnerTransitionDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (@Sendable () -> Void)?

    func install(_ operation: @escaping @Sendable () -> Void) {
        lock.withLock { pending = operation }
    }

    func fire() {
        let operation = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { pending = nil }
            return pending
        }
        operation?()
    }
}

final class OwnerInputCapacityStates: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HLSVideoBranch.InputCapacityState] = []

    var values: [HLSVideoBranch.InputCapacityState] { lock.withLock { storage } }
    func append(_ state: HLSVideoBranch.InputCapacityState) {
        lock.withLock { storage.append(state) }
    }
}

final class OwnerRetirementResults: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Bool] = []
    var values: [Bool] { lock.withLock { storage } }
    func append(_ value: Bool) { lock.withLock { storage.append(value) } }
}

final class OwnerYADIFClock: PlaybackClock, @unchecked Sendable {
    var currentTime: CMTime { .zero }
    func pause() {}
    func anchor(mediaTime _: CMTime, atHostTime _: CMTime, rate _: Float) {}
    func setRate(_: Float) {}
}

final class OwnerVideoDecoder: VideoDecoding, @unchecked Sendable {
    private let eventSink: @Sendable (VideoDecoderEvent) -> Void
    private let lock = NSLock()
    private var storedDecodedAccessUnitIDs: [UInt64] = []
    private var currentIdentity: VideoDecoderEventIdentity?
    private var holdsNextConfiguration = false
    private var heldNaturalDrainToken: VideoDecoderTransitionToken?
    private var heldRetirementToken: VideoDecoderTransitionToken?
    private var holdsNextNaturalDrain = false
    private var holdsNextRetirement = false
    private var storedNaturalDrainTransitionCount = 0
    private var storedEventTimeline: [String] = []
    private var nextDecodeFailure: VideoDecoderFailure?
    private let decodeEntered: DispatchSemaphore?
    private let releaseDecode: DispatchSemaphore?
    private let surfaceAdmission: (any DecodedVideoSurfaceAdmitting)?

    init(
        eventSink: @escaping @Sendable (VideoDecoderEvent) -> Void,
        decodeEntered: DispatchSemaphore? = nil,
        releaseDecode: DispatchSemaphore? = nil,
        surfaceAdmission: (any DecodedVideoSurfaceAdmitting)? = nil
    ) {
        self.eventSink = eventSink
        self.decodeEntered = decodeEntered
        self.releaseDecode = releaseDecode
        self.surfaceAdmission = surfaceAdmission
    }

    var decodedAccessUnitIDs: [UInt64] { lock.withLock { storedDecodedAccessUnitIDs } }
    var naturalDrainTransitionCount: Int { lock.withLock { storedNaturalDrainTransitionCount } }
    var isRetirementHeld: Bool { lock.withLock { heldRetirementToken != nil } }
    var eventTimeline: [String] { lock.withLock { storedEventTimeline } }

    func holdNextConfiguration() { lock.withLock { holdsNextConfiguration = true } }

    func holdNextNaturalDrain() { lock.withLock { holdsNextNaturalDrain = true } }
    func holdNextRetirement() { lock.withLock { holdsNextRetirement = true } }

    func completeRetirement(_ outcome: VideoDecoderTransitionOutcome = .completed) {
        guard let token = lock.withLock({ () -> VideoDecoderTransitionToken? in
            defer { heldRetirementToken = nil }
            return heldRetirementToken
        }) else { return }
        eventSink(.transitionCompleted(token: token, outcome: outcome))
    }

    func completeNaturalDrain() {
        guard let token = lock.withLock({ () -> VideoDecoderTransitionToken? in
            defer { heldNaturalDrainToken = nil }
            return heldNaturalDrainToken
        }) else { return }
        eventSink(.transitionCompleted(token: token, outcome: .completed))
    }

    func transition(_ transition: VideoDecoderTransition) {
        if case let .drainAndInvalidate(token) = transition {
            if lock.withLock({ () -> Bool in
                guard holdsNextRetirement else { return false }
                holdsNextRetirement = false
                heldRetirementToken = token
                return true
            }) { return }
            eventSink(.transitionCompleted(token: token, outcome: .completed))
            return
        }
        if case let .invalidate(token) = transition {
            eventSink(.transitionCompleted(token: token, outcome: .completed))
            return
        }
        if case let .drain(token) = transition {
            lock.withLock {
                storedNaturalDrainTransitionCount += 1
                storedEventTimeline.append("drain")
            }
            if lock.withLock({ () -> Bool in
                guard holdsNextNaturalDrain else { return false }
                holdsNextNaturalDrain = false
                heldNaturalDrainToken = token
                return true
            }) { return }
            eventSink(.transitionCompleted(token: token, outcome: .completed))
            return
        }
        guard case let .configure(token, _, generation) = transition else { return }
        lock.withLock {
            currentIdentity = VideoDecoderEventIdentity(
                generation: generation,
                transitionToken: token
            )
        }
        guard !lock.withLock({
            defer { holdsNextConfiguration = false }
            return holdsNextConfiguration
        }) else { return }
        eventSink(.transitionCompleted(token: token, outcome: .completed))
    }

    func failPendingConfiguration() {
        guard let identity = lock.withLock({ currentIdentity }) else { return }
        eventSink(.transitionCompleted(
            token: identity.transitionToken,
            outcome: .failed(.malfunction(-1))
        ))
    }

    func completePendingConfiguration() {
        guard let identity = lock.withLock({ currentIdentity }) else { return }
        eventSink(.transitionCompleted(token: identity.transitionToken, outcome: .completed))
    }

    func failNextDecode(with failure: VideoDecoderFailure) {
        lock.withLock { nextDecodeFailure = failure }
    }

    func decode(_ accessUnit: CompressedVideoAccessUnit, flags _: VTDecodeFrameFlags) throws {
        if let failure = lock.withLock({ () -> VideoDecoderFailure? in
            defer { nextDecodeFailure = nil }
            return nextDecodeFailure
        }) {
            throw failure
        }
        lock.withLock {
            storedDecodedAccessUnitIDs.append(accessUnit.id)
            storedEventTimeline.append("decode:\(accessUnit.id)")
        }
        decodeEntered?.signal()
        releaseDecode?.wait()
    }

    func emit(_ frame: DecodedVideoFrame) {
        guard let identity = lock.withLock({ currentIdentity }) else { return }
        eventSink(.frame(frame, identity: identity))
        complete(frame.accessUnitID)
    }

    func emitFrame(_ frame: DecodedVideoFrame) {
        guard let identity = lock.withLock({ currentIdentity }) else { return }
        let credited = DecodedVideoFrame(
            accessUnitID: frame.accessUnitID, pixelBuffer: frame.pixelBuffer,
            presentationTimeStamp: frame.presentationTimeStamp, duration: frame.duration,
            generation: frame.generation, parserMetadata: frame.parserMetadata,
            formatMetadata: frame.formatMetadata,
            retentionTail: surfaceAdmission?.admitSurface(pixelBuffer: frame.pixelBuffer)
        )
        eventSink(.frame(credited, identity: identity))
    }

    func complete(_ accessUnitID: UInt64) {
        guard let identity = lock.withLock({ currentIdentity }) else { return }
        eventSink(.submissionCompleted(
            accessUnitID: accessUnitID,
            identity: identity,
            disposition: .produced
        ))
    }

    func emitFatal(_ failure: VideoDecoderFailure) {
        guard let identity = lock.withLock({ currentIdentity }) else { return }
        eventSink(.fatalFailure(failure, identity: identity))
    }

    func complete(id: UInt64) {
        guard let identity = lock.withLock({ currentIdentity }) else { return }
        eventSink(.submissionCompleted(accessUnitID: id, identity: identity, disposition: .cancelled))
    }
}

final class OwnerYADIFProcessor: YADIFFrameProcessing, @unchecked Sendable {
    private struct Pending: @unchecked Sendable {
        let normalized: NormalizedDecodedFrame
        let order: ResolvedFieldOrder
        let completion: @Sendable (VideoProcessingResult) -> Void
    }
    private let lock = NSLock()
    private var pending: [Pending] = []
    private var storedDrainCallCount = 0
    let requiredInputFrameCount = 3
    var pendingCount: Int { lock.withLock { pending.count } }
    var drainCallCount: Int { lock.withLock { storedDrainCallCount } }
    func reset(to _: MediaGeneration) { lock.withLock { pending.removeAll(keepingCapacity: false) } }
    func submit(
        normalized: NormalizedDecodedFrame,
        order: ResolvedFieldOrder,
        discontinuity _: Bool,
        completion: @escaping @Sendable (VideoProcessingResult) -> Void
    ) { lock.withLock { pending.append(.init(normalized: normalized, order: order, completion: completion)) } }
    func drain(completion: @escaping @Sendable () -> Void) {
        lock.withLock { storedDrainCallCount += 1 }
        completion()
    }
    func completeFirstWithTwoFields() {
        guard let item = lock.withLock({ pending.isEmpty ? nil : pending.removeFirst() }) else { return }
        let frame = item.normalized.frame
        let first = VideoPresentationFrame(
            pixelBuffer: frame.pixelBuffer, presentationTimeStamp: item.normalized.presentationTimeStamp,
            duration: item.normalized.fieldDuration, generation: frame.generation,
            sequenceNumber: frame.accessUnitID * 2, sourceAccessUnitID: frame.accessUnitID,
            formatMetadata: frame.formatMetadata
        )
        let second = VideoPresentationFrame(
            pixelBuffer: frame.pixelBuffer,
            presentationTimeStamp: CMTimeAdd(item.normalized.presentationTimeStamp, item.normalized.fieldDuration),
            duration: item.normalized.fieldDuration, generation: frame.generation,
            sequenceNumber: frame.accessUnitID * 2 + 1, sourceAccessUnitID: frame.accessUnitID,
            formatMetadata: frame.formatMetadata
        )
        let opposite: FieldParity = item.order.parity == .top ? .bottom : .top
        item.completion(.produced(.init(
            first: .init(frame: first, origin: .metalYADIF(field: item.order.parity), resolvedFieldOrder: item.order),
            remaining: [.init(frame: second, origin: .metalYADIF(field: opposite), resolvedFieldOrder: item.order)]
        )))
    }
}

final class OwnerRetryingYADIFProcessor: YADIFFrameProcessing, @unchecked Sendable {
    private let lock = NSLock()
    private var retrying = true
    private var releaseSink: (@Sendable () -> Void)?
    private var submitted: [UInt64] = []
    private var submittedSourcePTS: [CMTime] = []
    private var submittedPTS: [CMTime] = []
    var submittedAccessUnitIDs: [UInt64] { lock.withLock { submitted } }
    var submittedSourcePresentationTimes: [CMTime] { lock.withLock { submittedSourcePTS } }
    var submittedPresentationTimes: [CMTime] { lock.withLock { submittedPTS } }
    func reset(to _: MediaGeneration) {}
    func submit(normalized: NormalizedDecodedFrame, order _: ResolvedFieldOrder,
                discontinuity _: Bool,
                completion _: @escaping @Sendable (VideoProcessingResult) -> Void) {
        lock.withLock {
            submitted.append(normalized.frame.accessUnitID)
            submittedSourcePTS.append(normalized.frame.presentationTimeStamp)
            submittedPTS.append(normalized.presentationTimeStamp)
        }
    }
    func trySubmit(normalized: NormalizedDecodedFrame, order: ResolvedFieldOrder,
                   discontinuity: Bool,
                   completion: @escaping @Sendable (VideoProcessingResult) -> Void) -> YADIFFrameAdmission {
        if lock.withLock({ retrying }) { return .retry }
        submit(normalized: normalized, order: order, discontinuity: discontinuity, completion: completion)
        return .accepted
    }
    func installCapacityReleaseSink(_ sink: @escaping @Sendable () -> Void) {
        lock.withLock { releaseSink = sink }
    }
    func drain(completion: @escaping @Sendable () -> Void) { completion() }
    func releaseOne() {
        let sink = lock.withLock { () -> (@Sendable () -> Void)? in
            retrying = false
            return releaseSink
        }
        sink?()
    }
}
