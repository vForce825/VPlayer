// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import XCTest
@testable import VPlayerPlayback

@MainActor
final class AllocationReleaseTests: XCTestCase {
    func testReleaseAACCorrelationRetainsOneUnitWinnerAndRejectsTie() throws {
        var source = [Float](repeating: 1, count: 2_048)
        source[0] = Float(1) / 32_767
        var decoded = [Float](repeating: 1, count: 2_049)
        decoded[0] = Float(32_766) / 32_767
        XCTAssertEqual(try AACPrimingCalibrator.leadingOffset(
            source: source, decoded: decoded, channels: 1, maximumOffset: 1), 1)
        decoded[0] = 1
        XCTAssertThrowsError(try AACPrimingCalibrator.leadingOffset(
            source: source, decoded: decoded, channels: 1, maximumOffset: 1)) {
            XCTAssertEqual($0 as? AACRenditionFailure, .calibrationMismatch)
        }
    }

    func testReleaseAACPublicationUsesEffectivePrimingBoundary() async throws {
        let lifecycle = try ReleaseIdentityFixture.lifecycle(using: .init())
        let fixture = try await ReleaseAACPublicationFixture.make(lifecycle: lifecycle)
        defer { try? fixture.teardown() }
        let seed = fixture.publication.seed
        let first = try XCTUnwrap(seed.packets.first)
        let boundary = try XCTUnwrap(first.object.publicationEvidence?.boundary)
        let mapping = try XCTUnwrap(
            fixture.endpointAuthority.terminalBinding.timelineMappingReceipt)
        let endpoint = fixture.endpointAuthority.receipt

        XCTAssertGreaterThan(endpoint.leadingFrames, 0,
            "The real AAC fixture must exercise the physical/effective origin difference")
        XCTAssertEqual(first.receipt.presentationRange.start, mapping.writtenPhysicalBase)
        XCTAssertEqual(boundary.epochStart, mapping.writtenEffectiveBase)
        XCTAssertEqual(boundary.commonStart, mapping.writtenEffectiveBase)
        XCTAssertEqual(try mapping.writtenEffectiveBase.subtracting(mapping.writtenPhysicalBase),
            ExactMediaTime(value: endpoint.leadingFrames, timescale: endpoint.sampleRate))
        XCTAssertEqual(seed.packets.last?.receipt.logicalSequence, endpoint.terminalLogicalSequence,
            "Correcting the origin must retain the real terminal tail")
        XCTAssertTrue(try XCTUnwrap(fixture.publication.publisher.visible)
            .media.values.allSatisfy { $0.text.hasSuffix("#EXT-X-ENDLIST\n") })
        try fixture.teardown()
    }
}
