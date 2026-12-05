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

final class VTVideoEncoderFormatAndFrameTests: VTVideoEncoderTestCase {
    func testBitratePolicyUsesExactTwoSecondMeasurementQualityFloorsAndFrozenEnvelope() throws {
        let cases: [(Int32, Int32, UInt8, HLSVideoDynamicRange, UInt64)] = [
            (1_280, 720, 8, .sdr, 5_000_000),
            (1_920, 1_080, 8, .sdr, 12_000_000),
            (3_840, 2_160, 8, .sdr, 30_000_000),
            (1_920, 1_080, 10, .sdr, 45_000_000),
            (1_920, 1_080, 10, .hlg, 45_000_000),
        ]
        for (width, height, bitDepth, dynamicRange, expectedAverage) in cases {
            let policy = try VTVideoBitratePolicy.freeze(
                firstTwoSecondsByteCount: 100,
                width: width,
                height: height,
                bitDepth: bitDepth,
                dynamicRange: dynamicRange
            )
            XCTAssertEqual(policy.averageBitsPerSecond, expectedAverage)
        }

        // 2 秒内 2,500,000 bytes = 10 Mbps；乘 1.10 后是 11 Mbps。
        let measured = try VTVideoBitratePolicy.freeze(
            firstTwoSecondsByteCount: 2_500_000,
            width: 1_280,
            height: 720,
            bitDepth: 8,
            dynamicRange: .sdr
        )
        XCTAssertEqual(measured.averageBitsPerSecond, 11_000_000)
        XCTAssertEqual(measured.payloadBitsPerSecond, 16_500_000)
        XCTAssertEqual(measured.dataRateLimitBytesPerSecond, 2_062_500)
        XCTAssertEqual(measured.overheadBitsPerSecond, 330_000)
        XCTAssertEqual(measured.declaredBitsPerSecond, 16_830_000)

        XCTAssertThrowsError(try VTVideoBitratePolicy.freeze(
            firstTwoSecondsByteCount: UInt64.max,
            width: 1_280,
            height: 720,
            bitDepth: 8,
            dynamicRange: .sdr
        )) { error in
            XCTAssertEqual(error as? VTVideoEncoderFailure, .arithmeticOverflow)
        }
    }

    func testCodecSelectionCoversNV12H264HEVCMainAndP010Main10() throws {
        let cases: [(OSType, Int32, Int32, VideoFormatMetadata.Transfer, VTVideoCodecProfile)] = [
            (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 1_920, 1_080, .bt709, .h264High),
            (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 3_840, 2_160, .bt709, .hevcMain),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 1_920, 1_080, .bt709, .hevcMain10),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 3_840, 2_160, .hlg, .hevcMain10),
            (kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, 3_840, 2_160, .pq, .hevcMain10),
        ]

        for (pixelFormat, width, height, transfer, expected) in cases {
            let api = FakeVTCompressionAPI()
            let encoder = try makeEncoder(
                api: api,
                format: makeFormat(
                    pixelFormat: pixelFormat,
                    width: width,
                    height: height,
                    transfer: transfer
                )
            )
            XCTAssertEqual(encoder.selectedProfile, expected)
            XCTAssertEqual(api.snapshot.creates.count, 1)
            encoder.cancel()
            api.drain()
        }
    }

    func testInvalidInputFailsBeforeSessionCreation() throws {
        let invalidFormats: [VideoEncodingInputFormatSignature] = [
            makeFormat(width: 3_841, height: 2_160),
            makeFormat(width: 3_840, height: 2_161),
            makeFormat(transfer: .unknown),
            makeFormat(primaries: .unknown),
            makeFormat(matrix: .unknown),
            makeFormat(range: .unknown),
            makeFormat(transfer: .hlg),
            makeFormat(
                pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                transfer: .hlg,
                primaries: .bt709,
                matrix: .bt709
            ),
        ]
        for format in invalidFormats {
            let api = FakeVTCompressionAPI()
            XCTAssertThrowsError(try makeEncoder(api: api, format: format))
            XCTAssertTrue(api.snapshot.creates.isEmpty)
        }

        let api = FakeVTCompressionAPI()
        XCTAssertThrowsError(try makeEncoder(
            api: api,
            frameRate: try XCTUnwrap(MediaRational(num: 60_001, den: 1_000))
        )) { error in
            XCTAssertEqual(error as? VTVideoEncoderFailure, .frameRateExceeded)
        }
        XCTAssertTrue(api.snapshot.creates.isEmpty)
    }

    func testFirstOutputRejectsMissingTruncatedOrMismatchedAVCCAndHVCC() throws {
        struct Fixture {
            let name: String
            let format: VideoEncodingInputFormatSignature
            let profile: VTVideoCodecProfile
            let atom: CodecConfigurationAtomFixture
        }
        let h264 = makeFormat()
        let hevcMain = makeFormat(width: 3_840, height: 2_160)
        let hevcMain10 = makeFormat(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        )
        let fixtures: [Fixture] = [
            .init(name: "缺少 avcC", format: h264, profile: .h264High, atom: .missing),
            .init(name: "截断 avcC", format: h264, profile: .h264High, atom: .bytes(Data([1, 100]))),
            .init(
                name: "H.264 profile 错误",
                format: h264,
                profile: .h264High,
                atom: .bytes(makeAVCC(profileIDC: 77, bitDepthMinus8: 0))
            ),
            .init(
                name: "H.264 bit depth 错误",
                format: h264,
                profile: .h264High,
                atom: .bytes(makeAVCC(profileIDC: 100, bitDepthMinus8: 2))
            ),
            .init(
                name: "H.264 avcC 与 SPS profile 不一致",
                format: h264,
                profile: .h264High,
                atom: .bytes(makeAVCC(
                    profileIDC: 100,
                    bitDepthMinus8: 0,
                    spsProfileIDC: 77
                ))
            ),
            .init(
                name: "H.264 avcC 与 SPS bit depth 不一致",
                format: h264,
                profile: .h264High,
                atom: .bytes(makeAVCC(
                    profileIDC: 100,
                    bitDepthMinus8: 0,
                    spsBitDepthMinus8: 2
                ))
            ),
            .init(
                name: "H.264 SPS 在 bit depth 后截断",
                format: h264,
                profile: .h264High,
                atom: .bytes(makeAVCC(
                    profileIDC: 100,
                    bitDepthMinus8: 0,
                    truncateSPSAfterBitDepth: true
                ))
            ),
            .init(name: "缺少 hvcC", format: hevcMain, profile: .hevcMain, atom: .missing),
            .init(name: "截断 hvcC", format: hevcMain, profile: .hevcMain, atom: .bytes(Data([1, 1]))),
            .init(
                name: "HEVC Main profile 错误",
                format: hevcMain,
                profile: .hevcMain,
                atom: .bytes(makeHVCC(
                    profileIDC: 2,
                    bitDepthMinus8: 0,
                    width: 3_840,
                    height: 2_160
                ))
            ),
            .init(
                name: "HEVC Main10 profile 错误",
                format: hevcMain10,
                profile: .hevcMain10,
                atom: .bytes(makeHVCC(profileIDC: 1, bitDepthMinus8: 2))
            ),
            .init(
                name: "HEVC Main10 bit depth 错误",
                format: hevcMain10,
                profile: .hevcMain10,
                atom: .bytes(makeHVCC(profileIDC: 2, bitDepthMinus8: 0))
            ),
            .init(
                name: "HEVC hvcC 与 SPS profile 不一致",
                format: hevcMain10,
                profile: .hevcMain10,
                atom: .bytes(makeHVCC(
                    profileIDC: 2,
                    bitDepthMinus8: 2,
                    spsProfileIDC: 1
                ))
            ),
            .init(
                name: "HEVC SPS 在 bit depth 后截断",
                format: hevcMain10,
                profile: .hevcMain10,
                atom: .bytes(makeHVCC(
                    profileIDC: 2,
                    bitDepthMinus8: 2,
                    truncateSPSAfterBitDepth: true
                ))
            ),
            .init(
                name: "HEVC SPS 缺少 emulation prevention",
                format: hevcMain10,
                profile: .hevcMain10,
                atom: .bytes(makeHVCC(
                    profileIDC: 2,
                    bitDepthMinus8: 2,
                    escapeSequenceParameterSet: false
                ))
            ),
            .init(
                name: "HEVC hvcC 与 SPS bit depth 不一致",
                format: hevcMain10,
                profile: .hevcMain10,
                atom: .bytes(makeHVCC(
                    profileIDC: 2,
                    bitDepthMinus8: 2,
                    spsBitDepthMinus8: 0
                ))
            ),
            .init(
                name: "HEVC hvcC 与 SPS constraint flags 不一致",
                format: hevcMain10,
                profile: .hevcMain10,
                atom: .bytes(makeHVCC(
                    profileIDC: 2,
                    bitDepthMinus8: 2,
                    constraintIndicatorFlags: 1 << 47,
                    spsConstraintIndicatorFlags: 0
                ))
            ),
        ]

        for fixture in fixtures {
            let api = FakeVTCompressionAPI()
            api.hardwareResults = [.hardware, .hardware]
            let encoder = try makeEncoder(api: api, format: fixture.format)
            XCTAssertEqual(encoder.selectedProfile, fixture.profile, fixture.name)
            let recorder = EncodingRecorder()
            encoder.encode(frame: try makeFrame(id: 1, format: fixture.format)) {
                recorder.record($0)
            }
            api.drain()
            api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
                format: fixture.format,
                profile: fixture.profile,
                atom: fixture.atom
            )))
            api.drain()

            XCTAssertTrue(recorder.successes.isEmpty, fixture.name)
            XCTAssertEqual(recorder.failures, [.unexpectedOutputFormat], fixture.name)
            XCTAssertEqual(encoder.terminal, .failed(.unexpectedOutputFormat), fixture.name)
            XCTAssertEqual(api.snapshot.hardwareCopyCount, 1, fixture.name)
        }
    }

    func testFirstOutputAcceptsValidH264SequenceParameterSetExtension() throws {
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1)) { recorder.record($0) }
        api.drain()

        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            atom: .bytes(makeAVCC(
                profileIDC: 100,
                bitDepthMinus8: 0,
                sequenceParameterSetExtensions: [[0x6D, 0x80]]
            ))
        )))
        api.drain()

        XCTAssertEqual(recorder.successes.map(\.sourceIdentity.accessUnitID), [1])
        XCTAssertNil(encoder.terminal)
    }

    func testBT2020TransferAliasMatchesFrozenBT709OnInputAndOutput() throws {
        let format = makeFormat()
        let pixelBuffer = try makePixelBuffer(format: format)
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_2020,
            .shouldPropagate
        )
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api, format: format)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(
            id: 1,
            format: format,
            pixelBuffer: pixelBuffer
        )) { recorder.record($0) }
        api.drain()

        XCTAssertEqual(api.snapshot.encodes.count, 1)
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            mutateExtensions: {
                $0[kCMFormatDescriptionExtension_TransferFunction as String] =
                    kCMFormatDescriptionTransferFunction_ITU_R_2020
            }
        )))
        api.drain()

        XCTAssertEqual(recorder.successes.map(\.sourceIdentity.accessUnitID), [1])
        XCTAssertNil(encoder.terminal)
    }

    func testHEVCConfigurationAcceptsEscaped03Payload() throws {
        let format = makeFormat(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        )
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api, format: format)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1, format: format)) {
            recorder.record($0)
        }
        api.drain()

        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            format: format,
            profile: .hevcMain10,
            atom: .bytes(makeHVCC(
                profileIDC: 2,
                bitDepthMinus8: 2,
                compatibilityFlags: 0x0000_0300
            ))
        )))
        api.drain()

        XCTAssertEqual(recorder.successes.map(\.sourceIdentity.accessUnitID), [1])
        XCTAssertNil(encoder.terminal)
    }

    func testFirstOutputRequiresExactTypedColorExtensions() throws {
        typealias Mutation = (inout [String: Any]) -> Void
        let format = makeFormat()
        let fixtures: [(String, Mutation)] = [
            ("缺少 primaries", { $0.removeValue(
                forKey: kCMFormatDescriptionExtension_ColorPrimaries as String
            ) }),
            ("缺少 transfer", { $0.removeValue(
                forKey: kCMFormatDescriptionExtension_TransferFunction as String
            ) }),
            ("缺少 matrix", { $0.removeValue(
                forKey: kCMFormatDescriptionExtension_YCbCrMatrix as String
            ) }),
            ("primaries 不匹配", { $0[
                kCMFormatDescriptionExtension_ColorPrimaries as String
            ] = kCMFormatDescriptionColorPrimaries_ITU_R_2020 }),
            ("transfer 类型错误", { $0[
                kCMFormatDescriptionExtension_TransferFunction as String
            ] = NSNumber(value: 1) }),
            ("matrix 不匹配", { $0[
                kCMFormatDescriptionExtension_YCbCrMatrix as String
            ] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 }),
            ("full-range 类型错误", { $0[
                kCMFormatDescriptionExtension_FullRangeVideo as String
            ] = NSNumber(value: 0) }),
            ("full-range 不匹配", { $0[
                kCMFormatDescriptionExtension_FullRangeVideo as String
            ] = kCFBooleanTrue }),
        ]

        for (name, mutation) in fixtures {
            try assertFirstOutputRejected(
                name,
                format: format,
                profile: .h264High,
                mutateExtensions: mutation
            )
        }
    }

    func testFirstOutputUsesCompressedVideoRangeAndSPSChromaDefaultsWithoutCMExtensions()
        throws {
        let format = makeFormat()
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api, format: format)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1, format: format)) {
            recorder.record($0)
        }
        api.drain()
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            format: format,
            profile: .h264High,
            mutateExtensions: {
                $0.removeValue(
                    forKey: kCMFormatDescriptionExtension_FullRangeVideo as String)
                $0.removeValue(
                    forKey: kCMFormatDescriptionExtension_ChromaLocationTopField as String)
                $0.removeValue(
                    forKey: kCMFormatDescriptionExtension_ChromaLocationBottomField as String)
            }
        )))
        api.drain()

        XCTAssertEqual(recorder.successes.map(\.sourceIdentity.accessUnitID), [1])
        XCTAssertNil(encoder.terminal)
    }

    func testFirstOutputCannotDefaultMissingCompressedRangeForFullRangeInput() throws {
        let format = makeFormat(
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        try assertFirstOutputRejected(
            "full-range输入不能把缺失压缩扩展解释为full",
            format: format,
            profile: .h264High
        ) {
            $0.removeValue(forKey: kCMFormatDescriptionExtension_FullRangeVideo as String)
        }
    }

    func testFirstOutputRejectsExplicitUnsupportedSPSChromaInsteadOfDefaultingLeft()
        throws {
        let format = makeFormat()
        let unsupported = makeH264SequenceParameterSet(
            profileIDC: 100,
            bitDepthMinus8: 0,
            truncateAfterBitDepth: false,
            chromaLocationType: 3
        )
        let unsupportedProof = try VideoSequenceParameterSetInspector.inspectH264(unsupported)
        XCTAssertEqual(unsupportedProof.width, 1_920)
        XCTAssertEqual(unsupportedProof.height, 1_080)
        XCTAssertTrue(unsupportedProof.chromaLocationWasPresent)
        XCTAssertNil(unsupportedProof.effectiveChromaLocation)

        try assertFirstOutputRejected(
            "SPS显式chroma_sample_loc_type=3不能解释为缺省Left",
            format: format,
            profile: .h264High,
            atom: .bytes(makeAVCC(
                profileIDC: 100,
                bitDepthMinus8: 0,
                spsChromaLocationType: 3
            )),
            mutateExtensions: { _ in }
        )
    }

    func testFirstOutputRejectsConflictingEffectiveChromaAcrossMultipleSPS() throws {
        let format = makeFormat()
        let left = makeH264SequenceParameterSet(
            profileIDC: 100,
            bitDepthMinus8: 0,
            truncateAfterBitDepth: false
        )
        let center = makeH264SequenceParameterSet(
            profileIDC: 100,
            bitDepthMinus8: 0,
            truncateAfterBitDepth: false,
            sequenceParameterSetID: 1,
            chromaLocationType: 1
        )
        let leftProof = try VideoSequenceParameterSetInspector.inspectH264(left)
        let centerProof = try VideoSequenceParameterSetInspector.inspectH264(center)
        for proof in [leftProof, centerProof] {
            XCTAssertEqual(proof.width, 1_920)
            XCTAssertEqual(proof.height, 1_080)
        }
        XCTAssertFalse(leftProof.chromaLocationWasPresent)
        XCTAssertEqual(leftProof.effectiveChromaLocation, .left)
        XCTAssertTrue(centerProof.chromaLocationWasPresent)
        XCTAssertEqual(centerProof.effectiveChromaLocation, .center)

        try assertFirstOutputRejected(
            "多个SPS的有效Left/Center色度事实冲突必须拒绝",
            format: format,
            profile: .h264High,
            atom: .bytes(makeAVCC(
                profileIDC: 100,
                bitDepthMinus8: 0,
                additionalSequenceParameterSets: [center]
            )),
            mutateExtensions: { _ in }
        )
    }

    func testFirstOutputRequiresDeclaredPASPCLAPHDRAndChromaExtensions() throws {
        typealias Mutation = (inout [String: Any]) -> Void
        let mastering = Data((0..<24).map(UInt8.init))
        let light = Data([0, 1, 2, 3])
        let format = makeFormat(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            transfer: .pq,
            cleanAperture: makeCleanAperture(),
            sampleAspectRatio: MediaRational(num: 4, den: 3),
            masteringDisplay: mastering,
            contentLightLevel: light
        )
        let fixtures: [(String, Mutation)] = [
            ("缺少 pasp", { $0.removeValue(
                forKey: kCMFormatDescriptionExtension_PixelAspectRatio as String
            ) }),
            ("pasp 数值溢出", { $0[
                kCMFormatDescriptionExtension_PixelAspectRatio as String
            ] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String:
                    NSNumber(value: Int64.max),
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String:
                    NSNumber(value: 3),
            ] }),
            ("缺少 clap", { $0.removeValue(
                forKey: kCMFormatDescriptionExtension_CleanAperture as String
            ) }),
            ("clap rational 截断", { extensions in
                var clap = extensions[
                    kCMFormatDescriptionExtension_CleanAperture as String
                ] as! [String: Any]
                clap[kCMFormatDescriptionKey_CleanApertureWidthRational as String] = [1_880]
                extensions[kCMFormatDescriptionExtension_CleanAperture as String] = clap
            }),
            ("缺少 MDCV", { $0.removeValue(
                forKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String
            ) }),
            ("MDCV 值不匹配", { $0[
                kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String
            ] = Data(repeating: 0, count: 24) }),
            ("缺少 CLLI", { $0.removeValue(
                forKey: kCMFormatDescriptionExtension_ContentLightLevelInfo as String
            ) }),
            ("CLLI 类型错误", { $0[
                kCMFormatDescriptionExtension_ContentLightLevelInfo as String
            ] = "00010203" }),
            ("chroma 值不匹配", { $0[
                kCMFormatDescriptionExtension_ChromaLocationTopField as String
            ] = kCMFormatDescriptionChromaLocation_Center }),
        ]

        for (name, mutation) in fixtures {
            try assertFirstOutputRejected(
                name,
                format: format,
                profile: .hevcMain10,
                mutateExtensions: mutation
            )
        }
    }

    func testFirstOutputAcceptsDeclaredPASPCLAPHDRAndChromaExtensions() throws {
        let format = makeRichMetadataFormat()
        let api = FakeVTCompressionAPI()
        api.hardwareResults = [.hardware, .hardware]
        let encoder = try makeEncoder(api: api, format: format)
        XCTAssertEqual(encoder.selectedProfile, .hevcMain10)
        let recorder = EncodingRecorder()
        encoder.encode(frame: try makeFrame(id: 1, format: format)) {
            recorder.record($0)
        }
        api.drain()

        XCTAssertEqual(api.snapshot.encodes.count, 1, "CV 四标量 clap 必须通过输入校验")
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertNil(encoder.terminal)
        guard api.snapshot.encodes.count == 1, recorder.failures.isEmpty else { return }
        api.deliverFirst(.success(sampleBuffer: try makeCompressedSampleBuffer(
            format: format,
            profile: .hevcMain10
        )))
        api.drain()

        XCTAssertEqual(recorder.successes.map(\.sourceIdentity.accessUnitID), [1])
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertNotNil(recorder.successes.first?.hardwareProof)
        XCTAssertNil(encoder.terminal)
        XCTAssertEqual(api.snapshot.hardwareCopyCount, 2)
    }

    func testInputAttachmentsRejectMalformedMetadataWithoutCoreVideoSetters() {
        typealias Mutation = (inout [String: Any]) -> Void
        let format = makeRichMetadataFormat()
        let baseline = makeInputAttachmentDictionary(format: format)
        XCTAssertTrue(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
            attachment: { baseline[$0 as String] }, expected: format
        ))
        // CoreVideo 可能在 setter 内抛 NSException；畸形类型只送入纯解析器。
        let fixtures: [(String, Mutation)] = [
            ("primaries 类型错误", { $0[kCVImageBufferColorPrimariesKey as String] = 1 }),
            ("transfer 类型错误", { $0[kCVImageBufferTransferFunctionKey as String] =
                NSNumber(value: 1) }),
            ("matrix 类型错误", { $0[kCVImageBufferYCbCrMatrixKey as String] = true }),
            ("top chroma 类型错误", { $0[kCVImageBufferChromaLocationTopFieldKey as String] = 1 }),
            ("bottom chroma 类型错误", { $0[kCVImageBufferChromaLocationBottomFieldKey as String] =
                Data() }),
            ("pasp 类型错误", { $0[kCVImageBufferPixelAspectRatioKey as String] = "bad" }),
            ("clap 类型错误", { $0[kCVImageBufferCleanApertureKey as String] = "bad" }),
            ("MDCV 长度错误", { $0[kCVImageBufferMasteringDisplayColorVolumeKey as String] =
                Data(repeating: 0, count: 23) }),
            ("MDCV 类型错误", { $0[kCVImageBufferMasteringDisplayColorVolumeKey as String] =
                "00010203" }),
            ("CLLI 长度错误", { $0[kCVImageBufferContentLightLevelInfoKey as String] =
                Data(repeating: 0, count: 3) }),
            ("CLLI 类型错误", { $0[kCVImageBufferContentLightLevelInfoKey as String] =
                "00010203" }),
        ]
        for (name, mutation) in fixtures {
            var attachments = baseline
            mutation(&attachments)
            XCTAssertFalse(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
                attachment: { attachments[$0 as String] }, expected: format
            ), name)
        }

        let invalidSpacing: [(String, Any)] = [
            ("零", NSNumber(value: 0)),
            ("负数", NSNumber(value: -1)),
            ("非整数", NSNumber(value: 1.5)),
            ("Bool", NSNumber(value: true)),
            ("Int32 溢出", NSNumber(value: Int64.max)),
            ("字符串", "3"),
        ]
        for key in [kCVImageBufferPixelAspectRatioHorizontalSpacingKey,
                    kCVImageBufferPixelAspectRatioVerticalSpacingKey] {
            for (name, value) in invalidSpacing {
                var attachments = baseline
                var aspect = baseline[kCVImageBufferPixelAspectRatioKey as String] as! [String: Any]
                aspect[key as String] = value
                attachments[kCVImageBufferPixelAspectRatioKey as String] = aspect
                XCTAssertFalse(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
                    attachment: { attachments[$0 as String] }, expected: format
                ), "\(key): \(name)")
            }
        }
    }

    func testInputCleanApertureRequiresExactFiniteScalarsAndConsistentOptionalRationals() {
        let format = makeRichMetadataFormat()
        let aperture = makeCleanAperture()
        let baseline = makeInputAttachmentDictionary(format: format)
        let scalars = makeInputCleanApertureDictionary(aperture)
        let fields: [(CFString, CFString, Int32, Int32)] = [
            (kCVImageBufferCleanApertureWidthKey,
             kCMFormatDescriptionKey_CleanApertureWidthRational, 1_880, 1),
            (kCVImageBufferCleanApertureHeightKey,
             kCMFormatDescriptionKey_CleanApertureHeightRational, 1_060, 1),
            (kCVImageBufferCleanApertureHorizontalOffsetKey,
             kCMFormatDescriptionKey_CleanApertureHorizontalOffsetRational, 1, 2),
            (kCVImageBufferCleanApertureVerticalOffsetKey,
             kCMFormatDescriptionKey_CleanApertureVerticalOffsetRational, -1, 2),
        ]
        func matches(_ clap: [String: Any]) -> Bool {
            var attachments = baseline
            attachments[kCVImageBufferCleanApertureKey as String] = clap
            return VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
                attachment: { attachments[$0 as String] }, expected: format
            )
        }
        XCTAssertTrue(matches(scalars), "CV 合法输入不依赖 CM rational 补充键")
        var matchingRationals = scalars
        for (_, rationalKey, numerator, denominator) in fields {
            matchingRationals[rationalKey as String] = [
                NSNumber(value: numerator * 2), NSNumber(value: denominator * 2),
            ]
        }
        XCTAssertTrue(matches(matchingRationals), "等值未约分 rational 也必须匹配")

        for (scalarKey, rationalKey, numerator, denominator) in fields {
            var partialRationals = scalars
            partialRationals[rationalKey as String] = matchingRationals[rationalKey as String]
            XCTAssertTrue(matches(partialRationals), "可只提供一个匹配的 rational 补充键")
            let value = Double(numerator) / Double(denominator)
            let invalidScalars: [(String, Any?)] = [
                ("缺失", nil),
                ("Bool", NSNumber(value: true)),
                ("字符串", String(value)),
                ("NaN", NSNumber(value: Double.nan)),
                ("正无穷", NSNumber(value: Double.infinity)),
                ("负无穷", NSNumber(value: -Double.infinity)),
                ("一 ULP 偏差", NSNumber(value: value.nextUp)),
            ]
            for (name, invalid) in invalidScalars {
                var clap = matchingRationals
                clap[scalarKey as String] = invalid
                XCTAssertFalse(matches(clap), "\(scalarKey): \(name)，不能退回匹配的 rational")
            }
            let invalidRationals: [(String, Any)] = [
                ("数值冲突", [NSNumber(value: numerator + 1), NSNumber(value: denominator)]),
                ("类型错误", "bad"),
                ("截断", [NSNumber(value: numerator)]),
                ("零分母", [NSNumber(value: numerator), NSNumber(value: 0)]),
                ("负分母", [NSNumber(value: numerator), NSNumber(value: -denominator)]),
                ("Bool", [NSNumber(value: true), NSNumber(value: denominator)]),
                ("非整数", [NSNumber(value: 1.5), NSNumber(value: denominator)]),
                ("Int32 溢出", [NSNumber(value: Int64.max), NSNumber(value: denominator)]),
            ]
            for (name, invalid) in invalidRationals {
                var clap = scalars
                clap[rationalKey as String] = invalid
                XCTAssertFalse(matches(clap), "\(rationalKey): \(name)，不能忽略补充事实")
            }
        }

        let noApertureFormat = makeFormat()
        var unexpected = makeInputAttachmentDictionary(format: noApertureFormat)
        XCTAssertTrue(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
            attachment: { unexpected[$0 as String] }, expected: noApertureFormat
        ))
        unexpected[kCVImageBufferCleanApertureKey as String] = scalars
        XCTAssertFalse(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
            attachment: { unexpected[$0 as String] }, expected: noApertureFormat
        ), "冻结格式未声明 clap 时不得接受额外附件")

        // Bool 的数值即使恰好等于冻结标量，也不构成合法 CFNumber。
        let unitAperture = HLSCleanApertureSignature(
            width: MediaRational(num: 1, den: 1)!,
            height: MediaRational(num: 1, den: 1)!,
            horizontalOffset: SignedMediaRational(num: 1, den: 1)!,
            verticalOffset: SignedMediaRational(num: 0, den: 1)!
        )
        let unitFormat = makeFormat(cleanAperture: unitAperture)
        let unitAttachments = makeInputAttachmentDictionary(format: unitFormat)
        XCTAssertTrue(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
            attachment: { unitAttachments[$0 as String] }, expected: unitFormat
        ))
        for (scalarKey, _, _, _) in fields {
            var attachments = unitAttachments
            var clap = makeInputCleanApertureDictionary(unitAperture)
            clap[scalarKey as String] = NSNumber(
                value: (scalarKey as String) != (kCVImageBufferCleanApertureVerticalOffsetKey as String)
            )
            attachments[kCVImageBufferCleanApertureKey as String] = clap
            XCTAssertFalse(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
                attachment: { attachments[$0 as String] }, expected: unitFormat
            ), "\(scalarKey)：不能把 Bool 当作数值相同的标量")
        }
    }

    func testInputPixelBufferAttachmentsMustMatchFrozenSignatureBeforeNativeEncode() throws {
        typealias Mutation = (CVPixelBuffer) -> Void
        let mastering = Data((0..<24).map(UInt8.init))
        let light = Data([0, 1, 2, 3])
        let format = makeFormat(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            transfer: .pq,
            cleanAperture: makeCleanAperture(),
            sampleAspectRatio: MediaRational(num: 4, den: 3),
            masteringDisplay: mastering,
            contentLightLevel: light
        )
        let fixtures: [(String, Mutation)] = [
            ("缺少 primaries", { CVBufferRemoveAttachment(
                $0, kCVImageBufferColorPrimariesKey
            ) }),
            ("transfer 值不匹配", { CVBufferSetAttachment(
                $0, kCVImageBufferTransferFunctionKey,
                kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate
            ) }),
            ("matrix 不匹配", { CVBufferSetAttachment(
                $0, kCVImageBufferYCbCrMatrixKey,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate
            ) }),
            ("缺少 bottom chroma", { CVBufferRemoveAttachment(
                $0, kCVImageBufferChromaLocationBottomFieldKey
            ) }),
            ("pasp 值不匹配", { CVBufferSetAttachment(
                $0,
                kCVImageBufferPixelAspectRatioKey,
                [
                    kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String: 4,
                    kCVImageBufferPixelAspectRatioVerticalSpacingKey as String: 5,
                ] as CFDictionary,
                .shouldPropagate
            ) }),
            ("clap 值不匹配", { CVBufferSetAttachment(
                $0, kCVImageBufferCleanApertureKey,
                [
                    kCVImageBufferCleanApertureWidthKey as String: 1_878,
                    kCVImageBufferCleanApertureHeightKey as String: 1_060,
                    kCVImageBufferCleanApertureHorizontalOffsetKey as String: 0.5,
                    kCVImageBufferCleanApertureVerticalOffsetKey as String: -0.5,
                ] as CFDictionary, .shouldPropagate
            ) }),
            ("MDCV 值不匹配", { CVBufferSetAttachment(
                $0, kCVImageBufferMasteringDisplayColorVolumeKey,
                Data(repeating: 0, count: 24) as CFData, .shouldPropagate
            ) }),
            ("缺少 CLLI", { CVBufferRemoveAttachment(
                $0, kCVImageBufferContentLightLevelInfoKey
            ) }),
        ]

        for (name, mutation) in fixtures {
            let api = FakeVTCompressionAPI()
            let encoder = try makeEncoder(api: api, format: format)
            let pixelBuffer = try makePixelBuffer(format: format)
            XCTAssertTrue(VTVideoEncoder.inputAttachmentsMatchFrozenFormat(
                attachment: { CVBufferCopyAttachment(pixelBuffer, $0, nil) },
                expected: format
            ), "\(name)：合法输入附件读回必须先通过校验")
            mutation(pixelBuffer)
            let recorder = EncodingRecorder()
            encoder.encode(frame: try makeFrame(
                id: 1,
                format: format,
                pixelBuffer: pixelBuffer
            )) { recorder.record($0) }
            api.drain()

            XCTAssertTrue(api.snapshot.encodes.isEmpty, name)
            XCTAssertEqual(recorder.failures, [.inputFormatChanged], name)
            XCTAssertEqual(encoder.terminal, .failed(.inputFormatChanged), name)
        }
    }
}
