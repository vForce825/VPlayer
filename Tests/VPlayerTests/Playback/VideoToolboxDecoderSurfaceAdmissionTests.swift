// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

final class VideoToolboxDecoderSurfaceAdmissionTests: XCTestCase, VideoToolboxDecoderTestSupport {
    func testHLSVTCallbackAdmissionIsWokenByConfigureAndFatalWithoutImageDoesNotWait() throws {
        let admission = HLSDataPlaneAdmission(capacity: 1, maximumBytes: 1_000_000)
        let provider = HLSDecodedSurfaceAdmission(admission: admission)
        let heldScope = provider.makeSurfaceSessionScope()
        var heldTail: DecodedVideoFrameRetentionTail? = try XCTUnwrap(heldScope.admitSurface(bytes: 1))
        XCTAssertNotNil(heldTail)
        let harness = makeHarness(surfaceAdmission: provider)
        try configure(harness, generation: 81)
        try decode(harness, id: 810, generation: 81)

        let callbackReturned = expectation(description: "blocked VT callback cancelled by configure")
        harness.api.deliver(index: 0, output: output(imageBuffer: try makePixelBuffer()),
                            on: harness.submissionQueue)
        XCTAssertTrue(eventually { provider.waitingScopeCount == 1 },
                      "callback 必须先在实际 scope admission 条件等待")
        let replacementFormat = try makeFormat(codec: kCMVideoCodecType_H264)
        DispatchQueue.global().async {
            // The callback above cannot cross the occupied real HLS admission.
            // A same-route configure must cancel its captured scope before native enqueue.
            harness.decoder.transition(.configure(
                token: VideoDecoderTransitionToken(),
                format: replacementFormat,
                generation: MediaGeneration(rawValue: 82)
            ))
        }
        harness.submissionQueue.async { callbackReturned.fulfill() }
        wait(for: [callbackReturned], timeout: 2)
        harness.drainSubmissions()
        drain(harness.executor)
        XCTAssertTrue(harness.events.identifiedOutputEvents.allSatisfy {
            if case let .frame(accessUnitID, _) = $0 { return accessUnitID != 810 }
            return true
        })

        // No image means no surface owner: a fatal callback must not wait for admission.
        try decode(harness, id: 811, generation: 82)
        let fatalReturned = expectation(description: "image-less fatal returns")
        let fatalQueue = DispatchQueue(label: "org.vplayer.tests.vt.scope.fatal")
        harness.api.deliver(index: 1, output: output(status: kVTVideoDecoderUnsupportedDataFormatErr),
                            on: fatalQueue)
        fatalQueue.async { fatalReturned.fulfill() }
        wait(for: [fatalReturned], timeout: 2)
        drain(harness.executor)
        XCTAssertEqual(harness.events.failures.last?.disposition, .fatal)
        heldTail = nil
    }

    func testValid420v420fAndP010BuffersProduceExactRangesAndBitDepths() throws {
        let formats: [(OSType, Int, VideoFormatMetadata.Range)] = [
            (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 8, .video),
            (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 8, .full),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 10, .video),
        ]

        for (format, bitDepth, range) in formats {
            let harness = makeHarness()
            try configure(harness, generation: 1)
            try decode(harness, id: 1, generation: 1)
            let pixelBuffer = try makePixelBuffer(format: format)

            harness.api.deliver(index: 0, output: output(imageBuffer: pixelBuffer))
            drain(harness.executor)

            let metadata = try XCTUnwrap(harness.events.frames.first?.formatMetadata)
            XCTAssertEqual(metadata.dimensions.width, 64)
            XCTAssertEqual(metadata.dimensions.height, 32)
            XCTAssertEqual(metadata.bitDepth, bitDepth)
            XCTAssertEqual(metadata.range, range)
            XCTAssertEqual(metadata.matrix, .unknown)
            XCTAssertEqual(metadata.transfer, .unknown)
            XCTAssertEqual(metadata.primaries, .unknown)
            XCTAssertNil(metadata.cleanAperture)
            XCTAssertEqual(metadata.chromaLocation, .init(topField: nil, bottomField: nil))
            XCTAssertEqual(metadata.hdrStaticMetadata, .init(
                masteringDisplayColorVolume: nil,
                contentLightLevelInfo: nil
            ))
        }
    }

    func testInvalidPixelFormatAndAllowedFormatWithWrongPlaneCountEmitFatalFailures() throws {
        let buffers = [
            try makePixelBuffer(format: kCVPixelFormatType_32BGRA),
            try makeNonPlanarAllowedPixelBuffer(),
        ]

        for pixelBuffer in buffers {
            let harness = makeHarness()
            try configure(harness, generation: 1)
            try decode(harness, id: 1, generation: 1)

            harness.api.deliver(index: 0, output: output(imageBuffer: pixelBuffer))
            drain(harness.executor)

            XCTAssertEqual(harness.events.failures, [FailureRecord(
                failure: .malfunction(kCVReturnInvalidPixelFormat),
                generation: MediaGeneration(rawValue: 1),
                disposition: .fatal
            )])
        }
    }

    func testMissingIOSurfaceEmitsFatalFailure() throws {
        let missingSurface = try makePixelBuffer(
            format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attributes: [:]
        )
        XCTAssertNil(CVPixelBufferGetIOSurface(missingSurface))
        let harness = makeHarness()
        try configure(harness, generation: 1)
        try decode(harness, id: 1, generation: 1)

        harness.api.deliver(index: 0, output: output(imageBuffer: missingSurface))
        drain(harness.executor)

        XCTAssertEqual(harness.events.failures.first?.failure, .malfunction(
            kCVReturnPixelBufferNotMetalCompatible
        ))
        XCTAssertEqual(harness.events.failures.first?.disposition, .fatal)
    }

    func testHLSPermanentSurfaceAdmissionRejectionEmitsFatalForCurrentSession() throws {
        let provider = HLSDecodedSurfaceAdmission(
            admission: HLSDataPlaneAdmission(capacity: 1, maximumBytes: 1)
        )
        let harness = makeHarness(surfaceAdmission: provider)
        try configure(harness, generation: 1)
        try decode(harness, id: 91, generation: 1)

        harness.api.deliver(index: 0, output: output(imageBuffer: try makePixelBuffer()))
        drain(harness.executor)

        XCTAssertEqual(harness.events.failures, [FailureRecord(
            failure: .malfunction(kCVReturnError),
            generation: MediaGeneration(rawValue: 1),
            disposition: .fatal
        )])
    }

    func testRetiredHLSScopeLateFailureAndCancelledCallbackDoNotFailReplacementSession() throws {
        let provider = DeferredPermanentSurfaceAdmission()
        let harness = makeHarness(surfaceAdmission: provider)
        try configure(harness, generation: 1)
        try decode(harness, id: 93, generation: 1)
        harness.drainSubmissions()

        // configure 先退休并取消旧 scope，再安装 generation 2 的真实 identity。
        try configure(harness, generation: 2)
        harness.api.deliver(index: 0, output: output(imageBuffer: try makePixelBuffer()))
        provider.reportLatePermanentFailure(scope: 0)
        drain(harness.executor)

        XCTAssertTrue(harness.events.failures.isEmpty,
                      "旧 VT scope 的取消 callback 与迟到永久失败都不得击穿后继 identity")
    }

    func testFalseCoreVideoCompatibilityResultEmitsFatalFailure() throws {
        let harness = makeHarness(compatibilityCheck: { _, _ in false })
        try configure(harness, generation: 1)
        try decode(harness, id: 1, generation: 1)
        let pixelBuffer = try makePixelBuffer()
        XCTAssertNotNil(CVPixelBufferGetIOSurface(pixelBuffer))

        harness.api.deliver(index: 0, output: output(imageBuffer: pixelBuffer))
        drain(harness.executor)

        XCTAssertEqual(harness.events.failures.first?.failure, .malfunction(
            kCVReturnPixelBufferNotMetalCompatible
        ))
        XCTAssertEqual(harness.events.failures.first?.disposition, .fatal)
    }

    func testDecodedHDRTransferFallbackIsRestoredBeforeBuildingDisplaySamples() throws {
        for transfer in [kCVImageBufferTransferFunction_ITU_R_2100_HLG,
                         kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ] {
            for fallback in [nil, kCVImageBufferTransferFunction_ITU_R_709_2,
                             kCVImageBufferTransferFunction_ITU_R_2020] as [CFString?] {
                let harness = makeHarness()
                let format = try makeHDRFormat(transfer: transfer)
                try configure(harness, format: format, generation: 12)
                try decode(harness, id: 404, generation: 12, format: format)
                let pixel = try makePixelBuffer(format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                setAttachment(pixel, key: kCVImageBufferColorPrimariesKey, value: kCVImageBufferColorPrimaries_ITU_R_2020)
                setAttachment(pixel, key: kCVImageBufferYCbCrMatrixKey, value: kCVImageBufferYCbCrMatrix_ITU_R_2020)
                if let fallback { setAttachment(pixel, key: kCVImageBufferTransferFunctionKey, value: fallback) }
                setAttachment(pixel, key: kCVImageBufferGammaLevelKey, value: NSNumber(value: 2.2))
                setAttachment(pixel, key: kCVImageBufferCGColorSpaceKey, value: try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_709)))
                harness.api.deliver(index: 0, output: output(imageBuffer: pixel))
                drain(harness.executor)

                let frame = try XCTUnwrap(harness.events.frames.first)
                XCTAssertTrue(frame.pixelBuffer === pixel)
                XCTAssertEqual(frame.formatMetadata.bitDepth, 10)
                XCTAssertEqual(frame.formatMetadata.transfer,
                    transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG ? .hlg : .pq)
                XCTAssertNil(CVBufferCopyAttachment(pixel, kCVImageBufferGammaLevelKey, nil))
                XCTAssertNil(CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil))
                let sample = try VideoImageSampleBufferBuilder().make(frame: VideoPresentationFrame(
                    pixelBuffer: pixel, presentationTimeStamp: frame.presentationTimeStamp,
                    duration: frame.duration, generation: frame.generation, sequenceNumber: 1,
                    sourceAccessUnitID: frame.accessUnitID, formatMetadata: frame.formatMetadata))
                XCTAssertEqual(CMFormatDescriptionGetExtension(try XCTUnwrap(CMSampleBufferGetFormatDescription(sample)),
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String, transfer as String)
            }
        }
    }

    func testHDRMetadataDoesNotRelabelSDRConvertedOrAlreadyHDRFrames() throws {
        XCTAssertNil(VideoHDRMetadata(format: nil))
        XCTAssertNil(VideoHDRMetadata(format: try makeFormat(codec: kCMVideoCodecType_HEVC)))
        XCTAssertNil(VideoHDRMetadata(format: try makeHDRFormat(transfer: kCVImageBufferTransferFunction_ITU_R_709_2)))
        let metadata = try XCTUnwrap(VideoHDRMetadata(format: makeHDRFormat(transfer: kCVImageBufferTransferFunction_ITU_R_2100_HLG)))
        for (pixelFormat, matrix, transfer) in [
            (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVImageBufferTransferFunction_Linear),
        ] {
            let pixel = try makePixelBuffer(format: pixelFormat)
            setAttachment(pixel, key: kCVImageBufferColorPrimariesKey, value: kCVImageBufferColorPrimaries_ITU_R_2020)
            setAttachment(pixel, key: kCVImageBufferYCbCrMatrixKey, value: matrix)
            setAttachment(pixel, key: kCVImageBufferTransferFunctionKey, value: transfer)
            metadata.restoreTransferIfNeeded(on: pixel)
            XCTAssertEqual(CVBufferCopyAttachment(pixel, kCVImageBufferTransferFunctionKey, nil) as? String, transfer as String)
        }
    }

    func testHDRTransferEvidenceFollowsItsAccessUnitAcrossReorderedCallbacks() throws {
        let harness = makeHarness()
        let hdr = try makeHDRFormat(transfer: kCVImageBufferTransferFunction_ITU_R_2100_HLG)
        let sdr = try makeHDRFormat(transfer: kCVImageBufferTransferFunction_ITU_R_709_2)
        try configure(harness, format: hdr, generation: 12)
        try decode(harness, id: 1, generation: 12, format: hdr)
        try decode(harness, id: 2, generation: 12, format: sdr)
        for index in [1, 0] {
            let pixel = try makePixelBuffer(format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            setAttachment(pixel, key: kCVImageBufferColorPrimariesKey, value: kCVImageBufferColorPrimaries_ITU_R_2020)
            setAttachment(pixel, key: kCVImageBufferYCbCrMatrixKey, value: kCVImageBufferYCbCrMatrix_ITU_R_2020)
            setAttachment(pixel, key: kCVImageBufferTransferFunctionKey, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            harness.api.deliver(index: index, output: output(imageBuffer: pixel))
        }
        drain(harness.executor)
        XCTAssertEqual(harness.events.frames.map(\.accessUnitID), [2, 1])
        XCTAssertEqual(harness.events.frames.map(\.formatMetadata.transfer), [.bt709, .hlg])
    }

    func testP010HLGBT2020CleanApertureChromaAndHDRAreExactDeepCopies() throws {
        let harness = makeHarness()
        try configure(harness, generation: 12)
        try decode(harness, id: 404, generation: 12)
        let pixelBuffer = try makePixelBuffer(format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let top = try XCTUnwrap(CFStringCreateMutable(kCFAllocatorDefault, 0))
        let bottom = try XCTUnwrap(CFStringCreateMutable(kCFAllocatorDefault, 0))
        CFStringAppend(top, "TopLeft" as CFString)
        CFStringAppend(bottom, "BottomLeft" as CFString)
        let masteringBytes = Array(UInt8(0)..<UInt8(24))
        let lightBytes: [UInt8] = [0x01, 0x02, 0x03, 0x04]
        let mastering = try mutableData(masteringBytes)
        let light = try mutableData(lightBytes)
        setAttachment(pixelBuffer, key: kCVImageBufferColorPrimariesKey, value: kCVImageBufferColorPrimaries_ITU_R_2020)
        setAttachment(pixelBuffer, key: kCVImageBufferYCbCrMatrixKey, value: kCVImageBufferYCbCrMatrix_ITU_R_2020)
        setAttachment(pixelBuffer, key: kCVImageBufferTransferFunctionKey, value: kCVImageBufferTransferFunction_ITU_R_2100_HLG)
        setAttachment(pixelBuffer, key: kCVImageBufferChromaLocationTopFieldKey, value: top)
        setAttachment(pixelBuffer, key: kCVImageBufferChromaLocationBottomFieldKey, value: bottom)
        setAttachment(pixelBuffer, key: kCVImageBufferMasteringDisplayColorVolumeKey, value: mastering)
        setAttachment(pixelBuffer, key: kCVImageBufferContentLightLevelInfoKey, value: light)
        setAttachment(pixelBuffer, key: kCVImageBufferCleanApertureKey, value: [
            kCVImageBufferCleanApertureWidthKey as String: 60,
            kCVImageBufferCleanApertureHeightKey as String: 28,
            kCVImageBufferCleanApertureHorizontalOffsetKey as String: 1,
            kCVImageBufferCleanApertureVerticalOffsetKey as String: -1,
        ] as CFDictionary)

        harness.api.deliver(index: 0, output: output(
            imageBuffer: pixelBuffer,
            pts: CMTime(value: 300, timescale: 60),
            duration: CMTime(value: 1, timescale: 60)
        ))
        drain(harness.executor)
        CFStringReplaceAll(top, "Mutated" as CFString)
        CFStringReplaceAll(bottom, "Mutated" as CFString)
        CFDataDeleteBytes(mastering, CFRange(location: 0, length: CFDataGetLength(mastering)))
        CFDataDeleteBytes(light, CFRange(location: 0, length: CFDataGetLength(light)))
        CVBufferRemoveAllAttachments(pixelBuffer)

        let frame = try XCTUnwrap(harness.events.frames.first)
        XCTAssertTrue(frame.pixelBuffer === pixelBuffer)
        XCTAssertEqual(frame.accessUnitID, 404)
        XCTAssertEqual(frame.generation, MediaGeneration(rawValue: 12))
        XCTAssertEqual(frame.formatMetadata, VideoFormatMetadata(
            dimensions: CMVideoDimensions(width: 64, height: 32),
            bitDepth: 10,
            range: .video,
            matrix: .bt2020,
            transfer: .hlg,
            primaries: .bt2020,
            cleanAperture: CGRect(x: 3, y: 3, width: 60, height: 28),
            chromaLocation: .init(topField: "TopLeft", bottomField: "BottomLeft"),
            hdrStaticMetadata: .init(
                masteringDisplayColorVolume: Data(masteringBytes),
                contentLightLevelInfo: Data(lightBytes)
            )
        ))
    }

    func testKnownAndUnknownAttachmentMappings() throws {
        let harness = makeHarness()
        try configure(harness, generation: 1)
        try decode(harness, id: 1, generation: 1)
        let pixelBuffer = try makePixelBuffer()
        setAttachment(pixelBuffer, key: kCVImageBufferColorPrimariesKey, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        setAttachment(pixelBuffer, key: kCVImageBufferYCbCrMatrixKey, value: "Identity" as CFString)
        setAttachment(pixelBuffer, key: kCVImageBufferTransferFunctionKey, value: kCVImageBufferTransferFunction_Linear)
        harness.api.deliver(index: 0, output: output(imageBuffer: pixelBuffer))
        drain(harness.executor)

        let metadata = try XCTUnwrap(harness.events.frames.first?.formatMetadata)
        XCTAssertEqual(metadata.primaries, .bt709)
        XCTAssertEqual(metadata.matrix, .identity)
        XCTAssertEqual(metadata.transfer, .linear)
    }
}
