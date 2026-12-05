// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

final class VTVideoEncoderLifecycleTests: VTVideoEncoderTestCase {
    func testCompressedCopyFailurePreservesOriginalErrorInsteadOfSyntheticCallbackStatus() throws {
        let api = FakeVTCompressionAPI()
        api.synchronousOutput = .success(sampleBuffer: try makeCompressedSampleBuffer())
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 1,
            applicationLedger: ledger)
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        let completion = expectation(description: "保留 compressed copy 首错")
        encoder.encode(frame: try makeFrame(id: 1)) { result in
            guard case .failure(let failure) = result else {
                XCTFail("超过复制容量的 native 输出必须失败")
                completion.fulfill()
                return
            }
            let description = String(reflecting: failure)
            XCTAssertTrue(description.contains("PlaybackCoreError"), description)
            XCTAssertTrue(description.contains("videoDecode"), description)
            XCTAssertTrue(description.contains(String(SampleBufferBuilder.invalidDataErrorCode)), description)
            completion.fulfill()
        }
        wait(for: [completion], timeout: 2)
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testSynchronousNativeOutputIsCopiedBeforeWorkQueuePublication() throws {
        let api = FakeVTCompressionAPI()
        api.synchronousOutput = .success(sampleBuffer: try makeCompressedSampleBuffer())
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(
            maximumPayloadBytes: 4_096,
            applicationLedger: ledger
        )
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        let captureCharge = VTEncoderLockedCounter()
        api.synchronousOutputDelivered = { if ledger.chargedBytes > 0 { captureCharge.increment() } }
        let completion = expectation(description: "owned compressed output")
        encoder.encode(frame: try makeFrame(id: 1)) { result in
            guard case let .success(output) = result else {
                XCTFail("同步 native output 应在首次 capture 时复制")
                return
            }
            XCTAssertTrue(CMSampleBufferDataIsReady(output.sampleBuffer))
            XCTAssertGreaterThan(ledger.chargedBytes, 0)
            completion.fulfill()
        }
        wait(for: [completion], timeout: 2)
        XCTAssertEqual(captureCharge.value, 1,
                       "native encode 返回前的同步 callback 已首次捕获并收费")
    }

    func testAsynchronousNativeOutputIsCopiedBeforePublication() throws {
        let api = FakeVTCompressionAPI()
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, applicationLedger: ledger)
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        let completion = expectation(description: "异步 owned compressed output")
        encoder.encode(frame: try makeFrame(id: 1)) { result in
            guard case .success = result else { return XCTFail("异步输出必须复制") }
            XCTAssertGreaterThan(ledger.chargedBytes, 0)
            completion.fulfill()
        }
        api.drain()
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
        wait(for: [completion], timeout: 2)
    }

    func testDroppedCallbackWithSamplePreservesNativeFlagsWithoutCopying() throws {
        let api = FakeVTCompressionAPI()
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, applicationLedger: ledger)
        api.synchronousOutput = .init(status: noErr, infoFlags: [.frameDropped],
                                      sampleBuffer: try makeCompressedSampleBuffer())
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        let completion = expectation(description: "dropped")
        encoder.encode(frame: try makeFrame(id: 1)) { result in
            guard case let .failure(failure) = result else {
                return XCTFail("frameDropped 不得变成 success")
            }
            XCTAssertEqual(failure, .frameDropped)
            completion.fulfill()
        }
        wait(for: [completion], timeout: 2)
        XCTAssertEqual(encoder.terminal, .failed(.frameDropped))
        XCTAssertEqual(ledger.chargedBytes, 0, "原生 frameDropped 不能被 copy 成 success")
    }

    func testRepeatedCallbackClaimsOnlyOneOutputBeforeCopying() throws {
        let api = FakeVTCompressionAPI()
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, applicationLedger: ledger)
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1)) { recorder.record($0) }
        api.drain()
        let sample = try makeCompressedSampleBuffer()
        api.deliverFirst(.success(sampleBuffer: sample), retainingCallback: true)
        api.redeliverRetained(.success(sampleBuffer: sample))
        api.drain()
        XCTAssertEqual(recorder.successes.count, 1)
        guard let owned = recorder.successes.first else { return }
        XCTAssertEqual(ledger.chargedBytes,
                       CMSampleBufferGetTotalSampleSize(owned.sampleBuffer) +
                           HLSOwnedBlockAdmission.fixedOwnerMetadataBytes)
    }

    func testCancelWakesBlockedCompressedCopyBeforeNativeInvalidate() throws {
        let api = FakeVTCompressionAPI()
        api.holdNextInvalidate()
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, capacity: 1,
                                               applicationLedger: ledger)
        var retained: CMSampleBuffer? = try SampleBufferBuilder.copyHLSOwnedCompressedVideoSample(
            makeCompressedSampleBuffer(), ownership: ownership)
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        encoder.encode(frame: try makeFrame(id: 1)) { _ in }
        api.drain()
        let blockedOutput = TestCMSampleBufferBox(try makeCompressedSampleBuffer())
        DispatchQueue.global().async {
            api.deliverFirst(.success(sampleBuffer: blockedOutput.value))
        }
        XCTAssertTrue(ownership.compressedOutputBlockAdmission.waitUntilWaitingCount(1))
        let receipt = CancellationReceiptRecorder()
        encoder.cancel { receipt.record($0) }
        XCTAssertTrue(api.waitUntilInvalidateEntered())
        api.releaseHeldInvalidate()
        api.drain()
        XCTAssertEqual(receipt.value, true)
        XCTAssertEqual(api.snapshot.invalidatedSessionIDs.count, 1)
        withExtendedLifetime(retained) {}
        retained = nil
    }

    func testConcurrentClaimWaitingForCopyPublishesAfterEncodeReturns() throws {
        let api = FakeVTCompressionAPI()
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, capacity: 1,
                                               applicationLedger: ledger)
        var retained: CMSampleBuffer? = try SampleBufferBuilder.copyHLSOwnedCompressedVideoSample(
            makeCompressedSampleBuffer(), ownership: ownership)
        api.concurrentOutputBeforeEncodeReturn = .success(sampleBuffer: try makeCompressedSampleBuffer())
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        let completion = expectation(description: "concurrent callback must publish once")
        encoder.encode(frame: try makeFrame(id: 1)) { result in
            guard case .success = result else { return XCTFail("copy 解锁后唯一输出必须发布") }
            completion.fulfill()
        }
        XCTAssertTrue(ownership.compressedOutputBlockAdmission.waitUntilWaitingCount(1))
        api.drain() // encode 已返回并关闭 synchronous submission，callback 仍在 copy wait。
        withExtendedLifetime(retained) {}
        retained = nil
        wait(for: [completion], timeout: 2)
    }

    func testCancelledLateNativeSampleIsNotPublishedOrBorrowed() throws {
        let api = FakeVTCompressionAPI()
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, applicationLedger: ledger)
        let encoder = try makeEncoder(api: api, compressedOutputOwnership: ownership)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1)) { recorder.record($0) }
        api.drain()
        let cancelled = expectation(description: "cancelled")
        encoder.cancel { _ in cancelled.fulfill() }
        wait(for: [cancelled], timeout: 2)
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
        api.drain()
        XCTAssertTrue(recorder.successes.isEmpty)
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testOwnedCompressedCopyPreservesTimingFormatAndSampleAttachments() throws {
        let source = try makeCompressedSampleBuffer(pts: CMTime(value: 9, timescale: 50),
                                                    dts: CMTime(value: 7, timescale: 50), notSync: true)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(source, createIfNecessary: true))
        let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(CFArrayGetValueAtIndex(attachments, 0)!).takeUnretainedValue()
        CFDictionarySetValue(dictionary,
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        let nalType = NSNumber(value: 19)
        CFDictionarySetValue(dictionary,
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_HEVCSyncSampleNALUnitType).toOpaque(),
                             Unmanaged.passUnretained(nalType).toOpaque())
        CMSetAttachment(source,
                        key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
                        value: kCFBooleanTrue,
                        attachmentMode: kCMAttachmentMode_ShouldPropagate)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let copy = try SampleBufferBuilder.copyHLSOwnedCompressedVideoSample(
            source, ownership: .init(maximumPayloadBytes: 4_096, applicationLedger: ledger))
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(copy), CMSampleBufferGetPresentationTimeStamp(source))
        XCTAssertEqual(CMSampleBufferGetDecodeTimeStamp(copy), CMSampleBufferGetDecodeTimeStamp(source))
        XCTAssertEqual(CMSampleBufferGetDuration(copy), CMSampleBufferGetDuration(source))
        XCTAssertTrue(CFEqual(
            try XCTUnwrap(CMSampleBufferGetFormatDescription(copy)),
            try XCTUnwrap(CMSampleBufferGetFormatDescription(source))
        ))
        let copied = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: false))
        let copiedDictionary = Unmanaged<CFDictionary>.fromOpaque(CFArrayGetValueAtIndex(copied, 0)!).takeUnretainedValue()
        XCTAssertNotNil(CFDictionaryGetValue(copiedDictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()))
        XCTAssertNotNil(CFDictionaryGetValue(copiedDictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()))
        XCTAssertNotNil(CFDictionaryGetValue(copiedDictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_HEVCSyncSampleNALUnitType).toOpaque()))
        XCTAssertNotNil(CMGetAttachment(copy,
                                        key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
                                        attachmentModeOut: nil))
    }

    func testOwnedCompressedCopyPreservesHEVCTemporalLevelInfoAfterSourceRelease() throws {
        var source: CMSampleBuffer? = try makeCompressedSampleBuffer(profile: .hevcMain)
        let expected = makeHEVCTemporalLevelInfo(compatibilityBytes: 4, constraintBytes: 6)
        try setHEVCTemporalLevelInfo(expected, on: try XCTUnwrap(source))
        let ledger = HLSDeliveryApplicationChargeLedger()
        let copy = try SampleBufferBuilder.copyHLSOwnedCompressedVideoSample(
            try XCTUnwrap(source), ownership: .init(maximumPayloadBytes: 4_096, applicationLedger: ledger))
        source = nil
        let dictionary = try temporalLevelInfo(from: copy)
        XCTAssertEqual(dictionary["temporal"] as? NSNumber, 3)
        XCTAssertEqual(dictionary["profileSpace"] as? NSNumber, 1)
        XCTAssertEqual(dictionary["tier"] as? NSNumber, 1)
        XCTAssertEqual(dictionary["profile"] as? NSNumber, 2)
        XCTAssertEqual(dictionary["level"] as? NSNumber, 5)
        XCTAssertEqual(
            dictionary["compatibility"] as? Data,
            try XCTUnwrap(expected["compatibility"] as? Data)
        )
        XCTAssertEqual(
            dictionary["constraint"] as? Data,
            try XCTUnwrap(expected["constraint"] as? Data)
        )
        XCTAssertGreaterThan(ledger.chargedBytes, CMSampleBufferGetTotalSampleSize(copy) + HLSOwnedBlockAdmission.fixedOwnerMetadataBytes)
    }

    func testOwnedCompressedCopyRejectsMalformedHEVCTemporalLevelInfoBeforeCopying() throws {
        let source = try makeCompressedSampleBuffer(profile: .hevcMain)
        try setHEVCTemporalLevelInfo(makeHEVCTemporalLevelInfo(compatibilityBytes: 5, constraintBytes: 6), on: source)
        XCTAssertThrowsError(try SampleBufferBuilder.copyHLSOwnedCompressedVideoSample(
            source, ownership: .init(maximumPayloadBytes: 4_096, applicationLedger: .init())))
    }

    func testOwnedCompressedCopyKeepsChargeUntilLastIndependentSampleAliasReleases() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, applicationLedger: ledger)
        var alias: CMSampleBuffer? = try SampleBufferBuilder.copyHLSOwnedCompressedVideoSample(
            makeCompressedSampleBuffer(), ownership: ownership)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        withExtendedLifetime(alias) {}
        alias = nil
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testOwnedCompressedCopyRejectsUnknownLargeAttachmentBeforeCopying() throws {
        let source = try makeCompressedSampleBuffer()
        CMSetAttachment(source,
                        key: "org.vplayer.tests.unbounded-attachment" as CFString,
                        value: Data(repeating: 0xA5, count: 8 * 1_024) as CFData,
                        attachmentMode: kCMAttachmentMode_ShouldPropagate)
        let ledger = HLSDeliveryApplicationChargeLedger()
        XCTAssertThrowsError(try SampleBufferBuilder.copyHLSOwnedCompressedVideoSample(
            source, ownership: .init(maximumPayloadBytes: 4_096, applicationLedger: ledger)
        ))
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testUnsupportedMandatoryClosedGOPPropertyRejectsBothCodecsWithExactNativeFailure() {
        // Removing the mandatory-property guard would construct an encoder here,
        // losing both the native diagnostic and the closed-GOP requirement.
        let api = FakeVTCompressionAPI()
        let key = kVTCompressionPropertyKey_AllowOpenGOP as String
        api.unsupportedPropertyKeys = [key]

        XCTAssertThrowsError(try makeEncoder(api: api)) { error in
            XCTAssertEqual(error as? VTVideoEncoderFailure,
                           .propertySet(key, kVTPropertyNotSupportedErr))
        }
        let snapshot = api.snapshot
        XCTAssertEqual(snapshot.creates.map(\.codecType), [
            kCMVideoCodecType_H264, kCMVideoCodecType_HEVC,
        ])
        XCTAssertEqual(snapshot.sets.filter { $0.key == key }.map(\.value), [
            .boolean(false), .boolean(false),
        ])
        XCTAssertEqual(snapshot.invalidatedSessionIDs.map(\.rawValue), [1, 2])
        XCTAssertEqual(snapshot.hardwareCopyCount, 0,
                       "Rejected configuration must never issue a hardware proof")
        XCTAssertTrue(snapshot.encodes.isEmpty)
    }

    #if os(tvOS) && targetEnvironment(simulator)

    func testSimulatorRejectsMeasuredUnsupportedNativeClosedGOPPropertyWithExactFailure() throws {
        let format = makeFormat(width: 1_280, height: 720)
        let bitrate = try VTVideoBitratePolicy.freeze(
            firstTwoSecondsByteCount: 100,
            width: format.width, height: format.height,
            bitDepth: format.bitDepth, dynamicRange: format.dynamicRange)
        let configuration = VTVideoEncoderConfiguration(
            generation: MediaGeneration(rawValue: 22_002),
            inputFormat: format,
            frameRate: try XCTUnwrap(MediaRational(num: 30, den: 1)),
            bitrate: bitrate,
            maximumPendingFrameCount: 4
        )
        let matches = simulatorMatchesMeasuredUnsupportedCapabilities(configuration)
        XCTAssertTrue(matches,
                      "Native capabilities differ from the measured tvOS 27 simulator condition; do not classify an unknown failure as an unsupported environment")
        guard matches else { return }
        var unexpected: VTVideoEncoder?
        defer { unexpected?.cancel() }
        XCTAssertThrowsError(unexpected = try VTVideoEncoder(configuration: configuration)) { error in
            XCTAssertEqual(error as? VTVideoEncoderFailure, .propertySet(
                kVTCompressionPropertyKey_AllowOpenGOP as String,
                kVTPropertyNotSupportedErr
            ))
        }
        XCTAssertNil(unexpected, "Rejected native configuration must not construct an encoder")
    }
    #endif

    func testRealSystemVTCompressionCreatesPreparesAndReturnsHardwareFirstOutput()
        async throws {
        let format = makeFormat(width: 1_280, height: 720)
        let bitrate = try VTVideoBitratePolicy.freeze(
            firstTwoSecondsByteCount: 100,
            width: format.width,
            height: format.height,
            bitDepth: format.bitDepth,
            dynamicRange: format.dynamicRange)
        let generation = MediaGeneration(rawValue: 22_001)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let configuration = VTVideoEncoderConfiguration(
            generation: generation,
            inputFormat: format,
            frameRate: try XCTUnwrap(MediaRational(num: 30, den: 1)),
            bitrate: bitrate,
            maximumPendingFrameCount: 4
        )
        try requireNativeHardwareFirstOutputCapabilities(configuration)
        let encoder = try VTVideoEncoder(configuration: configuration,
                                        compressedOutputOwnership: .init(
            maximumPayloadBytes: 64 * 1_024 * 1_024,
            capacity: 4,
            maximumRetainedBytes: 64 * 1_024 * 1_024,
            applicationLedger: ledger
        ))
        let pixelBuffer = try makePixelBuffer(format: format)
        let identity = VideoEncodingFrameIdentity(
            generation: generation, accessUnitID: 1, sequenceNumber: 1)
        let frame = try VideoEncodingFrame(
            identity: identity,
            pixelBuffer: pixelBuffer,
            surfaceLease: VideoEncodingSurfaceLease {},
            presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 30),
            presentationOrigin: .raw,
            reliableFieldOrder: nil,
            inputFormatSignature: format)
        let output: HLSVideoEncodedOutput = try await withCheckedThrowingContinuation {
            continuation in
            encoder.encode(frame: frame) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(output.sourceIdentity, identity)
        XCTAssertEqual(output.hardwareProof.generation, generation)
        XCTAssertEqual(output.hardwareProof.firstOutputIdentity, identity)
        XCTAssertEqual(output.hardwareProof.profile, encoder.selectedProfile)
        XCTAssertTrue(CMSampleBufferDataIsReady(output.sampleBuffer))
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "真实 SystemVT 入口必须消费同一 HLS ownership")
        let finish: HLSVideoEncoderFinishReceipt = try await withCheckedThrowingContinuation {
            continuation in
            encoder.finish { continuation.resume(with: $0) }
        }
        XCTAssertEqual(finish.encodedFrameCount, 1)
        XCTAssertEqual(finish.hardwareProof, output.hardwareProof)
    }

    func testSurfaceLeaseReleasesExactlyOnceAcrossExplicitReleaseAndDeinit() {
        let counter = VTEncoderLockedCounter()
        var lease: VideoEncodingSurfaceLease? = VideoEncodingSurfaceLease {
            counter.increment()
        }

        lease?.release()
        lease?.release()
        lease = nil

        XCTAssertEqual(counter.value, 1)
    }

    func testSessionConfigurationContainsHardwareRealtimeClosedGOPBitrateAndMetadata() throws {
        let mastering = Data((0..<24).map(UInt8.init))
        let light = Data([0, 1, 2, 3])
        let api = FakeVTCompressionAPI()
        _ = try makeEncoder(
            api: api,
            format: makeFormat(
                pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                width: 3_840,
                height: 2_160,
                transfer: .hlg,
                cleanAperture: makeCleanAperture(),
                sampleAspectRatio: MediaRational(num: 4, den: 3),
                masteringDisplay: mastering,
                contentLightLevel: light
            ),
            frameRate: try XCTUnwrap(MediaRational(num: 60_000, den: 1_001))
        )

        let snapshot = api.snapshot
        XCTAssertEqual(
            snapshot.creates.first?.encoderSpecification[
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String
            ],
            .boolean(true)
        )
        let values = Dictionary(uniqueKeysWithValues: snapshot.sets.map { ($0.key, $0.value) })
        XCTAssertEqual(values[kVTCompressionPropertyKey_RealTime as String], .boolean(true))
        XCTAssertEqual(values[kVTCompressionPropertyKey_ExpectedFrameRate as String], .rational(60_000, 1_001))
        XCTAssertEqual(values[kVTCompressionPropertyKey_AllowFrameReordering as String], .boolean(false))
        XCTAssertEqual(values[kVTCompressionPropertyKey_AllowOpenGOP as String], .boolean(false))
        XCTAssertEqual(values[kVTCompressionPropertyKey_MaxKeyFrameInterval as String], .signed(60))
        XCTAssertEqual(values[kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration as String], .rational(1, 1))
        XCTAssertEqual(values[kVTCompressionPropertyKey_FieldCount as String], .signed(1))
        XCTAssertEqual(values[kVTCompressionPropertyKey_AverageBitRate as String], .unsigned(45_000_000))
        XCTAssertEqual(values[kVTCompressionPropertyKey_DataRateLimits as String], .array([
            .unsigned(8_437_500), .signed(1),
        ]))
        XCTAssertEqual(values[kVTCompressionPropertyKey_MasteringDisplayColorVolume as String], .data(mastering))
        XCTAssertEqual(values[kVTCompressionPropertyKey_ContentLightLevelInfo as String], .data(light))
        XCTAssertEqual(values[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String], .string(
            kVTHDRMetadataInsertionMode_Auto as String
        ))
        XCTAssertEqual(values[kVTCompressionPropertyKey_PixelAspectRatio as String], .dictionary([
            kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String: .signed(4),
            kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String: .signed(3),
        ]))
        XCTAssertNotNil(values[kVTCompressionPropertyKey_CleanAperture as String])
    }

    func testH264FallsBackOnlyBeforeSubmissionWhenCreatePrepareOrHardwareProbeFails() throws {
        for failure in [FallbackFailure.create, .prepare, .hardware] {
            let api = FakeVTCompressionAPI()
            switch failure {
            case .create:
                api.createStatuses = [kVTVideoEncoderNotAvailableNowErr, noErr]
            case .prepare:
                api.prepareStatuses = [kVTVideoEncoderMalfunctionErr, noErr]
            case .hardware:
                api.hardwareResults = [.init(status: noErr, value: .boolean(false)), .hardware]
            }

            let encoder = try makeEncoder(api: api)
            XCTAssertEqual(encoder.selectedProfile, .hevcMain)
            XCTAssertEqual(api.snapshot.creates.map(\.codecType), [
                kCMVideoCodecType_H264, kCMVideoCodecType_HEVC,
            ])
            XCTAssertEqual(
                api.snapshot.invalidatedSessionIDs.count,
                failure == .create ? 0 : 1
            )
            encoder.cancel()
            api.drain()
        }
    }

    func testFirstOutputIsWithheldUntilSyncSampleAndSecondHardwareProbeSucceed() throws {
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api)
        let recorder = EncodingRecorder()
        let leaseCounter = VTEncoderLockedCounter()
        encoder.encode(frame: try makeFrame(id: 1, leaseCounter: leaseCounter)) {
            recorder.record($0)
        }
        api.drain()

        XCTAssertTrue(recorder.results.isEmpty)
        XCTAssertEqual(leaseCounter.value, 0)
        XCTAssertEqual(api.snapshot.hardwareCopyCount, 1)

        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
        api.drain()

        XCTAssertEqual(recorder.successes.map(\.sourceIdentity.accessUnitID), [1])
        XCTAssertEqual(leaseCounter.value, 1)
        XCTAssertEqual(api.snapshot.hardwareCopyCount, 2)
        XCTAssertNotNil(recorder.successes.first?.hardwareProof)
    }

    func testFirstDroppedNonSyncOrHardwareLostOutputFailsTerminallyWithoutPublishing() throws {
        let cases: [VTCompressionOutput] = [
            .init(status: noErr, infoFlags: [.frameDropped], sampleBuffer: nil),
            .init(status: noErr, infoFlags: [], sampleBuffer: try makeCompressedSampleBuffer(notSync: true)),
        ]
        for output in cases {
            let api = FakeVTCompressionAPI()
            api.hardwareResults = [.hardware, .hardware]
            let encoder = try makeEncoder(api: api)
            let recorder = EncodingRecorder()
            encoder.encode(frame: try makeFrame(id: 1)) { recorder.record($0) }
            api.drain()
            api.deliverFirst(output)
            api.drain()
            XCTAssertTrue(recorder.successes.isEmpty)
            guard case .failed = encoder.terminal else {
                return XCTFail("首个无效输出必须进入失败终态")
            }
        }

        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .init(status: noErr, value: .boolean(false))]
        let encoder = try makeEncoder(api: api)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1)) { recorder.record($0) }
        api.drain()
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
        api.drain()
        XCTAssertTrue(recorder.successes.isEmpty)
        XCTAssertEqual(encoder.terminal, .failed(.hardwareEncoderNotActive))
    }

    func testSynchronousCallbackImmediateStatusFailureAndDuplicateCallbackReleaseOnce() throws {
        do {
            let api = FakeVTCompressionAPI()
            api.hardwareResults = [.hardware, .hardware]
            api.synchronousOutput = .success(sampleBuffer: try makeCompressedSampleBuffer())
            let encoder = try makeEncoder(api: api)
            let recorder = EncodingRecorder()
            let leaseCounter = VTEncoderLockedCounter()
            encoder.encode(frame: try makeFrame(id: 1, leaseCounter: leaseCounter)) {
                recorder.record($0)
            }
            api.drain()
            XCTAssertEqual(recorder.successes.count, 1)
            XCTAssertEqual(leaseCounter.value, 1)
        }

        do {
            let api = FakeVTCompressionAPI()
            api.encodeStatuses = [kVTVideoEncoderMalfunctionErr]
            let encoder = try makeEncoder(api: api)
            let recorder = EncodingRecorder()
            let leaseCounter = VTEncoderLockedCounter()
            encoder.encode(frame: try makeFrame(id: 1, leaseCounter: leaseCounter)) {
                recorder.record($0)
            }
            api.drain()
            XCTAssertEqual(recorder.failures, [.encode(kVTVideoEncoderMalfunctionErr)])
            XCTAssertEqual(leaseCounter.value, 1)
        }

        do {
            let api = FakeVTCompressionAPI()
            api.hardwareResults = [.hardware, .hardware]
            let encoder = try makeEncoder(api: api)
            let recorder = EncodingRecorder()
            let leaseCounter = VTEncoderLockedCounter()
            encoder.encode(frame: try makeFrame(id: 1, leaseCounter: leaseCounter)) {
                recorder.record($0)
            }
            api.drain()
            let output = VTCompressionOutput.success(
                sampleBuffer: try makeCompressedSampleBuffer()
            )
            api.deliverFirst(output, retainingCallback: true)
            api.drain()
            api.redeliverRetained(output)
            api.drain()
            XCTAssertEqual(recorder.results.count, 1)
            XCTAssertEqual(leaseCounter.value, 1)
        }
    }

    func testSlowFirstCallbackKeepsBothFieldsSubmittedToHardwareConcurrently() throws {
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api)
        let recorder = EncodingRecorder()
        let firstLease = VTEncoderLockedCounter()
        let secondLease = VTEncoderLockedCounter()
        encoder.encode(frame: try makeFrame(
            id: 1,
            sequence: 1,
            origin: .metalYADIF(field: .top),
            reliableOrder: .init(parity: .top, confidence: .signaled, source: .parser),
            leaseCounter: firstLease
        )) { recorder.record($0) }
        encoder.encode(frame: try makeFrame(
            id: 1,
            sequence: 2,
            pts: CMTime(value: 1, timescale: 50),
            origin: .metalYADIF(field: .bottom),
            reliableOrder: .init(parity: .top, confidence: .signaled, source: .parser),
            leaseCounter: secondLease
        )) { recorder.record($0) }
        api.drain()

        XCTAssertEqual(
            api.snapshot.encodes.map(\.sequenceNumber),
            [1, 2],
            "25i→50p 必须让两个场同时在 VT 编码流水线中，不能每个 callback 串行一场"
        )
        XCTAssertEqual(firstLease.value, 0)
        XCTAssertEqual(secondLease.value, 0)

        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
        api.drain()
        XCTAssertEqual(api.snapshot.encodes.map(\.sequenceNumber), [1, 2])
        XCTAssertEqual(firstLease.value, 1)
        XCTAssertEqual(secondLease.value, 0)

        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            pts: CMTime(value: 1, timescale: 50)
        )))
        api.drain()
        XCTAssertEqual(recorder.successes.map(\.sourceIdentity.sequenceNumber), [1, 2])
        XCTAssertEqual(secondLease.value, 1)
    }

    func testBackpressureRejectsOnlyNewFrameAndDrainsAcceptedFieldPair() throws {
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api, maximumPendingFrameCount: 2)
        let accepted = EncodingRecorder()
        let rejected = EncodingRecorder()
        let firstLease = VTEncoderLockedCounter()
        let secondLease = VTEncoderLockedCounter()
        let rejectedLease = VTEncoderLockedCounter()

        encoder.encode(frame: try makeFrame(
            id: 1,
            sequence: 1,
            origin: .metalYADIF(field: .top),
            reliableOrder: .init(parity: .top, confidence: .signaled, source: .parser),
            leaseCounter: firstLease
        )) { accepted.record($0) }
        encoder.encode(frame: try makeFrame(
            id: 1,
            sequence: 2,
            pts: CMTime(value: 1, timescale: 50),
            origin: .metalYADIF(field: .bottom),
            reliableOrder: .init(parity: .top, confidence: .signaled, source: .parser),
            leaseCounter: secondLease
        )) { accepted.record($0) }
        encoder.encode(frame: try makeFrame(
            id: 2,
            sequence: 3,
            pts: CMTime(value: 2, timescale: 50),
            leaseCounter: rejectedLease
        )) { rejected.record($0) }
        api.drain()

        XCTAssertEqual(rejected.failures, [.backpressureExceeded])
        XCTAssertNil(encoder.terminal)
        XCTAssertEqual(firstLease.value, 0)
        XCTAssertEqual(secondLease.value, 0)
        XCTAssertEqual(rejectedLease.value, 1)

        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
        api.drain()
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            pts: CMTime(value: 1, timescale: 50)
        )))
        api.drain()

        XCTAssertEqual(accepted.successes.map(\.sourceIdentity.sequenceNumber), [1, 2])
        XCTAssertEqual(firstLease.value, 1)
        XCTAssertEqual(secondLease.value, 1)
        XCTAssertNil(encoder.terminal)
    }

    func testDroppingLastEncoderReferenceKeepsSurfaceLeaseUntilNativeCallback() throws {
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let leaseCounter = VTEncoderLockedCounter()
        var encoder: VTVideoEncoder? = try makeEncoder(api: api)
        encoder?.encode(frame: try makeFrame(id: 1, leaseCounter: leaseCounter)) { _ in }
        api.drain()

        encoder = nil
        XCTAssertEqual(leaseCounter.value, 0)

        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
        api.drain()
        XCTAssertEqual(leaseCounter.value, 1)
    }

    func testUnreliableFieldOrderFailsBeforeNativeEncode() throws {
        let orders: [ResolvedFieldOrder?] = [
            nil,
            .init(parity: .top, confidence: .assumed, source: .none),
            .init(parity: .bottom, confidence: .assumed, source: .contentProbe),
        ]
        for order in orders {
            let api = FakeVTCompressionAPI()
            let encoder = try makeEncoder(api: api)
            let recorder = EncodingRecorder()
            encoder.encode(frame: try makeFrame(
                id: 1,
                origin: .metalYADIF(field: .top),
                reliableOrder: order
            )) { recorder.record($0) }
            api.drain()
            XCTAssertTrue(api.snapshot.encodes.isEmpty)
            XCTAssertEqual(recorder.failures, [.unreliableFieldOrder])
        }
    }

    func testFinishAndCancelClosePendingLeasesAndIgnoreLateCallbacks() throws {
        do {
            let api = FakeVTCompressionAPI()
            api.hardwareResults = [.hardware, .hardware]
            let encoder = try makeEncoder(api: api)
            let outputRecorder = EncodingRecorder()
            let finishRecorder = FinishRecorder()
            encoder.encode(frame: try makeFrame(id: 1)) { outputRecorder.record($0) }
            encoder.finish { finishRecorder.record($0) }
            api.drain()
            XCTAssertTrue(api.snapshot.completedSessionIDs.isEmpty)
            api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
            api.drain()
            XCTAssertEqual(api.snapshot.completedSessionIDs.count, 1)
            XCTAssertEqual(api.snapshot.invalidatedSessionIDs.count, 1)
            XCTAssertEqual(finishRecorder.successes.first?.encodedFrameCount, 1)
            XCTAssertEqual(encoder.terminal, .finished)
            let cancelledAfterFinish = expectation(description: "finished 读取同一 native 完成事实")
            encoder.cancel { receipt in
                XCTAssertTrue(receipt)
                cancelledAfterFinish.fulfill()
            }
            wait(for: [cancelledAfterFinish], timeout: 2)
            XCTAssertEqual(api.snapshot.invalidatedSessionIDs.count, 1,
                           "finished 后读取 receipt 不得第二次 invalidate")
        }

        do {
            let api = FakeVTCompressionAPI()
            let encoder = try makeEncoder(api: api)
            let recorder = EncodingRecorder()
            let leaseCounter = VTEncoderLockedCounter()
            encoder.encode(frame: try makeFrame(id: 1, leaseCounter: leaseCounter)) {
                recorder.record($0)
            }
            api.drain()
            encoder.cancel()
            api.drain()
            XCTAssertEqual(leaseCounter.value, 1)
            XCTAssertEqual(recorder.failures, [.cancelled])
            XCTAssertEqual(encoder.terminal, .cancelled)
            XCTAssertEqual(api.snapshot.invalidatedSessionIDs.count, 1)
            api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer()))
            api.drain()
            XCTAssertEqual(recorder.results.count, 1)
            XCTAssertEqual(leaseCounter.value, 1)
        }
    }

    func testCancelCompletionWaitsForNativeInvalidateReturnAndCancelledEncoderReusesReceipt() throws {
        let api = FakeVTCompressionAPI()
        api.holdNextInvalidate()
        let encoder = try makeEncoder(api: api)
        let first = expectation(description: "native invalidate 返回后才交付 cancel receipt")
        let firstReceipt = CancellationReceiptRecorder()

        encoder.cancel { receipt in
            firstReceipt.record(receipt)
            first.fulfill()
        }
        XCTAssertTrue(api.waitUntilInvalidateEntered(), "cancel 必须实际进入 VT native lane")
        XCTAssertNil(firstReceipt.value, "api.invalidate 未返回前不得以 terminal 快照交付成功")
        api.releaseHeldInvalidate()
        wait(for: [first], timeout: 2)
        XCTAssertEqual(firstReceipt.value, true)

        let second = expectation(description: "完成后的读取复用同一 native receipt")
        encoder.cancel { receipt in
            XCTAssertTrue(receipt)
            second.fulfill()
        }
        wait(for: [second], timeout: 2)
        XCTAssertEqual(api.snapshot.invalidatedSessionIDs.count, 1,
                       "读取已确认 receipt 不得再次调用 native invalidate")
    }

    func testH264CapabilityPropertyFailureFallsBackButParameterFailureDoesNot() throws {
        do {
            let api = FakeVTCompressionAPI()
            api.propertyStatuses = [kVTPropertyNotSupportedErr]
            let encoder = try makeEncoder(api: api)
            XCTAssertEqual(encoder.selectedProfile, .hevcMain)
            XCTAssertEqual(api.snapshot.creates.map(\.codecType), [
                kCMVideoCodecType_H264, kCMVideoCodecType_HEVC,
            ])
            encoder.cancel()
            api.drain()
        }

        do {
            let api = FakeVTCompressionAPI()
            api.propertyStatuses = [kVTParameterErr]
            XCTAssertThrowsError(try makeEncoder(api: api)) { error in
                guard case let .propertySet(_, status) = error as? VTVideoEncoderFailure else {
                    return XCTFail("非法参数必须保留原始 typed failure")
                }
                XCTAssertEqual(status, kVTParameterErr)
            }
            XCTAssertEqual(api.snapshot.creates.map(\.codecType), [kCMVideoCodecType_H264])
        }
    }
}
