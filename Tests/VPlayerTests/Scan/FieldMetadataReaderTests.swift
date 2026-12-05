// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreFoundation
import CoreMedia
import CoreVideo
import XCTest
import VPlayerPlayback

final class FieldMetadataReaderTests: XCTestCase {
    func testFFmpegDisplayOrderMappingCoversEveryCodedValue() {
        let expectations: [(CodedFieldOrder, ResolvedFieldOrder)] = [
            (.unknown, order(.top, confidence: .assumed, source: .none)),
            (.progressive, order(.top, confidence: .assumed, source: .none)),
            (.tt, order(.top, confidence: .signaled, source: .parser)),
            (.bb, order(.bottom, confidence: .signaled, source: .parser)),
            (.tb, order(.bottom, confidence: .signaled, source: .parser)),
            (.bt, order(.top, confidence: .signaled, source: .parser)),
        ]

        for (coded, expected) in expectations {
            XCTAssertEqual(ResolvedFieldOrder(coded: coded), expected, "coded order: \(coded)")
        }
    }

    func testFieldCountTwoWithoutDetailDoesNotClaimOrder() throws {
        let format = try VideoTestFactories.formatDescription(fieldCount: number(2))

        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: format, pixelBuffer: nil),
            FieldMetadataEvidence(fieldCount: 2, fieldOrder: nil, source: .formatDescription)
        )
    }

    func testAllRecognizedCoreVideoDetailsMapToSignaledDisplayOrder() throws {
        let expectations: [(CFString, FieldParity)] = [
            (kCVImageBufferFieldDetailTemporalTopFirst, .top),
            (kCVImageBufferFieldDetailTemporalBottomFirst, .bottom),
            (kCVImageBufferFieldDetailSpatialFirstLineEarly, .top),
            (kCVImageBufferFieldDetailSpatialFirstLineLate, .bottom),
        ]

        for (detail, expectedParity) in expectations {
            let pixelBuffer = try VideoTestFactories.nv12(
                fieldCount: number(2),
                detail: detail
            )
            XCTAssertEqual(
                FieldMetadataReader().read(formatDescription: nil, pixelBuffer: pixelBuffer),
                FieldMetadataEvidence(
                    fieldCount: 2,
                    fieldOrder: order(expectedParity, confidence: .signaled, source: .pixelBuffer),
                    source: .pixelBuffer
                ),
                "detail: \(detail)"
            )
        }
    }

    func testPixelBufferTemporalBottomFirstOverridesConflictingFormatSpatialTopHint() throws {
        let format = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailSpatialFirstLineEarly
        )
        let pixelBuffer = try VideoTestFactories.nv12(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailTemporalBottomFirst
        )

        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: format, pixelBuffer: pixelBuffer),
            FieldMetadataEvidence(
                fieldCount: 2,
                fieldOrder: order(.bottom, confidence: .signaled, source: .pixelBuffer),
                source: .pixelBuffer
            )
        )
    }

    func testFormatDescriptionIsUsedWhenPixelBufferHasNoFieldMetadata() throws {
        let format = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailTemporalTopFirst
        )
        let pixelBuffer = try VideoTestFactories.nv12()

        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: format, pixelBuffer: pixelBuffer),
            FieldMetadataEvidence(
                fieldCount: 2,
                fieldOrder: order(.top, confidence: .signaled, source: .formatDescription),
                source: .formatDescription
            )
        )
    }

    func testFieldCountOtherThanTwoDiscardsRecognizedDetail() throws {
        let pixelBuffer = try VideoTestFactories.nv12(
            fieldCount: number(1),
            detail: kCVImageBufferFieldDetailTemporalBottomFirst
        )

        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: nil, pixelBuffer: pixelBuffer),
            FieldMetadataEvidence(fieldCount: 1, fieldOrder: nil, source: .pixelBuffer)
        )
    }

    func testDetailWithoutCountDoesNotClaimOrderOrBorrowFormatCount() throws {
        let format = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailTemporalTopFirst
        )
        let pixelBuffer = try VideoTestFactories.nv12(
            detail: kCVImageBufferFieldDetailTemporalBottomFirst
        )

        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: format, pixelBuffer: pixelBuffer),
            FieldMetadataEvidence(fieldCount: nil, fieldOrder: nil, source: .pixelBuffer)
        )
    }

    func testPixelCountWithoutDetailDoesNotBorrowFormatDetail() throws {
        let format = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailTemporalTopFirst
        )
        let pixelBuffer = try VideoTestFactories.nv12(fieldCount: number(2))

        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: format, pixelBuffer: pixelBuffer),
            FieldMetadataEvidence(fieldCount: 2, fieldOrder: nil, source: .pixelBuffer)
        )
    }

    func testMalformedAndUnrecognizedValuesAreConservative() throws {
        let malformedCount = try VideoTestFactories.nv12(
            fieldCount: "two" as CFString,
            detail: kCVImageBufferFieldDetailTemporalTopFirst
        )
        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: nil, pixelBuffer: malformedCount),
            FieldMetadataEvidence(fieldCount: nil, fieldOrder: nil, source: .pixelBuffer)
        )

        let unrecognizedDetail = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: "unknown-field-detail" as CFString
        )
        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: unrecognizedDetail, pixelBuffer: nil),
            FieldMetadataEvidence(fieldCount: 2, fieldOrder: nil, source: .formatDescription)
        )

        let booleanCount = try VideoTestFactories.nv12(
            fieldCount: kCFBooleanTrue,
            detail: kCVImageBufferFieldDetailSpatialFirstLineEarly
        )
        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: nil, pixelBuffer: booleanCount),
            FieldMetadataEvidence(fieldCount: nil, fieldOrder: nil, source: .pixelBuffer)
        )
    }

    func testNoMetadataProducesEmptyEvidence() throws {
        let format = try VideoTestFactories.formatDescription()
        let pixelBuffer = try VideoTestFactories.nv12()

        XCTAssertEqual(
            FieldMetadataReader().read(formatDescription: format, pixelBuffer: pixelBuffer),
            FieldMetadataEvidence(fieldCount: nil, fieldOrder: nil, source: .none)
        )
    }

    private func order(
        _ parity: FieldParity,
        confidence: FieldOrderConfidence,
        source: FieldEvidenceSource
    ) -> ResolvedFieldOrder {
        ResolvedFieldOrder(parity: parity, confidence: confidence, source: source)
    }

    private func number(_ value: Int32) -> CFNumber {
        var value = value
        return CFNumberCreate(kCFAllocatorDefault, .sInt32Type, &value)
    }
}
