// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerPlayback

final class MediaTrackMetadataTests: XCTestCase {
    func testTrackMetadataDefaultStateLeavesRoleAndServiceAbsent() {
        let metadata = DemuxTrackMetadata()

        XCTAssertNil(metadata.role)
        XCTAssertEqual(metadata.roleEvidence, .absent)
        XCTAssertNil(metadata.language)
        XCTAssertNil(metadata.service)
        XCTAssertEqual(metadata.serviceEvidence, .absent)
        XCTAssertEqual(metadata.dispositions, [])
    }

    func testTrackMetadataDerivesRoleEvidenceAndPreservesExplicitUnclassifiableRole() {
        let derived = DemuxTrackMetadata(role: .commentary, language: "zho")
        XCTAssertEqual(derived.role, .commentary)
        XCTAssertEqual(derived.roleEvidence, .resolved(.commentary))
        XCTAssertEqual(derived.language, "zho")

        // Explicit unclassifiable role evidence must never be washed back into `.absent`
        // or overwritten by fallback dispositions.
        let unclassifiable = DemuxTrackMetadata(
            role: nil,
            roleEvidence: .unclassifiable,
            dispositions: [.default, .commentary]
        )
        XCTAssertNil(unclassifiable.role)
        XCTAssertEqual(unclassifiable.roleEvidence, .unclassifiable)
        XCTAssertTrue(unclassifiable.dispositions.contains(.default))
        XCTAssertTrue(unclassifiable.dispositions.contains(.commentary))

        // Explicit resolved roleEvidence is preserved even when `role` is nil.
        let explicitEvidenceOnly = DemuxTrackMetadata(role: nil, roleEvidence: .resolved(.alternate))
        XCTAssertNil(explicitEvidenceOnly.role)
        XCTAssertEqual(explicitEvidenceOnly.roleEvidence, .resolved(.alternate))
    }

    func testTrackMetadataConvergesConflictingServiceAndEvidenceToUnclassifiable() {
        let derivedFromService = DemuxTrackMetadata(service: .independentMain)
        XCTAssertEqual(derivedFromService.service, .independentMain)
        XCTAssertEqual(derivedFromService.serviceEvidence, .resolved(.independentMain))

        let derivedFromEvidence = DemuxTrackMetadata(serviceEvidence: .resolved(.dvs))
        XCTAssertEqual(derivedFromEvidence.service, .dvs)
        XCTAssertEqual(derivedFromEvidence.serviceEvidence, .resolved(.dvs))

        let agreeing = DemuxTrackMetadata(
            service: .joc,
            serviceEvidence: .resolved(.joc)
        )
        XCTAssertEqual(agreeing.service, .joc)
        XCTAssertEqual(agreeing.serviceEvidence, .resolved(.joc))

        let conflictingResolved = DemuxTrackMetadata(
            service: .independentMain,
            serviceEvidence: .resolved(.associated)
        )
        XCTAssertNil(conflictingResolved.service)
        XCTAssertEqual(conflictingResolved.serviceEvidence, .unclassifiable)

        let conflictingAbsent = DemuxTrackMetadata(
            service: .independentMain,
            serviceEvidence: .absent
        )
        XCTAssertNil(conflictingAbsent.service)
        XCTAssertEqual(conflictingAbsent.serviceEvidence, .unclassifiable)

        let conflictingUnclassifiable = DemuxTrackMetadata(
            service: .dependent,
            serviceEvidence: .unclassifiable
        )
        XCTAssertNil(conflictingUnclassifiable.service)
        XCTAssertEqual(conflictingUnclassifiable.serviceEvidence, .unclassifiable)

        let explicitUnclassifiable = DemuxTrackMetadata(serviceEvidence: .unclassifiable)
        XCTAssertNil(explicitUnclassifiable.service)
        XCTAssertEqual(explicitUnclassifiable.serviceEvidence, .unclassifiable)
    }

    func testColorRec601ClassificationDistinguishesH273CodePoints() {
        XCTAssertTrue(DemuxColorPrimaries.bt470BG.isRec601)
        XCTAssertTrue(DemuxColorPrimaries.smpte170M.isRec601)
        XCTAssertFalse(DemuxColorPrimaries.bt709.isRec601)
        XCTAssertFalse(DemuxColorPrimaries.bt2020.isRec601)

        XCTAssertTrue(DemuxColorTransfer.smpte170M.isRec601)
        XCTAssertFalse(DemuxColorTransfer.bt709.isRec601)
        XCTAssertFalse(DemuxColorTransfer.bt2020.isRec601)
        XCTAssertFalse(DemuxColorTransfer.bt2020_12.isRec601)
        XCTAssertFalse(DemuxColorTransfer.pq.isRec601)
        XCTAssertFalse(DemuxColorTransfer.hlg.isRec601)

        XCTAssertTrue(DemuxColorMatrix.bt470BG.isRec601)
        XCTAssertTrue(DemuxColorMatrix.smpte170M.isRec601)
        XCTAssertFalse(DemuxColorMatrix.bt709.isRec601)
        XCTAssertFalse(DemuxColorMatrix.bt2020Nonconstant.isRec601)
    }

    func testHDRRationalRejectsInvalidSignsAndReducesByGCD() throws {
        XCTAssertNil(DemuxHDRRational(num: -1, den: 50_000))
        XCTAssertNil(DemuxHDRRational(num: 1, den: 0))
        XCTAssertNil(DemuxHDRRational(num: 1, den: -50_000))
        XCTAssertNil(DemuxHDRRational(num: Int32.min, den: 1))
        XCTAssertNil(DemuxHDRRational(num: 0, den: 0))

        let zero = try XCTUnwrap(DemuxHDRRational(num: 0, den: 50_000))
        XCTAssertEqual(zero.num, 0)
        XCTAssertEqual(zero.den, 1)

        let reduced = try XCTUnwrap(DemuxHDRRational(num: 35_400, den: 50_000))
        XCTAssertEqual(reduced.num, 177)
        XCTAssertEqual(reduced.den, 250)

        let unit = try XCTUnwrap(DemuxHDRRational(num: 50_000, den: 50_000))
        XCTAssertEqual(unit.num, 1)
        XCTAssertEqual(unit.den, 1)
    }

    func testMasteringDisplayMetadataValidatesChromaticityLuminanceAndOverflow() throws {
        let rX = try XCTUnwrap(DemuxHDRRational(num: 35_400, den: 50_000))
        let rY = try XCTUnwrap(DemuxHDRRational(num: 14_600, den: 50_000))
        let gX = try XCTUnwrap(DemuxHDRRational(num: 8_500, den: 50_000))
        let gY = try XCTUnwrap(DemuxHDRRational(num: 39_850, den: 50_000))
        let bX = try XCTUnwrap(DemuxHDRRational(num: 6_550, den: 50_000))
        let bY = try XCTUnwrap(DemuxHDRRational(num: 2_300, den: 50_000))
        let wX = try XCTUnwrap(DemuxHDRRational(num: 15_635, den: 50_000))
        let wY = try XCTUnwrap(DemuxHDRRational(num: 16_450, den: 50_000))
        let minLum = try XCTUnwrap(DemuxHDRRational(num: 50, den: 1_000_000))
        let maxLum = try XCTUnwrap(DemuxHDRRational(num: 1_000, den: 1))

        let valid = try XCTUnwrap(DemuxMasteringDisplayMetadata(
            redX: rX, redY: rY,
            greenX: gX, greenY: gY,
            blueX: bX, blueY: bY,
            whitePointX: wX, whitePointY: wY,
            minimumLuminance: minLum,
            maximumLuminance: maxLum
        ))
        XCTAssertEqual(valid.displayPrimariesX, [rX, gX, bX])
        XCTAssertEqual(valid.displayPrimariesY, [rY, gY, bY])

        // Exact boundary: x + y == 1 and min == 0, min == max (> 0) are accepted.
        let half = try XCTUnwrap(DemuxHDRRational(num: 1, den: 2))
        let zero = try XCTUnwrap(DemuxHDRRational(num: 0, den: 1))
        XCTAssertNotNil(DemuxMasteringDisplayMetadata(
            redX: half, redY: half,
            greenX: half, greenY: half,
            blueX: half, blueY: half,
            whitePointX: half, whitePointY: half,
            minimumLuminance: zero,
            maximumLuminance: maxLum
        ))
        XCTAssertNotNil(DemuxMasteringDisplayMetadata(
            redX: half, redY: half,
            greenX: half, greenY: half,
            blueX: half, blueY: half,
            whitePointX: half, whitePointY: half,
            minimumLuminance: maxLum,
            maximumLuminance: maxLum
        ))

        // Reject chromaticity > 1 or pair sum > 1.
        let aboveOne = try XCTUnwrap(DemuxHDRRational(num: 50_001, den: 50_000))
        let twoThirds = try XCTUnwrap(DemuxHDRRational(num: 2, den: 3))
        XCTAssertNil(DemuxMasteringDisplayMetadata(
            redX: aboveOne, redY: zero,
            greenX: gX, greenY: gY,
            blueX: bX, blueY: bY,
            whitePointX: wX, whitePointY: wY,
            minimumLuminance: minLum, maximumLuminance: maxLum
        ))
        XCTAssertNil(DemuxMasteringDisplayMetadata(
            redX: rX, redY: rY,
            greenX: twoThirds, greenY: twoThirds,
            blueX: bX, blueY: bY,
            whitePointX: wX, whitePointY: wY,
            minimumLuminance: minLum, maximumLuminance: maxLum
        ))
        XCTAssertNil(DemuxMasteringDisplayMetadata(
            redX: rX, redY: rY,
            greenX: gX, greenY: gY,
            blueX: twoThirds, blueY: half,
            whitePointX: wX, whitePointY: wY,
            minimumLuminance: minLum, maximumLuminance: maxLum
        ))
        XCTAssertNil(DemuxMasteringDisplayMetadata(
            redX: rX, redY: rY,
            greenX: gX, greenY: gY,
            blueX: bX, blueY: bY,
            whitePointX: twoThirds, whitePointY: half,
            minimumLuminance: minLum, maximumLuminance: maxLum
        ))

        // Reject Int64 addition overflow in chromaticity cross-multiplication.
        let hugeA = try XCTUnwrap(DemuxHDRRational(num: Int32.max - 1, den: Int32.max))
        let hugeB = try XCTUnwrap(DemuxHDRRational(num: Int32.max - 2, den: Int32.max - 1))
        XCTAssertNil(DemuxMasteringDisplayMetadata(
            redX: hugeA, redY: hugeB,
            greenX: gX, greenY: gY,
            blueX: bX, blueY: bY,
            whitePointX: wX, whitePointY: wY,
            minimumLuminance: minLum, maximumLuminance: maxLum
        ))

        // Reject zero max luminance or inverted min > max luminance.
        XCTAssertNil(DemuxMasteringDisplayMetadata(
            redX: rX, redY: rY,
            greenX: gX, greenY: gY,
            blueX: bX, blueY: bY,
            whitePointX: wX, whitePointY: wY,
            minimumLuminance: zero, maximumLuminance: zero
        ))
        XCTAssertNil(DemuxMasteringDisplayMetadata(
            redX: rX, redY: rY,
            greenX: gX, greenY: gY,
            blueX: bX, blueY: bY,
            whitePointX: wX, whitePointY: wY,
            minimumLuminance: maxLum, maximumLuminance: minLum
        ))
    }

    func testContentLightLevelRejectsFrameAverageExceedingMaximumContentLevel() throws {
        let zero = try XCTUnwrap(DemuxContentLightLevelMetadata(
            maximumContentLightLevel: 0,
            maximumFrameAverageLightLevel: 0
        ))
        XCTAssertEqual(zero.maximumContentLightLevel, 0)
        XCTAssertEqual(zero.maximumFrameAverageLightLevel, 0)

        let valid = try XCTUnwrap(DemuxContentLightLevelMetadata(
            maximumContentLightLevel: 1_000,
            maximumFrameAverageLightLevel: 400
        ))
        XCTAssertEqual(valid.maximumContentLightLevel, 1_000)
        XCTAssertEqual(valid.maximumFrameAverageLightLevel, 400)

        XCTAssertNotNil(DemuxContentLightLevelMetadata(
            maximumContentLightLevel: 1_000,
            maximumFrameAverageLightLevel: 1_000
        ))
        XCTAssertNil(DemuxContentLightLevelMetadata(
            maximumContentLightLevel: 400,
            maximumFrameAverageLightLevel: 401
        ))
    }
}
