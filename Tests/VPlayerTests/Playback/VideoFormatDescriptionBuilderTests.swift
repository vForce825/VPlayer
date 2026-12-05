// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class VideoFormatDescriptionBuilderTests: XCTestCase, VideoAssemblerTestSupport {
    func testAnnexBMeasurementAccountsForThreeByteStartCodeGrowth() throws {
        let data = Data([0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xCE])
        let envelope = try AnnexBScanner.measureLengthPrefixedOutput(data.span, codec: .h264)
        XCTAssertEqual(envelope.lengthPrefixedBytes, 12)
        XCTAssertEqual(envelope.parameterSetBytes, 4)
        XCTAssertEqual(envelope.parameterSetCount, 2)
    }

    func testScannerHandlesH264HEVCZerosAndRejectsMalformedAndOversizedUnits() throws {
        let h264 = Data([0, 0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xCE, 0, 0])
        let h264Result = try AnnexBScanner.scan(h264, codec: .h264)
        XCTAssertEqual(h264Result.parameterSets, [Data([0x67, 0x42]), Data([0x68, 0xCE])])
        XCTAssertEqual(h264Result.lengthPrefixedData, Data([
            0, 0, 0, 2, 0x67, 0x42,
            0, 0, 0, 2, 0x68, 0xCE,
        ]))

        let hevc = Data([
            0, 0, 0, 1, 32 << 1, 1,
            0, 0, 1, 33 << 1, 1,
            0, 0, 0, 1, 34 << 1, 1,
        ])
        XCTAssertEqual(
            try AnnexBScanner.scan(hevc, codec: .hevc).parameterSets.count,
            3
        )

        for malformed in [
            Data([0x65, 1]),
            Data([0, 0, 1]),
            Data([0, 0, 1, 0, 0, 1, 0x65]),
        ] {
            XCTAssertThrowsError(try AnnexBScanner.scan(malformed, codec: .h264)) { error in
                XCTAssertEqual(error as? PlaybackCoreError, .videoDecode(AnnexBScanner.invalidDataErrorCode))
            }
        }
        XCTAssertThrowsError(
            try AnnexBScanner.scan(
                Data(count: AnnexBScanner.maximumAccessUnitBytes + 1),
                codec: .h264
            )
        )
    }

    func testScannerRejectsOneByteHEVCNALHeader() throws {
        XCTAssertThrowsError(
            try AnnexBScanner.scan(Data([0, 0, 0, 1, 0x40]), codec: .hevc)
        ) { error in
            XCTAssertEqual(
                error as? PlaybackCoreError,
                .videoDecode(AnnexBScanner.invalidDataErrorCode)
            )
        }
    }

    func testHEVCBuilderCreatesRealFormatAndReadySample() throws {
        let description = try VideoFormatDescriptionBuilder.make(
            codec: .hevc,
            parameterSets: [
                AssemblerTestFixtures.hevcVPS,
                AssemblerTestFixtures.hevcSPS,
                AssemblerTestFixtures.hevcPPS,
            ]
        )
        XCTAssertEqual(
            CMFormatDescriptionGetMediaSubType(description),
            kCMVideoCodecType_HEVC
        )
        let scan = try AnnexBScanner.scan(
            AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false),
            codec: .hevc
        )
        let sample = try SampleBufferBuilder.makeVideo(
            data: scan.lengthPrefixedData,
            formatDescription: description,
            presentationTimeStamp: CMTime(value: 1, timescale: 1),
            decodeTimeStamp: .invalid,
            duration: .invalid,
            isRandomAccess: true
        )
        XCTAssertTrue(CMSampleBufferDataIsReady(sample))
        XCTAssertEqual(try copiedSampleData(sample), scan.lengthPrefixedData)
        XCTAssertEqual(CMSampleBufferGetFormatDescription(sample), description)
    }

    func testExactTimestampConversionPreservesNegativeAndAbsentAndRejectsNonIntegral() throws {
        let timeBase = try XCTUnwrap(MediaRational(num: 1, den: 90_000))
        XCTAssertThrowsError(
            try exactTicks(
                CMTime(value: Int64.min, timescale: 90_000),
                timeBase: timeBase
            )
        ) { error in
            XCTAssertEqual(
                error as? PlaybackCoreError,
                .videoDecode(CompressedVideoAssembler.invalidInputErrorCode)
            )
        }
        let factory = ScriptedFFmpegParserFactory()
        let tracks = try AssemblerTestFixtures.videoTracks()
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { _ in },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks)
        )

        try subject.push(AssemblerTestFixtures.videoPacket(
            pts: CMTime(value: -1, timescale: 30),
            dts: .invalid
        ))
        XCTAssertEqual(factory.handles[0].pushCount, 1)
        XCTAssertThrowsError(try subject.push(AssemblerTestFixtures.videoPacket(
            pts: CMTime(value: 1, timescale: 60_000),
            dts: .invalid
        ))) { error in
            XCTAssertEqual(
                error as? PlaybackCoreError,
                .videoDecode(CompressedVideoAssembler.invalidInputErrorCode)
            )
        }
        XCTAssertThrowsError(try subject.push(AssemblerTestFixtures.videoPacket(
            pts: CMTime(value: Int64.min, timescale: 90_000),
            dts: .invalid
        ))) { error in
            XCTAssertEqual(
                error as? PlaybackCoreError,
                .videoDecode(CompressedVideoAssembler.invalidInputErrorCode)
            )
        }
        XCTAssertEqual(factory.handles[0].pushCount, 1)
    }

    func testMonotonicDTSClampingAndExtrapolation() throws {
        let tracks = try AssemblerTestFixtures.videoTracks()
        var emittedAUs: [CompressedVideoAccessUnit] = []
        let assembler = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { event in
                if case let .accessUnit(au) = event {
                    emittedAUs.append(au)
                }
            },
            formatState: AssemblyFormatState(trackSet: tracks)
        )
        let firstInput = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true,
            nal: Data([0x65, 0x88, 0x84])
        )
        let secondInput = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false,
            nal: Data([0x41, 0x9A, 0x22])
        )
        try assembler.push(AssemblerTestFixtures.videoPacket(
            data: firstInput,
            pts: CMTime(value: 93_000, timescale: 90_000),
            dts: CMTime(value: 90_000, timescale: 90_000)
        ))
        try assembler.push(AssemblerTestFixtures.videoPacket(
            data: secondInput,
            pts: CMTime(value: 96_000, timescale: 90_000),
            dts: CMTime(value: 90_000, timescale: 90_000)
        ))
        try assembler.drain()
        XCTAssertGreaterThanOrEqual(emittedAUs.count, 2)
        if emittedAUs.count >= 2 {
            var timing0 = CMSampleTimingInfo()
            var timing1 = CMSampleTimingInfo()
            XCTAssertEqual(CMSampleBufferGetSampleTimingInfoArray(emittedAUs[0].sampleBuffer, entryCount: 1, arrayToFill: &timing0, entriesNeededOut: nil), noErr)
            XCTAssertEqual(CMSampleBufferGetSampleTimingInfoArray(emittedAUs[1].sampleBuffer, entryCount: 1, arrayToFill: &timing1, entriesNeededOut: nil), noErr)
            XCTAssertTrue(timing0.decodeTimeStamp.isValid)
            XCTAssertTrue(timing1.decodeTimeStamp.isValid)
            XCTAssertEqual(CMTimeCompare(timing1.decodeTimeStamp, timing0.decodeTimeStamp), 1, "DTS of second AU must be strictly greater than first AU even if source DTS was duplicate")
        }
    }
}
