// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerPlayback

@MainActor
final class HLSSourceInspectionTests: XCTestCase {
    // MARK: - Dolby Framing

    func testNormalMultiSyncframePESProducesValidatedExactFrameFacts() async throws {
        for enhanced in [false, true] {
            let frame = try DolbyTSFixtureBuilder.fixtureFrame(enhanced: enhanced, bundle: Bundle(for: Self.self))
            let samples = enhanced ? 256 : 1_536
            let bytes = DolbyTSFixtureBuilder.makeTS(
                enhanced: enhanced,
                payloads: [frame + frame + frame, frame + frame + frame],
                timestamps: [0, Int64(samples * 3 * 90_000 / 48_000)]
            )
            let facts = try await FFmpegHLSContainerInspector().inspect(
                data: bytes,
                url: URL(string: "https://example.test/ordinary.ts")!,
                deadline: HLSMonotonicClock.deadline(seconds: 10)
            )
            let audio = try XCTUnwrap(facts.audio.first)
            XCTAssertEqual(audio.codec, enhanced ? .eac3 : .ac3)
            XCTAssertEqual(audio.sampleRate, 48_000)
            XCTAssertEqual(audio.channelCount, 6)
            XCTAssertTrue(audio.formatValidated)
            XCTAssertEqual(audio.priming, .notSignaledPreserveTimestamps)
        }
    }

    func testLegalFrameAcrossPESKeepsFormatButDoesNotInventTimestampEvidence() async throws {
        for enhanced in [false, true] {
            let frame = try DolbyTSFixtureBuilder.fixtureFrame(enhanced: enhanced, bundle: Bundle(for: Self.self))
            let bytes = DolbyTSFixtureBuilder.makeTS(
                enhanced: enhanced,
                payloads: [Data(frame.prefix(3)), Data(frame.dropFirst(3)) + frame],
                timestamps: [0, 0]
            )
            let facts = try await FFmpegHLSContainerInspector().inspect(
                data: bytes,
                url: URL(string: "https://example.test/ordinary.ts")!,
                deadline: HLSMonotonicClock.deadline(seconds: 10)
            )
            XCTAssertEqual(facts.audio.first?.formatValidated, true)
            XCTAssertEqual(facts.audio.first?.priming, .unknown)
        }
    }

    func testIncompleteFiniteSyncframeDoesNotBecomeValidatedFacts() async throws {
        let frame = try DolbyTSFixtureBuilder.fixtureFrame(enhanced: false, bundle: Bundle(for: Self.self))
        let bytes = DolbyTSFixtureBuilder.makeTS(
            enhanced: false,
            payloads: [frame + frame.dropLast()],
            timestamps: [0]
        )
        do {
            _ = try await FFmpegHLSContainerInspector().inspect(
                data: bytes,
                url: URL(string: "https://example.test/ordinary.ts")!,
                deadline: HLSMonotonicClock.deadline(seconds: 10)
            )
            XCTFail("an incomplete finite syncframe was admitted")
        } catch {
            XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia)
        }
    }

    // MARK: - Video Configuration Fingerprint

    func testCanonicalHeaderOrderAndDuplicatesDoNotChangeIdentity() throws {
        let sps = Data([0x67, 0x64, 0, 0x29]), pps = Data([0x68, 0xEE, 0x3C])
        let first = try HLSVideoConfigurationFingerprint.make(codec: .h264, parameterSets: [sps, pps])
        XCTAssertEqual(first, try HLSVideoConfigurationFingerprint.make(codec: .h264, parameterSets: [pps, sps, sps]))
        XCTAssertNotEqual(first, try HLSVideoConfigurationFingerprint.make(codec: .h264, parameterSets: [sps, Data([0x68, 0xEE, 0x3D])]))
        XCTAssertEqual(first.count, 32)
    }

    func testMissingHeaderAndBoundedCountRemainExplicit() {
        XCTAssertThrowsError(try HLSVideoConfigurationFingerprint.make(codec: .h264, parameterSets: [Data([0x67, 1])]))
        XCTAssertThrowsError(try HLSVideoConfigurationFingerprint.make(codec: .h264, parameterSets: Array(repeating: Data([0x67, 1]), count: 65)))
        XCTAssertThrowsError(try HLSVideoConfigurationFingerprint.make(codec: .hevc, parameterSets: [Data([0x40, 1]), Data([0x42, 1])]))
    }

    // MARK: - WebVTT Inspector

    func testOrdinaryCueFreeSubtitleSegmentsRemainEligible() {
        for text in [
            "WEBVTT\n\n",
            "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:126000\n\n",
            "WEBVTT synthetic segment\n\nNOTE No dialogue in this interval\n\n",
            "WEBVTT\r\nX-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000\r\n\r\n",
        ] {
            XCTAssertTrue(HLSWebVTTInspector.accepts(Data(text.utf8)), text)
        }
    }

    func testCueFreeSegmentsDoNotBypassTimestampMapValidation() {
        for text in [
            "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000\n\n",
            "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:8589934592\n\n",
            "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:61:00.000,MPEGTS:126000\n\n",
        ] {
            XCTAssertFalse(HLSWebVTTInspector.accepts(Data(text.utf8)), text)
        }
    }

    func testCueTimingAndContainerSignatureRemainRequiredWhenPresent() {
        XCTAssertTrue(HLSWebVTTInspector.accepts(Data("WEBVTT\n\n00:00.000 --> 00:01.500\nSynthetic caption\n".utf8)))
        XCTAssertFalse(HLSWebVTTInspector.accepts(Data("WEBVTT\n\n00:01.500 --> 00:00.000\nInvalid timing\n".utf8)))
        XCTAssertFalse(HLSWebVTTInspector.accepts(Data("Not a WebVTT segment\n".utf8)))
        XCTAssertFalse(HLSWebVTTInspector.accepts(Data([0xFF, 0xFE])))
    }
}
