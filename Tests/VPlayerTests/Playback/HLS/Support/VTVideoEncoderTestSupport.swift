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

enum CodecConfigurationAtomFixture {
    case valid
    case missing
    case bytes(Data)
}

class VTVideoEncoderTestCase: XCTestCase {}

extension VTVideoEncoderTestCase {
    final func requireNativeHardwareFirstOutputCapabilities(
        _ configuration: VTVideoEncoderConfiguration
    ) throws {
        #if targetEnvironment(simulator)
        // Xcode 27 / tvOS 27 simulator measurement: run 36973279538.
        // These keys are public on tvOS 17.4+. A missing readback is not proof
        // that physical hardware is absent, nor permission to assume hardware.
        // Classify only the exact measured native capability combination.
        guard simulatorMatchesMeasuredUnsupportedCapabilities(configuration) else { return }
        let expected = VTVideoEncoderFailure.propertySet(
            kVTCompressionPropertyKey_AllowOpenGOP as String,
            kVTPropertyNotSupportedErr
        )
        do {
            let unexpected = try VTVideoEncoder(configuration: configuration)
            unexpected.cancel()
            XCTFail("Production must reject the independently measured unsupported mandatory property")
            return
        } catch let failure as VTVideoEncoderFailure {
            XCTAssertEqual(failure, expected,
                           "The real simulator rejection must preserve the exact native key/status")
            guard failure == expected else { throw failure }
        }
        throw XCTSkip("tvOS simulator capability limit: H.264 and HEVC both reject AllowOpenGOP=false with kVTPropertyNotSupportedErr (-12900), and UsingHardwareAcceleratedVideoEncoder is unsupported after prepare. Production's exact fail-closed rejection was verified; real hardware first-output acceptance still requires a capable device and is NOT VERIFIED here.")
        #endif
    }

    #if targetEnvironment(simulator)
    final func simulatorMatchesMeasuredUnsupportedCapabilities(
        _ configuration: VTVideoEncoderConfiguration
    ) -> Bool {
        let format = configuration.inputFormat
        func matches(codec: CMVideoCodecType, profile: CFString) -> Bool {
            var optionalSession: VTCompressionSession?
            let createStatus = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: format.width, height: format.height, codecType: codec,
                encoderSpecification: [
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
                ] as CFDictionary,
                imageBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: format.pixelFormat,
                    kCVPixelBufferWidthKey as String: format.width,
                    kCVPixelBufferHeightKey as String: format.height,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                ] as CFDictionary,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &optionalSession
            )
            guard let session = optionalSession else { return false }
            defer { VTCompressionSessionInvalidate(session) }
            guard createStatus == noErr else { return false }
            func copyIsUnsupported(_ key: CFString) -> Bool {
                var copied: Unmanaged<CFTypeRef>?
                let status = withUnsafeMutablePointer(to: &copied) { pointer in
                    VTSessionCopyProperty(
                        session, key: key, allocator: kCFAllocatorDefault,
                        valueOut: UnsafeMutableRawPointer(pointer)
                    )
                }
                let value = copied?.takeRetainedValue()
                return status == kVTPropertyNotSupportedErr && value == nil
            }
            var supported: CFDictionary?
            guard VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &supported) == noErr,
                  let properties = supported as? [String: Any],
                  properties[kVTCompressionPropertyKey_AllowOpenGOP as String] == nil,
                  properties[kVTCompressionPropertyKey_OutputBitDepth as String] == nil,
                  properties[kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder as String] == nil,
                  VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowOpenGOP,
                                       value: kCFBooleanFalse) == kVTPropertyNotSupportedErr,
                  copyIsUnsupported(kVTCompressionPropertyKey_AllowOpenGOP),
                  VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                       value: profile) == noErr,
                  VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowOpenGOP,
                                       value: kCFBooleanFalse) == kVTPropertyNotSupportedErr,
                  copyIsUnsupported(kVTCompressionPropertyKey_AllowOpenGOP),
                  VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
                return false
            }
            return copyIsUnsupported(kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)
        }
        return matches(codec: kCMVideoCodecType_H264, profile: kVTProfileLevel_H264_High_AutoLevel)
            && matches(codec: kCMVideoCodecType_HEVC, profile: kVTProfileLevel_HEVC_Main_AutoLevel)
    }
    #endif

    enum FallbackFailure: Equatable { case create, prepare, hardware }

    final func makeEncoder(
        api: FakeVTCompressionAPI,
        format: VideoEncodingInputFormatSignature? = nil,
        frameRate: MediaRational? = MediaRational(num: 25, den: 1),
        maximumPendingFrameCount: Int = 4,
        compressedOutputOwnership: HLSVideoCopyOwnership? = nil
    ) throws -> VTVideoEncoder {
        let resolvedFormat = format ?? makeFormat()
        let bitrate = try VTVideoBitratePolicy.freeze(
            firstTwoSecondsByteCount: 100,
            width: resolvedFormat.width,
            height: resolvedFormat.height,
            bitDepth: resolvedFormat.bitDepth,
            dynamicRange: resolvedFormat.dynamicRange
        )
        return try VTVideoEncoder(
            configuration: VTVideoEncoderConfiguration(
                generation: MediaGeneration(rawValue: 7),
                inputFormat: resolvedFormat,
                frameRate: try XCTUnwrap(frameRate),
                bitrate: bitrate,
                maximumPendingFrameCount: maximumPendingFrameCount
            ),
            api: api,
            workQueue: api.workQueue,
            compressedOutputOwnership: compressedOutputOwnership
        )
    }

    final func makeFormat(
        pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        width: Int32 = 1_920,
        height: Int32 = 1_080,
        transfer: VideoFormatMetadata.Transfer = .bt709,
        primaries: VideoFormatMetadata.Primaries? = nil,
        matrix: VideoFormatMetadata.Matrix? = nil,
        range: VideoFormatMetadata.Range? = nil,
        cleanAperture: HLSCleanApertureSignature? = nil,
        sampleAspectRatio: MediaRational? = nil,
        masteringDisplay: Data? = nil,
        contentLightLevel: Data? = nil
    ) -> VideoEncodingInputFormatSignature {
        let isTenBit = pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isFull = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isHDR = transfer == .hlg || transfer == .pq
        return VideoEncodingInputFormatSignature(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            bitDepth: isTenBit ? 10 : 8,
            range: range ?? (isFull ? .full : .video),
            primaries: primaries ?? (isHDR ? .bt2020 : .bt709),
            transfer: transfer,
            matrix: matrix ?? (isHDR ? .bt2020 : .bt709),
            cleanAperture: cleanAperture,
            sampleAspectRatio: sampleAspectRatio,
            chromaLocation: .init(topField: "Left", bottomField: "Left"),
            masteringDisplayColorVolume: masteringDisplay,
            contentLightLevelInfo: contentLightLevel
        )
    }

    final func makeCleanAperture() -> HLSCleanApertureSignature {
        HLSCleanApertureSignature(
            width: MediaRational(num: 1_880, den: 1)!,
            height: MediaRational(num: 1_060, den: 1)!,
            horizontalOffset: SignedMediaRational(num: 1, den: 2)!,
            verticalOffset: SignedMediaRational(num: -1, den: 2)!
        )
    }

    final func makeRichMetadataFormat() -> VideoEncodingInputFormatSignature {
        makeFormat(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            transfer: .pq,
            cleanAperture: makeCleanAperture(),
            sampleAspectRatio: MediaRational(num: 4, den: 3),
            masteringDisplay: Data((0..<24).map(UInt8.init)),
            contentLightLevel: Data([0, 1, 2, 3])
        )
    }

    final func makeFrame(
        id: UInt64,
        sequence: UInt64 = 1,
        pts: CMTime = .zero,
        origin: PresentationOrigin = .raw,
        reliableOrder: ResolvedFieldOrder? = nil,
        leaseCounter: VTEncoderLockedCounter = VTEncoderLockedCounter(),
        format: VideoEncodingInputFormatSignature? = nil,
        pixelBuffer: CVPixelBuffer? = nil
    ) throws -> VideoEncodingFrame {
        let resolvedFormat = format ?? makeFormat()
        return try VideoEncodingFrame(
            identity: .init(
                generation: MediaGeneration(rawValue: 7),
                accessUnitID: id,
                sequenceNumber: sequence
            ),
            pixelBuffer: try pixelBuffer ?? makePixelBuffer(format: resolvedFormat),
            surfaceLease: VideoEncodingSurfaceLease { leaseCounter.increment() },
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: 50),
            presentationOrigin: origin,
            reliableFieldOrder: reliableOrder,
            inputFormatSignature: resolvedFormat
        )
    }

    final func makePixelBuffer(
        format: VideoEncodingInputFormatSignature
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(format.width),
            Int(format.height),
            format.pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw VTVideoEncoderFailure.invalidPixelBuffer
        }
        setInputAttachments(on: buffer, format: format)
        return buffer
    }

    final func makeCompressedSampleBuffer(
        pts: CMTime = .zero,
        dts: CMTime? = nil,
        notSync: Bool = false,
        format: VideoEncodingInputFormatSignature? = nil,
        profile: VTVideoCodecProfile = .h264High,
        atom: CodecConfigurationAtomFixture = .valid,
        mutateExtensions: ((inout [String: Any]) -> Void)? = nil
    ) throws -> CMSampleBuffer {
        let resolvedFormat = format ?? makeFormat()
        var extensions = makeOutputExtensions(
            format: resolvedFormat,
            profile: profile,
            atom: atom
        )
        mutateExtensions?(&extensions)
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: profile.codecType,
            width: resolvedFormat.width,
            height: resolvedFormat.height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &format
        ), noErr)
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: 4,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 4,
            flags: 0,
            blockBufferOut: &block
        ), noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 50),
            presentationTimeStamp: pts,
            decodeTimeStamp: dts ?? pts
        )
        var size = 4
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: try XCTUnwrap(block),
            formatDescription: try XCTUnwrap(format),
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ), noErr)
        let result = try XCTUnwrap(sample)
        if notSync,
           let rawAttachments = CMSampleBufferGetSampleAttachmentsArray(
               result,
               createIfNecessary: true
           ),
           CFArrayGetCount(rawAttachments) == 1,
           let rawDictionary = CFArrayGetValueAtIndex(rawAttachments, 0) {
            let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(rawDictionary)
                .takeUnretainedValue()
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return result
    }

    final func makeHEVCTemporalLevelInfo(compatibilityBytes: Int, constraintBytes: Int) -> [String: Any] {
        ["temporal": NSNumber(value: 3), "profileSpace": NSNumber(value: 1),
         "tier": NSNumber(value: 1), "profile": NSNumber(value: 2), "level": NSNumber(value: 5),
         "compatibility": Data(repeating: 0x11, count: compatibilityBytes),
         "constraint": Data(repeating: 0x22, count: constraintBytes)]
    }

    final func setHEVCTemporalLevelInfo(_ value: [String: Any], on sample: CMSampleBuffer) throws {
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
        let attachmentValue = try XCTUnwrap(CFArrayGetValueAtIndex(attachments, 0))
        let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(attachmentValue).takeUnretainedValue()
        let compatibility = try XCTUnwrap(value["compatibility"] as? Data) as CFData
        let constraint = try XCTUnwrap(value["constraint"] as? Data) as CFData
        let temporal: [CFString: Any] = [
            kCMHEVCTemporalLevelInfoKey_TemporalLevel: try XCTUnwrap(value["temporal"]),
            kCMHEVCTemporalLevelInfoKey_ProfileSpace: try XCTUnwrap(value["profileSpace"]),
            kCMHEVCTemporalLevelInfoKey_TierFlag: try XCTUnwrap(value["tier"]),
            kCMHEVCTemporalLevelInfoKey_ProfileIndex: try XCTUnwrap(value["profile"]),
            kCMHEVCTemporalLevelInfoKey_ProfileCompatibilityFlags: compatibility,
            kCMHEVCTemporalLevelInfoKey_ConstraintIndicatorFlags: constraint,
            kCMHEVCTemporalLevelInfoKey_LevelIndex: try XCTUnwrap(value["level"]),
        ]
        let temporalDictionary: CFDictionary = temporal as CFDictionary
        withExtendedLifetime(temporalDictionary) {
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_HEVCTemporalLevelInfo).toOpaque(),
                                 Unmanaged.passUnretained(temporalDictionary).toOpaque())
        }
    }

    final func temporalLevelInfo(from sample: CMSampleBuffer) throws -> [String: Any] {
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false))
        let attachmentValue = try XCTUnwrap(CFArrayGetValueAtIndex(attachments, 0))
        let dictionary = Unmanaged<CFDictionary>.fromOpaque(attachmentValue).takeUnretainedValue()
        let value = try XCTUnwrap(CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_HEVCTemporalLevelInfo).toOpaque()))
        let temporal = Unmanaged<CFDictionary>.fromOpaque(value).takeUnretainedValue()
        func field(_ key: CFString) throws -> Any {
            let value = try XCTUnwrap(CFDictionaryGetValue(temporal, Unmanaged.passUnretained(key).toOpaque()))
            return Unmanaged<AnyObject>.fromOpaque(value).takeUnretainedValue()
        }
        return ["temporal": try field(kCMHEVCTemporalLevelInfoKey_TemporalLevel), "profileSpace": try field(kCMHEVCTemporalLevelInfoKey_ProfileSpace), "tier": try field(kCMHEVCTemporalLevelInfoKey_TierFlag), "profile": try field(kCMHEVCTemporalLevelInfoKey_ProfileIndex), "compatibility": try field(kCMHEVCTemporalLevelInfoKey_ProfileCompatibilityFlags), "constraint": try field(kCMHEVCTemporalLevelInfoKey_ConstraintIndicatorFlags), "level": try field(kCMHEVCTemporalLevelInfoKey_LevelIndex)]
    }

    final func assertFirstOutputRejected(
        _ name: String,
        format: VideoEncodingInputFormatSignature,
        profile: VTVideoCodecProfile,
        atom: CodecConfigurationAtomFixture = .valid,
        mutateExtensions: @escaping (inout [String: Any]) -> Void
    ) throws {
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api, format: format)
        XCTAssertEqual(encoder.selectedProfile, profile, name)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1, format: format)) {
            recorder.record($0)
        }
        api.drain()
        XCTAssertEqual(api.snapshot.encodes.count, 1, "\(name)：必须先通过输入校验")
        XCTAssertTrue(recorder.failures.isEmpty, "\(name)：不能用输入失败代替输出负例")
        XCTAssertNil(encoder.terminal, name)
        guard api.snapshot.encodes.count == 1, recorder.failures.isEmpty else { return }
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            format: format,
            profile: profile,
            atom: atom,
            mutateExtensions: mutateExtensions
        )))
        api.drain()

        XCTAssertTrue(recorder.successes.isEmpty, name)
        XCTAssertEqual(recorder.failures, [.unexpectedOutputFormat], name)
        XCTAssertEqual(encoder.terminal, .failed(.unexpectedOutputFormat), name)
        XCTAssertEqual(api.snapshot.hardwareCopyCount, 1, name)
    }

    final func makeOutputExtensions(
        format: VideoEncodingInputFormatSignature,
        profile: VTVideoCodecProfile,
        atom: CodecConfigurationAtomFixture
    ) -> [String: Any] {
        var extensions: [String: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries as String:
                colorPrimariesValue(format.primaries),
            kCMFormatDescriptionExtension_TransferFunction as String:
                transferFunctionValue(format.transfer),
            kCMFormatDescriptionExtension_YCbCrMatrix as String:
                matrixValue(format.matrix),
            kCMFormatDescriptionExtension_FullRangeVideo as String:
                format.range == .full,
        ]
        switch atom {
        case .valid:
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = [
                profile.codecType == kCMVideoCodecType_H264 ? "avcC" : "hvcC":
                    profile.codecType == kCMVideoCodecType_H264
                        ? makeAVCC(profileIDC: 100, bitDepthMinus8: 0)
                        : makeHVCC(
                            profileIDC: profile == .hevcMain ? 1 : 2,
                            bitDepthMinus8: profile == .hevcMain ? 0 : 2,
                            width: format.width,
                            height: format.height
                        ),
            ]
        case .missing:
            break
        case let .bytes(bytes):
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = [
                profile.codecType == kCMVideoCodecType_H264 ? "avcC" : "hvcC": bytes,
            ]
        }
        if let top = format.chromaLocation.topField {
            extensions[kCMFormatDescriptionExtension_ChromaLocationTopField as String] = top
        }
        if let bottom = format.chromaLocation.bottomField {
            extensions[kCMFormatDescriptionExtension_ChromaLocationBottomField as String] = bottom
        }
        if let aspect = format.sampleAspectRatio {
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio as String] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String:
                    NSNumber(value: aspect.num),
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String:
                    NSNumber(value: aspect.den),
            ]
        }
        if let aperture = format.cleanAperture {
            extensions[kCMFormatDescriptionExtension_CleanAperture as String] =
                makeCleanApertureDictionary(aperture)
        }
        if let mastering = format.masteringDisplayColorVolume {
            extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String] = mastering
        }
        if let light = format.contentLightLevelInfo {
            extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo as String] = light
        }
        return extensions
    }

    final func setInputAttachments(
        on pixelBuffer: CVPixelBuffer,
        format: VideoEncodingInputFormatSignature
    ) {
        for (key, value) in makeInputAttachmentDictionary(format: format) {
            CVBufferSetAttachment(pixelBuffer, key as CFString, value as AnyObject, .shouldPropagate)
        }
    }

    final func makeInputAttachmentDictionary(
        format: VideoEncodingInputFormatSignature
    ) -> [String: Any] {
        var attachments: [String: Any] = [
            kCVImageBufferColorPrimariesKey as String: colorPrimariesValue(format.primaries),
            kCVImageBufferTransferFunctionKey as String: transferFunctionValue(format.transfer),
            kCVImageBufferYCbCrMatrixKey as String: matrixValue(format.matrix),
        ]
        if let top = format.chromaLocation.topField {
            attachments[kCVImageBufferChromaLocationTopFieldKey as String] = top
        }
        if let bottom = format.chromaLocation.bottomField {
            attachments[kCVImageBufferChromaLocationBottomFieldKey as String] = bottom
        }
        if let aspect = format.sampleAspectRatio {
            attachments[kCVImageBufferPixelAspectRatioKey as String] = [
                kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String:
                    NSNumber(value: aspect.num),
                kCVImageBufferPixelAspectRatioVerticalSpacingKey as String:
                    NSNumber(value: aspect.den),
            ]
        }
        if let aperture = format.cleanAperture {
            attachments[kCVImageBufferCleanApertureKey as String] =
                makeInputCleanApertureDictionary(aperture)
        }
        if let mastering = format.masteringDisplayColorVolume {
            attachments[kCVImageBufferMasteringDisplayColorVolumeKey as String] = mastering
        }
        if let light = format.contentLightLevelInfo {
            attachments[kCVImageBufferContentLightLevelInfoKey as String] = light
        }
        return attachments
    }

    final func makeInputCleanApertureDictionary(
        _ aperture: HLSCleanApertureSignature
    ) -> [String: Any] {
        [
            kCVImageBufferCleanApertureWidthKey as String:
                NSNumber(value: Double(aperture.width.num) / Double(aperture.width.den)),
            kCVImageBufferCleanApertureHeightKey as String:
                NSNumber(value: Double(aperture.height.num) / Double(aperture.height.den)),
            kCVImageBufferCleanApertureHorizontalOffsetKey as String:
                NSNumber(value: Double(aperture.horizontalOffset.num)
                    / Double(aperture.horizontalOffset.den)),
            kCVImageBufferCleanApertureVerticalOffsetKey as String:
                NSNumber(value: Double(aperture.verticalOffset.num)
                    / Double(aperture.verticalOffset.den)),
        ]
    }

    final func makeCleanApertureDictionary(
        _ aperture: HLSCleanApertureSignature
    ) -> [String: Any] {
        [
            kCMFormatDescriptionKey_CleanApertureWidth as String:
                NSNumber(value: Double(aperture.width.num) / Double(aperture.width.den)),
            kCMFormatDescriptionKey_CleanApertureHeight as String:
                NSNumber(value: Double(aperture.height.num) / Double(aperture.height.den)),
            kCMFormatDescriptionKey_CleanApertureHorizontalOffset as String:
                NSNumber(
                    value: Double(aperture.horizontalOffset.num)
                        / Double(aperture.horizontalOffset.den)
                ),
            kCMFormatDescriptionKey_CleanApertureVerticalOffset as String:
                NSNumber(
                    value: Double(aperture.verticalOffset.num)
                        / Double(aperture.verticalOffset.den)
                ),
            kCMFormatDescriptionKey_CleanApertureWidthRational as String: [
                NSNumber(value: aperture.width.num), NSNumber(value: aperture.width.den),
            ],
            kCMFormatDescriptionKey_CleanApertureHeightRational as String: [
                NSNumber(value: aperture.height.num), NSNumber(value: aperture.height.den),
            ],
            kCMFormatDescriptionKey_CleanApertureHorizontalOffsetRational as String: [
                NSNumber(value: aperture.horizontalOffset.num),
                NSNumber(value: aperture.horizontalOffset.den),
            ],
            kCMFormatDescriptionKey_CleanApertureVerticalOffsetRational as String: [
                NSNumber(value: aperture.verticalOffset.num),
                NSNumber(value: aperture.verticalOffset.den),
            ],
        ]
    }

    final func colorPrimariesValue(_ value: VideoFormatMetadata.Primaries) -> CFString {
        switch value {
        case .bt709: kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        case .bt2020: kCMFormatDescriptionColorPrimaries_ITU_R_2020
        case .unknown: "" as CFString
        }
    }

    final func transferFunctionValue(_ value: VideoFormatMetadata.Transfer) -> CFString {
        switch value {
        case .bt709: kCMFormatDescriptionTransferFunction_ITU_R_709_2
        case .pq: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case .hlg: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        case .linear: kCMFormatDescriptionTransferFunction_Linear
        case .unknown: "" as CFString
        }
    }

    final func matrixValue(_ value: VideoFormatMetadata.Matrix) -> CFString {
        switch value {
        case .bt601: kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4
        case .bt709: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        case .bt2020: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        case .identity: "Identity" as CFString
        case .unknown: "" as CFString
        }
    }

    final func makeAVCC(
        profileIDC: UInt8,
        bitDepthMinus8: UInt8,
        spsProfileIDC: UInt8? = nil,
        spsBitDepthMinus8: UInt8? = nil,
        truncateSPSAfterBitDepth: Bool = false,
        sequenceParameterSetExtensions: [[UInt8]] = [],
        spsChromaLocationType: UInt32? = nil,
        additionalSequenceParameterSets: [[UInt8]] = []
    ) -> Data {
        let sequenceParameterSet = makeH264SequenceParameterSet(
            profileIDC: spsProfileIDC ?? profileIDC,
            bitDepthMinus8: spsBitDepthMinus8 ?? bitDepthMinus8,
            truncateAfterBitDepth: truncateSPSAfterBitDepth,
            chromaLocationType: spsChromaLocationType
        )
        let sequenceParameterSets = [sequenceParameterSet] + additionalSequenceParameterSets
        precondition(sequenceParameterSets.count <= 31)
        var bytes: [UInt8] = [
            1, profileIDC, 0, 40, 0xFF,
            0xE0 | UInt8(sequenceParameterSets.count),
        ]
        for unit in sequenceParameterSets {
            bytes.append(UInt8(unit.count >> 8))
            bytes.append(UInt8(unit.count & 0xFF))
            bytes.append(contentsOf: unit)
        }
        bytes.append(contentsOf: [1, 0, 2, 0x68, 0x80])
        bytes.append(contentsOf: [
            0xFD, 0xF8 | (bitDepthMinus8 & 0x07),
            0xF8 | (bitDepthMinus8 & 0x07),
            UInt8(sequenceParameterSetExtensions.count),
        ])
        for unit in sequenceParameterSetExtensions {
            bytes.append(UInt8(unit.count >> 8))
            bytes.append(UInt8(unit.count & 0xFF))
            bytes.append(contentsOf: unit)
        }
        return Data(bytes)
    }

    final func makeH264SequenceParameterSet(
        profileIDC: UInt8,
        bitDepthMinus8: UInt8,
        truncateAfterBitDepth: Bool,
        sequenceParameterSetID: UInt32 = 0,
        chromaLocationType: UInt32? = nil
    ) -> [UInt8] {
        var writer = TestRBSPBitWriter()
        writer.append(UInt64(profileIDC), bitCount: 8)
        writer.append(0, bitCount: 8)
        writer.append(40, bitCount: 8)
        writer.appendUnsignedExpGolomb(UInt64(sequenceParameterSetID))
        if profileIDC == 100 {
            writer.appendUnsignedExpGolomb(1)
            writer.appendUnsignedExpGolomb(UInt64(bitDepthMinus8))
            writer.appendUnsignedExpGolomb(UInt64(bitDepthMinus8))
            writer.append(bit: false)
            writer.append(bit: false)
        }
        if !truncateAfterBitDepth {
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(4)
            writer.append(bit: false) // gaps_in_frame_num_value_allowed_flag
            writer.appendUnsignedExpGolomb(119)
            writer.appendUnsignedExpGolomb(67)
            writer.append(bit: true)
            writer.append(bit: true)
            writer.append(bit: true)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(4)
            if let chromaLocationType {
                writer.append(bit: true) // vui_parameters_present_flag
                writer.append(bit: false) // aspect_ratio_info_present_flag
                writer.append(bit: false) // overscan_info_present_flag
                writer.append(bit: false) // video_signal_type_present_flag
                writer.append(bit: true) // chroma_loc_info_present_flag
                writer.appendUnsignedExpGolomb(UInt64(chromaLocationType))
                writer.appendUnsignedExpGolomb(UInt64(chromaLocationType))
                writer.append(bit: false) // timing_info_present_flag
                writer.append(bit: false) // nal_hrd_parameters_present_flag
                writer.append(bit: false) // vcl_hrd_parameters_present_flag
                writer.append(bit: false) // pic_struct_present_flag
                writer.append(bit: false) // bitstream_restriction_flag
            } else {
                writer.append(bit: false) // vui_parameters_present_flag
            }
        }
        return [0x67] + escapeRBSP(writer.finish())
    }

    final func makeHVCC(
        profileIDC: UInt8,
        bitDepthMinus8: UInt8,
        width: Int32 = 1_920,
        height: Int32 = 1_080,
        compatibilityFlags: UInt32 = 0,
        constraintIndicatorFlags: UInt64 = 0,
        spsProfileIDC: UInt8? = nil,
        spsBitDepthMinus8: UInt8? = nil,
        spsConstraintIndicatorFlags: UInt64? = nil,
        truncateSPSAfterBitDepth: Bool = false,
        escapeSequenceParameterSet: Bool = true
    ) -> Data {
        var bytes: [UInt8] = [
            1, profileIDC & 0x1F,
            UInt8(truncatingIfNeeded: compatibilityFlags >> 24),
            UInt8(truncatingIfNeeded: compatibilityFlags >> 16),
            UInt8(truncatingIfNeeded: compatibilityFlags >> 8),
            UInt8(truncatingIfNeeded: compatibilityFlags),
            UInt8(truncatingIfNeeded: constraintIndicatorFlags >> 40),
            UInt8(truncatingIfNeeded: constraintIndicatorFlags >> 32),
            UInt8(truncatingIfNeeded: constraintIndicatorFlags >> 24),
            UInt8(truncatingIfNeeded: constraintIndicatorFlags >> 16),
            UInt8(truncatingIfNeeded: constraintIndicatorFlags >> 8),
            UInt8(truncatingIfNeeded: constraintIndicatorFlags),
            120,
            0xF0, 0,
            0xFC,
            0xFD,
            0xF8 | (bitDepthMinus8 & 0x07),
            0xF8 | (bitDepthMinus8 & 0x07),
            0, 0,
            0x0F,
            3,
        ]
        let parameterSets: [(UInt8, [UInt8])] = [
            (32, [0x40, 0x01, 0x80]),
            (33, makeHEVCSequenceParameterSet(
                profileIDC: spsProfileIDC ?? profileIDC,
                bitDepthMinus8: spsBitDepthMinus8 ?? bitDepthMinus8,
                width: width,
                height: height,
                compatibilityFlags: compatibilityFlags,
                constraintIndicatorFlags:
                    spsConstraintIndicatorFlags ?? constraintIndicatorFlags,
                truncateAfterBitDepth: truncateSPSAfterBitDepth,
                escape: escapeSequenceParameterSet
            )),
            (34, [0x44, 0x01, 0x80]),
        ]
        for (type, unit) in parameterSets {
            bytes.append(0x80 | type)
            bytes.append(contentsOf: [0, 1])
            bytes.append(UInt8(unit.count >> 8))
            bytes.append(UInt8(unit.count & 0xFF))
            bytes.append(contentsOf: unit)
        }
        return Data(bytes)
    }

    final func makeHEVCSequenceParameterSet(
        profileIDC: UInt8,
        bitDepthMinus8: UInt8,
        width: Int32,
        height: Int32,
        compatibilityFlags: UInt32,
        constraintIndicatorFlags: UInt64,
        truncateAfterBitDepth: Bool,
        escape: Bool
    ) -> [UInt8] {
        var writer = TestRBSPBitWriter()
        writer.append(0, bitCount: 4)
        writer.append(0, bitCount: 3)
        writer.append(bit: true)
        writer.append(UInt64(profileIDC & 0x1F), bitCount: 8)
        writer.append(UInt64(compatibilityFlags), bitCount: 32)
        writer.append(constraintIndicatorFlags, bitCount: 48)
        writer.append(120, bitCount: 8)
        writer.appendUnsignedExpGolomb(0)
        writer.appendUnsignedExpGolomb(1)
        writer.appendUnsignedExpGolomb(UInt64(width))
        writer.appendUnsignedExpGolomb(UInt64(height))
        writer.append(bit: false)
        writer.appendUnsignedExpGolomb(UInt64(bitDepthMinus8))
        writer.appendUnsignedExpGolomb(UInt64(bitDepthMinus8))
        if !truncateAfterBitDepth {
            writer.appendUnsignedExpGolomb(4)
            writer.append(bit: false)
            writer.appendUnsignedExpGolomb(4)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(3)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(3)
            writer.appendUnsignedExpGolomb(0)
            writer.appendUnsignedExpGolomb(0)
            writer.append(bit: false)
            writer.append(bit: true)
            writer.append(bit: true)
            writer.append(bit: false)
            writer.appendUnsignedExpGolomb(0)
            writer.append(bit: false)
            writer.append(bit: false)
            writer.append(bit: true)
            writer.append(bit: false)
            writer.append(bit: false)
        }
        let rbsp = writer.finish()
        return [0x42, 0x01] + (escape ? escapeRBSP(rbsp) : rbsp)
    }

    final func escapeRBSP(_ rbsp: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var zeroCount = 0
        for byte in rbsp {
            if zeroCount == 2, byte <= 3 {
                result.append(3)
                zeroCount = 0
            }
            result.append(byte)
            zeroCount = byte == 0 ? min(2, zeroCount + 1) : 0
        }
        return result
    }
}

final class TestVTCompressionSession: VTCompressionSessionHandle, @unchecked Sendable {
    let id: VTCompressionSessionID
    init(id: VTCompressionSessionID) { self.id = id }
}

/// 仅测试 fake 的受控跨队列交付：box 明确拥有 CoreMedia 引用，避免把
/// CMSampleBuffer 的非 Sendable 类型直接捕获进 `@Sendable` closure。
final class TestCMSampleBufferBox: @unchecked Sendable {
    let value: CMSampleBuffer
    init(_ value: CMSampleBuffer) { self.value = value }
}

final class FakeVTCompressionAPI: VTCompressionAPI, @unchecked Sendable {
    struct CreateRecord: Sendable {
        let codecType: CMVideoCodecType
        let encoderSpecification: [String: VTCompressionPropertyValue]
    }
    struct SetRecord: Sendable { let key: String; let value: VTCompressionPropertyValue }
    struct EncodeRecord: Sendable { let sequenceNumber: UInt64 }
    struct Snapshot: Sendable {
        let creates: [CreateRecord]
        let sets: [SetRecord]
        let encodes: [EncodeRecord]
        let hardwareCopyCount: Int
        let completedSessionIDs: [VTCompressionSessionID]
        let invalidatedSessionIDs: [VTCompressionSessionID]
    }

    let workQueue = DispatchQueue(label: "org.vplayer.tests.vt-encoder")
    var createStatuses: [OSStatus] = []
    var prepareStatuses: [OSStatus] = []
    var propertyStatuses: [OSStatus] = []
    var unsupportedPropertyKeys: Set<String> = []
    var hardwareResults: [VTCompressionPropertyCopyResult] = [.hardware]
    var encodeStatuses: [OSStatus] = []
    var synchronousOutput: VTCompressionOutput?
    var concurrentOutputBeforeEncodeReturn: VTCompressionOutput?
    var synchronousOutputDelivered: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var nextID: UInt64 = 1
    private var creates: [CreateRecord] = []
    private var sets: [SetRecord] = []
    private var encodes: [EncodeRecord] = []
    private var hardwareCopyCount = 0
    private var completedSessionIDs: [VTCompressionSessionID] = []
    private var invalidatedSessionIDs: [VTCompressionSessionID] = []
    private var pending: [@Sendable (VTCompressionOutput) -> Void] = []
    private var retainedCallback: (@Sendable (VTCompressionOutput) -> Void)?
    private var holdInvalidate = false
    private let invalidateEntered = DispatchSemaphore(value: 0)
    private let invalidateRelease = DispatchSemaphore(value: 0)

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(
                creates: creates,
                sets: sets,
                encodes: encodes,
                hardwareCopyCount: hardwareCopyCount,
                completedSessionIDs: completedSessionIDs,
                invalidatedSessionIDs: invalidatedSessionIDs
            )
        }
    }

    func createSession(
        configuration: VTCompressionSessionCreationConfiguration
    ) -> (status: OSStatus, session: (any VTCompressionSessionHandle)?) {
        lock.withLock {
            creates.append(CreateRecord(
                codecType: configuration.codecType,
                encoderSpecification: configuration.encoderSpecification
            ))
            let status = createStatuses.isEmpty ? noErr : createStatuses.removeFirst()
            guard status == noErr else { return (status, nil) }
            defer { nextID += 1 }
            return (
                noErr,
                TestVTCompressionSession(id: VTCompressionSessionID(rawValue: nextID))
            )
        }
    }

    func setProperty(
        _ session: any VTCompressionSessionHandle,
        key: String,
        value: VTCompressionPropertyValue
    ) -> OSStatus {
        lock.withLock {
            sets.append(SetRecord(key: key, value: value))
            if unsupportedPropertyKeys.contains(key) { return kVTPropertyNotSupportedErr }
            return propertyStatuses.isEmpty ? noErr : propertyStatuses.removeFirst()
        }
    }

    func copyProperty(
        _ session: any VTCompressionSessionHandle,
        key: String
    ) -> VTCompressionPropertyCopyResult {
        lock.withLock {
            hardwareCopyCount += 1
            return hardwareResults.isEmpty ? .hardware : hardwareResults.removeFirst()
        }
    }

    func prepare(_ session: any VTCompressionSessionHandle) -> OSStatus {
        lock.withLock {
            prepareStatuses.isEmpty ? noErr : prepareStatuses.removeFirst()
        }
    }

    func encode(
        _ session: any VTCompressionSessionHandle,
        frame: VideoEncodingFrame,
        forceKeyFrame: Bool,
        output: @escaping @Sendable (VTCompressionOutput) -> Void
    ) -> VTCompressionSubmissionResult {
        let scripted: (OSStatus, VTCompressionOutput?) = lock.withLock {
            encodes.append(EncodeRecord(sequenceNumber: frame.identity.sequenceNumber))
            let status = encodeStatuses.isEmpty ? noErr : encodeStatuses.removeFirst()
            if status == noErr { pending.append(output) }
            return (status, synchronousOutput)
        }
        if let synchronous = scripted.1 {
            output(synchronous)
            synchronousOutputDelivered?()
        }
        if let concurrentOutputBeforeEncodeReturn {
            let callbackStarted = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                callbackStarted.signal()
                output(concurrentOutputBeforeEncodeReturn)
            }
            _ = callbackStarted.wait(timeout: .now() + 2)
        }
        return VTCompressionSubmissionResult(status: scripted.0, infoFlags: [])
    }

    func completeFrames(_ session: any VTCompressionSessionHandle) -> OSStatus {
        lock.withLock {
            completedSessionIDs.append(session.id)
            return noErr
        }
    }

    func invalidate(_ session: any VTCompressionSessionHandle) {
        let shouldHold = lock.withLock { () -> Bool in
            invalidatedSessionIDs.append(session.id)
            return holdInvalidate
        }
        invalidateEntered.signal()
        if shouldHold { invalidateRelease.wait() }
    }

    func holdNextInvalidate() { lock.withLock { holdInvalidate = true } }

    func waitUntilInvalidateEntered(timeout: TimeInterval = 2) -> Bool {
        invalidateEntered.wait(timeout: .now() + timeout) == .success
    }

    func releaseHeldInvalidate() {
        lock.withLock { holdInvalidate = false }
        invalidateRelease.signal()
    }

    func deliverFirst(_ output: VTCompressionOutput, retainingCallback: Bool = false) {
        let callback: (@Sendable (VTCompressionOutput) -> Void)? = lock.withLock {
            guard !pending.isEmpty else { return nil }
            let callback = pending.removeFirst()
            if retainingCallback { retainedCallback = callback }
            return callback
        }
        callback?(output)
    }

    func redeliverRetained(_ output: VTCompressionOutput) {
        lock.withLock { retainedCallback }?(output)
    }

    func drain() { workQueue.sync {} }
}

extension VTCompressionPropertyCopyResult {
    static let hardware = VTCompressionPropertyCopyResult(
        status: noErr,
        value: .boolean(true)
    )
}

final class EncodingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Result<HLSVideoEncodedOutput, VTVideoEncoderFailure>] = []
    func record(_ value: Result<HLSVideoEncodedOutput, VTVideoEncoderFailure>) {
        lock.withLock { stored.append(value) }
    }
    var results: [Result<HLSVideoEncodedOutput, VTVideoEncoderFailure>] {
        lock.withLock { stored }
    }
    var successes: [HLSVideoEncodedOutput] {
        results.compactMap { try? $0.get() }
    }
    var failures: [VTVideoEncoderFailure] {
        results.compactMap { result in
            guard case let .failure(error) = result else { return nil }
            return error
        }
    }
}

final class CancellationReceiptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool?
    var value: Bool? { lock.withLock { stored } }
    func record(_ value: Bool) { lock.withLock { stored = value } }
}

final class FinishRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Result<HLSVideoEncoderFinishReceipt, VTVideoEncoderFailure>] = []
    func record(_ value: Result<HLSVideoEncoderFinishReceipt, VTVideoEncoderFailure>) {
        lock.withLock { stored.append(value) }
    }
    var successes: [HLSVideoEncoderFinishReceipt] {
        lock.withLock { stored.compactMap { try? $0.get() } }
    }
}

struct TestRBSPBitWriter {
    private var bytes: [UInt8] = []
    private var currentByte: UInt8 = 0
    private var usedBitCount = 0

    mutating func append(bit: Bool) {
        currentByte = (currentByte << 1) | (bit ? 1 : 0)
        usedBitCount += 1
        if usedBitCount == 8 {
            bytes.append(currentByte)
            currentByte = 0
            usedBitCount = 0
        }
    }

    mutating func append(_ value: UInt64, bitCount: Int) {
        for shift in stride(from: bitCount - 1, through: 0, by: -1) {
            append(bit: value & (UInt64(1) << UInt64(shift)) != 0)
        }
    }

    mutating func appendUnsignedExpGolomb(_ value: UInt64) {
        let codeNumber = value + 1
        let bitCount = 64 - codeNumber.leadingZeroBitCount
        for _ in 1..<bitCount { append(bit: false) }
        append(codeNumber, bitCount: bitCount)
    }

    mutating func finish() -> [UInt8] {
        append(bit: true)
        while usedBitCount != 0 { append(bit: false) }
        return bytes
    }
}

final class VTEncoderLockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func increment() { lock.withLock { stored += 1 } }
    var value: Int { lock.withLock { stored } }
}
