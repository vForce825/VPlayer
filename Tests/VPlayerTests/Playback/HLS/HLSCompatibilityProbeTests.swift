// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CommonCrypto
import Foundation
import XCTest
@testable import VPlayerPlayback

@MainActor
final class HLSCompatibilityProbeTests: XCTestCase {
    func testOrdinaryProgressiveTSHasActualRateSPSColorAndLCConfiguration() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
        let facts = try await FFmpegHLSContainerInspector().inspect(data: Data(contentsOf: url), url: url, deadline: HLSMonotonicClock.deadline(seconds: 10))
        XCTAssertEqual(facts.container, .mpegTS)
        XCTAssertEqual(facts.video?.width, 1280); XCTAssertEqual(facts.video?.height, 720)
        XCTAssertEqual(facts.video?.scan, .progressive); XCTAssertEqual(facts.video?.parameterSetsValidated, true)
        XCTAssertEqual(facts.video?.frameRate, MediaRational(num: 25, den: 1))
        XCTAssertEqual(facts.video?.videoRange, .sdr); XCTAssertEqual(facts.video?.colorPrimaries, .bt709)
        XCTAssertEqual(facts.audio.first?.decoderConfiguration, Data([0x11, 0x90]))
        XCTAssertEqual(facts.audio.first?.priming, .notSignaledPreserveTimestamps)
        XCTAssertEqual(facts.audio.first?.formatValidated, true)
    }
    func testCompleteTSWithOrdinaryDVBInformationPreservesEveryMediaFact() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
        let original = try Data(contentsOf: url), inspector = FFmpegHLSContainerInspector()
        let control = try await inspector.inspect(data: original, url: url, deadline: HLSMonotonicClock.deadline(seconds: 10))
        for packet in ordinaryDVBInformationPackets() {
            for offset in [0, 188 * 30, original.count] {
                let input = Data(original.prefix(offset)) + packet + Data(original.dropFirst(offset))
                let facts = try await inspector.inspect(data: input, url: url, deadline: HLSMonotonicClock.deadline(seconds: 10))
                XCTAssertEqual(facts.container, control.container)
                XCTAssertEqual(facts.video, control.video)
                XCTAssertEqual(facts.audio, control.audio)
                XCTAssertEqual(facts.hasUnsupportedTracks, control.hasUnsupportedTracks)
            }
        }
    }
    func testRawTSPrefixAcquiresLaterTablesWithoutChangingUnknownEvidenceRules() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "task22-progressive-h264-aac-16s", withExtension: "ts"))
        let original = try Data(contentsOf: url)
        let prefix = Data(original.dropFirst(3 * 188).prefix(1_048_576))
        let facts = try await FFmpegHLSContainerInspector().inspect(data: prefix, url: url,
            deadline: HLSMonotonicClock.deadline(seconds: 10), completeness: .prefix)
        XCTAssertEqual(facts.video?.codec, .h264)
        XCTAssertEqual(facts.video?.scan, .progressive)
        XCTAssertEqual(facts.video?.parameterSetsValidated, true)
        XCTAssertEqual(facts.video?.width, 1280)
        XCTAssertEqual(facts.audio.first?.sampleRate, 48_000)
        XCTAssertEqual(facts.audio.first?.channelCount, 2)
        XCTAssertEqual(facts.audio.first?.channelMask, 3)
        XCTAssertEqual(facts.audio.first?.formatValidated, true)
    }
    func testPMTBeforePATInCompleteTSAndLivePrefixInspectsAllTracksWithoutMutatingSource() async throws {
        let inspector = FFmpegHLSContainerInspector()
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
        let original = try Data(contentsOf: url)
        let control = try await inspector.inspect(data: original, url: url, deadline: HLSMonotonicClock.deadline(seconds: 10))
        // Keep only the single swapped (PMT, PAT) pair at the start of the stream so no later PMT falls inside probesize.
        let reversedComplete = swapEveryAdjacentPATAndPMT(in: original)
        let completeFacts = try await inspector.inspect(data: reversedComplete, url: url,
            deadline: HLSMonotonicClock.deadline(seconds: 10), completeness: .complete)
        XCTAssertEqual(completeFacts.container, control.container)
        XCTAssertEqual(completeFacts.video, control.video)
        XCTAssertEqual(completeFacts.audio, control.audio)
        XCTAssertEqual(completeFacts.hasUnsupportedTracks, control.hasUnsupportedTracks)

        // Also cover non-adjacent PMT -> null -> PAT separation within the native header window
        // (progressive-h264-aac.ts places SDT at packet 0, swapped PMT at 1, swapped PAT at 2).
        let nullPacket = Data([0x47, 0x1F, 0xFF, 0x10] + [UInt8](repeating: 0xFF, count: 184))
        let separated = Data((0..<4).flatMap { _ in nullPacket })
            + reversedComplete.subdata(in: 0..<376)
            + Data((0..<20).flatMap { _ in nullPacket })
            + reversedComplete.subdata(in: 376..<reversedComplete.count)
        let separatedFacts = try await inspector.inspect(data: separated, url: url,
            deadline: HLSMonotonicClock.deadline(seconds: 10), completeness: .complete)
        XCTAssertEqual(separatedFacts.container, control.container)
        XCTAssertEqual(separatedFacts.video, control.video)
        XCTAssertEqual(separatedFacts.audio, control.audio)

        let liveURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "task22-progressive-h264-aac-16s", withExtension: "ts"))
        let liveOriginal = try Data(contentsOf: liveURL)
        let reversedLivePrefix = swapEveryAdjacentPATAndPMT(in: Data(liveOriginal.dropFirst(3 * 188).prefix(1_048_576)))
        let prefixFacts = try await inspector.inspect(data: reversedLivePrefix, url: liveURL,
            deadline: HLSMonotonicClock.deadline(seconds: 10), completeness: .prefix)
        XCTAssertEqual(prefixFacts.container, .mpegTS)
        XCTAssertEqual(prefixFacts.video?.codec, .h264)
        XCTAssertEqual(prefixFacts.video?.scan, .progressive)
        XCTAssertEqual(prefixFacts.video?.parameterSetsValidated, true)
        XCTAssertEqual(prefixFacts.video?.width, 1280)
        XCTAssertEqual(prefixFacts.audio.first?.sampleRate, 48_000)
        XCTAssertEqual(prefixFacts.audio.first?.channelCount, 2)
        XCTAssertEqual(prefixFacts.audio.first?.formatValidated, true)
    }
    func testHEVCUnspecifiedPTLScanClassificationRespectsVUIFieldSignaling() async throws {
        let inspector = FFmpegHLSContainerInspector()
        let original = try sourceFixture("hevc-hlg.mp4")
        let hvcCOffset = try XCTUnwrap(original.range(of: Data("hvcC".utf8))?.upperBound)
        let spsOffset = try XCTUnwrap(original.range(of: Data([0x42, 0x01, 0x01]), in: hvcCOffset..<original.count)?.lowerBound)
        let fielOffset = try XCTUnwrap(original.range(of: Data([0, 0, 0, 10]) + Data("fiel".utf8), in: spsOffset..<original.count)?.upperBound)
        XCTAssertEqual(original[hvcCOffset + 6], 0x90)
        XCTAssertEqual(original[spsOffset + 9], 0x90)
        XCTAssertEqual(original[spsOffset + 35], 0x82)
        XCTAssertEqual(original[fielOffset], 0x01)
        XCTAssertEqual(original[fielOffset + 1], 0x00)

        func mutated(ptlFlags: UInt8, vuiFieldBits: UInt8 = 0, fiel: (UInt8, UInt8) = (0x00, 0x00)) -> Data {
            var copy = original
            copy[hvcCOffset + 6] = ptlFlags
            copy[spsOffset + 9] = ptlFlags
            copy[spsOffset + 35] = original[spsOffset + 35] | vuiFieldBits
            copy[fielOffset] = fiel.0
            copy[fielOffset + 1] = fiel.1
            return copy
        }

        // Unspecified PTL (prog=0, inter=0) with field_seq_flag=0 and frame_field_info_present_flag=0
        // has no field coding or per-picture scan SEI; inspect as progressive frame-coded HEVC.
        let frameCoded = try await inspector.inspect(
            data: mutated(ptlFlags: 0x10),
            url: URL(string: "https://example.test/hevc-frame-coded.mp4")!,
            deadline: HLSMonotonicClock.deadline(seconds: 10)
        )
        XCTAssertEqual(frameCoded.video?.codec, .hevc)
        XCTAssertEqual(frameCoded.video?.scan, .progressive)
        XCTAssertEqual(frameCoded.video?.parameterSetsValidated, true)
        XCTAssertEqual(frameCoded.video?.videoRange, .hlg)

        // Explicit container interlaced field order still wins over unspecified frame-coded PTL.
        let containerInterlaced = try await inspector.inspect(
            data: mutated(ptlFlags: 0x10, fiel: (0x02, 0x09)),
            url: URL(string: "https://example.test/hevc-container-interlaced.mp4")!,
            deadline: HLSMonotonicClock.deadline(seconds: 10)
        )
        XCTAssertEqual(containerInterlaced.video?.scan, .interlaced)

        // Unspecified PTL with frame_field_info_present_flag=1 can carry interlaced pic_timing SEI -> unknown.
        let withFrameFieldInfo = try await inspector.inspect(
            data: mutated(ptlFlags: 0x10, vuiFieldBits: 0x08),
            url: URL(string: "https://example.test/hevc-pic-timing.mp4")!,
            deadline: HLSMonotonicClock.deadline(seconds: 10)
        )
        XCTAssertEqual(withFrameFieldInfo.video?.scan, .unknown)

        // Mixed PTL (prog=1, inter=1) must remain unknown.
        let mixedPTL = try await inspector.inspect(
            data: mutated(ptlFlags: 0xD0),
            url: URL(string: "https://example.test/hevc-mixed.mp4")!,
            deadline: HLSMonotonicClock.deadline(seconds: 10)
        )
        XCTAssertEqual(mixedPTL.video?.scan, .unknown)

        // Unspecified PTL with field_seq_flag=1 and unknown container field order is field-coded interlaced.
        let fieldSeq = try await inspector.inspect(
            data: mutated(ptlFlags: 0x10, vuiFieldBits: 0x18),
            url: URL(string: "https://example.test/hevc-field-seq.mp4")!,
            deadline: HLSMonotonicClock.deadline(seconds: 10)
        )
        XCTAssertEqual(fieldSeq.video?.scan, .interlaced)

        // Container progressive fiel combined with field_seq_flag=1 is contradictory.
        let containerContradictory = try await inspector.inspect(
            data: mutated(ptlFlags: 0x10, vuiFieldBits: 0x18, fiel: (0x01, 0x00)),
            url: URL(string: "https://example.test/hevc-container-contradictory.mp4")!,
            deadline: HLSMonotonicClock.deadline(seconds: 10)
        )
        XCTAssertEqual(containerContradictory.video?.scan, .contradictory)
        XCTAssertEqual(containerContradictory.video?.parameterSetsValidated, false)

        // Explicit progressive PTL (prog=1, inter=0) with field_seq_flag=1 is contradictory.
        let contradictory = try await inspector.inspect(
            data: mutated(ptlFlags: 0x90, vuiFieldBits: 0x18),
            url: URL(string: "https://example.test/hevc-contradictory.mp4")!,
            deadline: HLSMonotonicClock.deadline(seconds: 10)
        )
        XCTAssertEqual(contradictory.video?.scan, .contradictory)
        XCTAssertEqual(contradictory.video?.parameterSetsValidated, false)
    }
    private func swapEveryAdjacentPATAndPMT(in data: Data) -> Data {
        var result = data
        let count = result.count / 188
        var index = 0
        while index + 1 < count {
            let offset = index * 188
            let pid0 = (Int(result[offset + 1] & 0x1F) << 8) | Int(result[offset + 2])
            let pid1 = (Int(result[offset + 189] & 0x1F) << 8) | Int(result[offset + 190])
            if pid0 == 0 && pid1 == 4096 {
                let pat = result.subdata(in: offset..<(offset + 188))
                let pmt = result.subdata(in: (offset + 188)..<(offset + 376))
                result.replaceSubrange(offset..<(offset + 188), with: pmt)
                result.replaceSubrange((offset + 188)..<(offset + 376), with: pat)
                index += 2
            } else {
                index += 1
            }
        }
        return result
    }
    private func ordinaryDVBInformationPackets() -> [Data] {
        func crcSection(_ bytes: [UInt8]) -> [UInt8] {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                crc ^= UInt32(byte) << 24
                for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x8000_0000 != 0 ? 0x04C1_1DB7 : 0) }
            }
            return bytes + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: crc >> $0) }
        }
        func packet(_ pid: UInt8, _ section: [UInt8]) -> Data {
            Data([0x47, 0x40, pid, 0x10, 0] + section + [UInt8](repeating: 0xFF, count: 183 - section.count))
        }
        // Empty current NIT/EIT and ordinary TDT, ETSI EN 300 468 sections 5.2.1/4/5.
        return [packet(0x10, crcSection([0x40, 0xB0, 0x0D, 0, 1, 0xC1, 0, 0, 0xF0, 0, 0xF0, 0])),
            packet(0x12, crcSection([0x4E, 0xB0, 0x0F, 0, 1, 0xC1, 0, 0, 0, 1, 0, 1, 0, 0x4E])),
            packet(0x14, [0x70, 0x70, 5, 0xEA, 0x60, 0x12, 0x34, 0x56])]
    }
    func testFMP4FactsComeFromRealInitAndMedia() async throws {
        let input = try sourceFixture("progressive-init.mp4") + sourceFixture("progressive-0.m4s")
        let facts = try await FFmpegHLSContainerInspector().inspect(data: input, url: URL(string: "https://example.test/media")!, deadline: HLSMonotonicClock.deadline(seconds: 10))
        XCTAssertEqual(facts.container, .fragmentedMP4)
        XCTAssertEqual(facts.video?.scan, .progressive); XCTAssertEqual(facts.video?.parameterSetsValidated, true)
        XCTAssertEqual(facts.video?.configurationFingerprint.count, 32)
        XCTAssertEqual(facts.audio.first?.formatValidated, true)
    }
    func testLargeOrdinaryAccessUnitAdmissionAndExplicitLocalLimit() async throws {
        let capability = HLSVideoCapability(codec: .h264, profiles: [66], maximumLevel: 51,
            maximumWidth: 3840, maximumHeight: 2160, maximumFrameRate: MediaRational(num: 25, den: 1)!,
            bitDepths: [8], chromaFormats: [1], tiers: [.main], videoRanges: [.sdr])
        for name in ["large-au.ts", "large-au.mp4", "large-au-limit.mp4"] {
            let bytes = try sourceFixture(name)
            XCTAssertLessThan(bytes.count, HLSCompatibilityProbe.maximumBytes)
            let facts = try await FFmpegHLSContainerInspector().inspect(data: bytes, url: URL(string: "https://example.test/media")!, deadline: HLSMonotonicClock.deadline(seconds: 10))
            XCTAssertEqual(facts.video?.width, 3840); XCTAssertEqual(facts.video?.height, 2160)
            XCTAssertEqual(facts.video?.parameterSetsValidated, true)
            let video = try XCTUnwrap(facts.video)
            XCTAssertEqual(video.scan, .progressive)
            XCTAssertNil(video.colorPrimaries); XCTAssertNil(video.colorTransfer); XCTAssertNil(video.videoRange)
            XCTAssertEqual(video.colorMatrix, .bt709)
            XCTAssertFalse(capability.matches(video), "unspecified source color cannot establish native playback eligibility")
        }
        do {
            _ = try await FFmpegHLSContainerInspector().inspect(data: sourceFixture("large-au-over-limit.mp4"), url: URL(string: "https://example.test/media")!, deadline: HLSMonotonicClock.deadline(seconds: 10))
            XCTFail("sample larger than the explicit local AU bound was admitted")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }
    }
    func testOrdinaryLargeSourceSPSPreservesUnspecifiedColorWithoutRelaxingGeneratedInspection() throws {
        // Exact SPS shared by the committed large-au.ts and MP4 fixtures. The
        // generator requests BT.709, but these authored bytes signal 2/2/1.
        let sps = largeSourceH264SPS(primaries: 2, transfer: 2, matrix: 1)
        let proof = try VideoSequenceParameterSetInspector.sourceProof(sps, codec: .h264)
        XCTAssertEqual(proof.width, 3840); XCTAssertEqual(proof.height, 2160)
        let format = try VideoSequenceParameterSetInspector.sourceFormat(sps, codec: .h264)
        XCTAssertNil(format.primaries); XCTAssertNil(format.transfer)
        XCTAssertEqual(format.matrix, .bt709)
        let scan = try VideoSequenceParameterSetInspector.sourceScanFlags(sps, codec: .h264)
        XCTAssertTrue(scan.progressiveOnly); XCTAssertFalse(scan.interlacedOnly)
        XCTAssertThrowsError(try VideoSequenceParameterSetInspector.inspectH264(sps)) { error in
            XCTAssertEqual(error as? VideoAccessUnitInspectionError, .unsupportedColorPrimaries(2))
        }
    }
    func testSourceSPSColorSeparatesKnownUnspecifiedAndExplicitUnsupportedCodes() throws {
        let known = try VideoSequenceParameterSetInspector.sourceFormat(
            largeSourceH264SPS(primaries: 1, transfer: 1, matrix: 1), codec: .h264)
        XCTAssertEqual(known.primaries, .bt709); XCTAssertEqual(known.transfer, .bt709)
        XCTAssertEqual(known.matrix, .bt709)
        let unspecified = try VideoSequenceParameterSetInspector.sourceFormat(
            largeSourceH264SPS(primaries: 2, transfer: 2, matrix: 2), codec: .h264)
        XCTAssertNil(unspecified.primaries); XCTAssertNil(unspecified.transfer); XCTAssertNil(unspecified.matrix)
        let unsupported: [([UInt8], VideoAccessUnitInspectionError)] = [
            (largeSourceH264SPS(primaries: 0, transfer: 1, matrix: 1), .unsupportedColorPrimaries(0)),
            (largeSourceH264SPS(primaries: 1, transfer: 0, matrix: 1), .unsupportedColorTransfer(0)),
            (largeSourceH264SPS(primaries: 1, transfer: 1, matrix: 0), .unsupportedColorMatrix(0)),
            (largeSourceH264SPS(primaries: 3, transfer: 1, matrix: 1), .unsupportedColorPrimaries(3)),
            (largeSourceH264SPS(primaries: 5, transfer: 5, matrix: 5), .unsupportedColorTransfer(5)),
            (largeSourceH264SPS(primaries: 6, transfer: 6, matrix: 3), .unsupportedColorMatrix(3))
        ]
        for (sps, expected) in unsupported {
            XCTAssertThrowsError(try VideoSequenceParameterSetInspector.sourceFormat(sps, codec: .h264)) { error in
                XCTAssertEqual(error as? VideoAccessUnitInspectionError, expected)
            }
        }
    }
    func testCompleteRec601TransportPreservesSourceEvidence() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
        let original = try Data(contentsOf: url)
        let originalSPS = Data([0x67, 0x64, 0x00, 0x29, 0xac, 0xd9, 0x40, 0x50, 0x05, 0xbb, 0x01, 0x6a,
            0x02, 0x02, 0x02, 0x80, 0x00, 0x00, 0x03, 0x00, 0x80, 0x00, 0x00, 0x19, 0x47, 0x8c, 0x18, 0xcb])
        for code: UInt8 in [5, 6] {
            // Only the ordinary, equally sized VUI fields change. TS/PES lengths,
            // timestamps, pictures and audio remain the complete fixture's bytes.
            var replacement = originalSPS
            replacement[12] = code << 1; replacement[13] = 6 << 1; replacement[14] = code << 1
            var input = original, offset = 0, count = 0
            while let range = input.range(of: originalSPS, in: offset..<input.count) {
                input.replaceSubrange(range, with: replacement); offset = range.upperBound; count += 1
            }
            XCTAssertEqual(count, 2)
            let facts = try await FFmpegHLSContainerInspector().inspect(data: input, url: url,
                deadline: HLSMonotonicClock.deadline(seconds: 10))
            XCTAssertEqual(facts.video?.parameterSetsValidated, true)
            XCTAssertEqual(facts.video?.scan, .progressive)
            XCTAssertEqual(facts.video?.frameRate, MediaRational(num: 25, den: 1))
            XCTAssertEqual(facts.video?.videoRange, .sdr)
            XCTAssertEqual(facts.video?.colorPrimaries?.rawValue, UInt16(code))
            XCTAssertEqual(facts.video?.colorTransfer?.rawValue, 6)
            XCTAssertEqual(facts.video?.colorMatrix?.rawValue, UInt16(code))
            XCTAssertEqual(facts.audio.first?.decoderConfiguration, Data([0x11, 0x90]))
        }
    }

    func testSourceRec601SPSPreservesExactCodePointsWithoutUnlockingGeneratedColor() throws {
        // ITU-T H.273 tables 2/3/4: distinct 625/525 primaries, common
        // Rec.601 transfer, and numerically equivalent (but retained) matrices.
        for primaries: UInt8 in [5, 6] {
            for transfer: UInt8 in [1, 6] {
                for matrix: UInt8 in [5, 6] {
                    let sps = largeSourceH264SPS(primaries: primaries, transfer: transfer, matrix: matrix)
                    let proof = try VideoSequenceParameterSetInspector.sourceProof(sps, codec: .h264)
                    let format = try VideoSequenceParameterSetInspector.sourceFormat(sps, codec: .h264)
                    XCTAssertEqual(proof.width, 3840)
                    XCTAssertEqual(format.primaries?.rawValue, UInt16(primaries))
                    XCTAssertEqual(format.transfer?.rawValue, UInt16(transfer))
                    XCTAssertEqual(format.matrix?.rawValue, UInt16(matrix))
                    XCTAssertThrowsError(try VideoSequenceParameterSetInspector.inspectH264(sps)) {
                        XCTAssertEqual($0 as? VideoAccessUnitInspectionError, .unsupportedColorPrimaries(UInt16(primaries)))
                    }
                }
            }
        }
    }

    func testSourceHEVCScanWithoutExclusiveFlagsStaysUnknown() throws {
        // Committed hevc-sdr.mp4 SPS with only the progressive_source_flag
        // cleared. Neither scan flag establishes progressive-only evidence.
        let sps: [UInt8] = [0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03,
            0x00, 0x10, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x3f,
            0xa0, 0x05, 0x02, 0x01, 0x71, 0xf2, 0xe5, 0x95, 0x95, 0x29,
            0x30, 0xbc, 0x05, 0xa8, 0x08, 0x08, 0x08, 0x20, 0x00, 0x00,
            0x03, 0x00, 0x20, 0x00, 0x00, 0x03, 0x03, 0x21]
        let proof = try VideoSequenceParameterSetInspector.sourceProof(sps, codec: .hevc)
        XCTAssertEqual(proof.width, 640); XCTAssertEqual(proof.height, 360)
        let format = try VideoSequenceParameterSetInspector.sourceFormat(sps, codec: .hevc)
        XCTAssertEqual(format.progressiveSourceFlag, false); XCTAssertEqual(format.interlacedSourceFlag, false)
        let scan = try VideoSequenceParameterSetInspector.sourceScanFlags(sps, codec: .hevc)
        XCTAssertFalse(scan.progressiveOnly); XCTAssertFalse(scan.interlacedOnly)
    }
    private func largeSourceH264SPS(primaries: UInt8, transfer: UInt8, matrix: UInt8) -> [UInt8] {
        var bytes: [UInt8] = [0x67, 0x42, 0xc0, 0x33, 0xda, 0x00, 0xf0, 0x01,
            0x0f, 0xb0, 0x16, 0xa0, 0x40, 0x40, 0x28, 0x00, 0x00, 0x03,
            0x00, 0x08, 0x00, 0x00, 0x03, 0x01, 0x90, 0x78, 0xc1, 0x95]
        // Three ordinary VUI fields begin at RBSP bits 91, 99 and 107.
        bytes[11] = 0xa0 | (primaries >> 3)
        bytes[12] = (primaries << 5) | (transfer >> 3)
        bytes[13] = (transfer << 5) | (matrix >> 3)
        bytes[14] = (matrix << 5) | 0x08
        return bytes
    }
    func testExplicitPrefixIsNotACompleteFiniteTSFile() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "task22-progressive-h264-aac-16s", withExtension: "ts"))
        let whole = try Data(contentsOf: url)
        XCTAssertGreaterThan(whole.count, 1_048_576)
        let prefix = Data(whole.prefix(1_048_576))
        let inspector = FFmpegHLSContainerInspector()
        let facts = try await inspector.inspect(data: prefix, url: url, deadline: HLSMonotonicClock.deadline(seconds: 10), completeness: .prefix)
        XCTAssertEqual(facts.video?.scan, .progressive); XCTAssertEqual(facts.audio.first?.formatValidated, true)
        do { _ = try await inspector.inspect(data: prefix, url: url, deadline: HLSMonotonicClock.deadline(seconds: 10)); XCTFail("finite truncation was relabeled a prefix") }
        catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }
    }
    func testLCAndGenuineHEInitialWindowCannotShareFabricatedLCFacts() throws {
        for name in ["aac-lc.adts", "aac-implicit-sbr-signaling.adts"] {
            let bytes = try sourceFixture(name)
            var offset = 0, count = 0
            while count < 8 && offset + 7 <= bytes.count {
                let length = (Int(bytes[offset+3] & 3) << 11) | (Int(bytes[offset+4]) << 3) | Int(bytes[offset+5] >> 5)
                guard length >= 7, length <= bytes.count-offset, offset+length <= 65_536 else { throw HLSSourceError.incompleteEvidence }
                offset += length; count += 1
            }
            XCTAssertEqual(count, 8)
            var format = VPFFSourceAACFormat()
            let prefix = Data(bytes.prefix(offset))
            let result = prefix.withUnsafeBytes { p in
                vp_ffmpeg_inspect_adts_format(p.bindMemory(to: UInt8.self).baseAddress, p.count, 500_000, { _ in 0 }, nil, &format)
            }
            if name == "aac-lc.adts" {
                XCTAssertEqual(result, 0); XCTAssertEqual(format.profile, 1); XCTAssertEqual(format.sample_rate, 48_000)
            } else {
                // The preparation job separately proves genuine HE decoding and
                // expanded rate in these exact first eight complete AUs.
                let rates: [Int32] = [96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000,7350]
                let index = Int((bytes[2] >> 2) & 15)
                guard index < rates.count else { return XCTFail("invalid ordinary HE fixture frequency") }
                XCTAssertFalse(result == 0 && format.profile == 1 && format.sample_rate == rates[index])
            }
        }
    }
    private func sourceFixture(_ name: String) throws -> Data {
        let root = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "SourcePlanning", withExtension: nil))
        return try Data(contentsOf: root.appendingPathComponent(name))
    }
}

private struct SourceFactInspector: HLSContainerInspecting {
    func inspect(data: Data, url: URL, deadline: UInt64) async throws -> HLSMediaFacts {
        HLSMediaFacts(url: url, container: .mpegTS, video: nil, audio: [HLSSourceAudioFacts(codec: .aac, profile: 1,
            sampleRate: 48_000, channelCount: 2, channelMask: 3, decoderConfiguration: Data([0x11,0x90]),
            priming: .notSignaledPreserveTimestamps, service: .independentMain, formatValidated: true)], hasUnsupportedTracks: false)
    }
}

extension HLSCompatibilityProbeTests {
    func testVideoColorProjectionPreservesExplicitMatrixZero() throws {
        let identity = HLSSourceVideoProjection.colorCode(0)
        XCTAssertEqual(try HLSSourceVideoProjection.reconcile(parameterSet: Int32(0), container: identity, parser: identity), 0)
        XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorMatrix.bt709,
            container: 0, parser: 1)) { error in
            guard case HLSSourceVideoProjection.Failure.contradictory = error else { return XCTFail("lost explicit container identity matrix") }
        }
        XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorMatrix.bt709,
            container: 1, parser: 0)) { error in
            guard case HLSSourceVideoProjection.Failure.contradictory = error else { return XCTFail("lost explicit parser identity matrix") }
        }
        // The existing supported matrix model does not include identity. Agreement
        // preserves that declaration, but cannot validate it as a supported format.
        XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: Optional<DemuxColorMatrix>.none,
            container: 0, parser: 0)) { error in
            guard case HLSSourceVideoProjection.Failure.unsupportedColor = error else { return XCTFail("identity matrix gained supported evidence") }
        }
    }

    func testRec601ProjectionKeepsRawCodesAndRejectsConflictingEvidence() throws {
        XCTAssertEqual(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorPrimaries.bt470BG,
            container: 5, parser: 2)?.rawValue, 5)
        XCTAssertEqual(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorTransfer.smpte170M,
            container: 6, parser: 2)?.rawValue, 6)
        XCTAssertEqual(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorMatrix.bt470BG,
            container: 5, parser: 2)?.rawValue, 5)
        // Native appearance aliases cannot erase conflicting raw SPS/container
        // declarations, even for functionally equivalent transfer/matrix codes.
        XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorPrimaries.bt470BG,
            container: 6, parser: 2))
        XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorTransfer.smpte170M,
            container: 1, parser: 2))
        XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorMatrix.bt470BG,
            container: 6, parser: 2))
    }

    func testVideoColorProjectionKeepsUnobservedParserAndUnspecifiedUnknown() throws {
        // C emits the codec's unspecified sentinel (2) when no parser ran.
        XCTAssertEqual(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorPrimaries.bt709, container: 1, parser: 2), .bt709)
        XCTAssertEqual(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorTransfer.bt709, container: 1, parser: 2), .bt709)
        XCTAssertEqual(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorMatrix.bt709, container: 1, parser: 2), .bt709)
        XCTAssertNil(try HLSSourceVideoProjection.reconcileColor(parameterSet: Optional<DemuxColorPrimaries>.none, container: 2, parser: 2))
        XCTAssertNil(try HLSSourceVideoProjection.reconcileColor(parameterSet: Optional<DemuxColorTransfer>.none, container: 2, parser: 2))
        XCTAssertNil(try HLSSourceVideoProjection.reconcileColor(parameterSet: Optional<DemuxColorMatrix>.none, container: 2, parser: 2))
    }

    func testVideoColorProjectionDoesNotDropUnsupportedPresentCodes() {
        for code in [Int32(0), 3, 255, 65_536, -1] {
            XCTAssertEqual(HLSSourceVideoProjection.colorCode(code), code)
            XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorPrimaries.bt709, container: code, parser: 2)) { error in
                guard case HLSSourceVideoProjection.Failure.contradictory = error else { return XCTFail("present primaries code disappeared") }
            }
            XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: DemuxColorTransfer.bt709, container: code, parser: 2)) { error in
                guard case HLSSourceVideoProjection.Failure.contradictory = error else { return XCTFail("present transfer code disappeared") }
            }
            XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: Optional<DemuxColorPrimaries>.none, container: code, parser: 2)) { error in
                guard case HLSSourceVideoProjection.Failure.unsupportedColor = error else { return XCTFail("unsupported primaries gained supported evidence") }
            }
            XCTAssertThrowsError(try HLSSourceVideoProjection.reconcileColor(parameterSet: Optional<DemuxColorTransfer>.none, container: code, parser: 2)) { error in
                guard case HLSSourceVideoProjection.Failure.unsupportedColor = error else { return XCTFail("unsupported transfer gained supported evidence") }
            }
        }
    }
}

extension HLSCompatibilityProbeTests {
    func testPaidRealInitializationInspectionProducesOnlyBoundPlaintextIdentity() async throws {
        for fragmented in [false, true] {
            let item = try initializationCase(fragmented: fragmented, ranged: !fragmented)
            let charge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
            let facts = try await HLSCompatibilityProbe(transport: item.transport).inspect(item.source, retainingFacts: charge)
            let receipts = facts.initializationReceipts
            XCTAssertEqual(receipts.count, 1)
            XCTAssertLessThanOrEqual(receipts.count, HLSInitializationReceipts.maximumCount)
            XCTAssertEqual(receipts.plaintextByteCount(source: item.source, originalMediaURL: item.mediaURL,
                originalResource: item.map, originalEncryption: .none), item.header.count)
            XCTAssertTrue(receipts.matches(plaintext: item.header, source: item.source, originalMediaURL: item.mediaURL,
                originalResource: item.map, originalEncryption: .none, replacementRange: item.map.range, replacementEncryption: .none))
            let legacyFacts = HLSCompatibilityFacts(source: item.source, media: facts.media, complete: facts.complete, inspectedBytes: facts.inspectedBytes)
            XCTAssertEqual(legacyFacts.formatFingerprint, facts.formatFingerprint)
            XCTAssertEqual(legacyFacts.initializationReceipts.count, 0)
            XCTAssertFalse(String(reflecting: receipts).contains("secret"))
            XCTAssertEqual(facts.media.first?.container, fragmented ? .fragmentedMP4 : .mpegTS)
        }
    }

    func testInitializationReceiptRejectsOwnerGenerationRoleDeclarationAndByteMismatch() async throws {
        let item = try initializationCase(fragmented: false, ranged: true, laterMap: true)
        let charge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
        let receipts = try await HLSCompatibilityProbe(transport: item.transport).inspect(item.source, retainingFacts: charge).initializationReceipts
        func matches(_ bytes: Data, source: ResolvedPlaybackSource? = nil, mediaURL: URL? = nil,
                     resource: HLSManifestGraph.Resource? = nil, range: HLSByteRange? = nil,
                     encryption: HLSManifestGraph.Encryption = .none) -> Bool {
            receipts.matches(plaintext: bytes, source: source ?? item.source, originalMediaURL: mediaURL ?? item.mediaURL,
                originalResource: resource ?? item.map, originalEncryption: .none,
                replacementRange: range ?? item.map.range, replacementEncryption: encryption)
        }
        let otherOwner = ResolvedPlaybackSource(context: try sourceContext(), responseURL: item.source.responseURL,
            generation: item.source.generation, topology: item.source.topology)
        let nextGeneration = ResolvedPlaybackSource(context: item.source.context, responseURL: item.source.responseURL,
            generation: item.source.generation + 1, topology: item.source.topology)
        XCTAssertFalse(matches(item.header, source: otherOwner))
        XCTAssertFalse(matches(item.header, source: nextGeneration))
        XCTAssertFalse(matches(item.header, mediaURL: URL(string: "https://example.test/another-role")!))
        XCTAssertFalse(matches(item.header, resource: .init(url: URL(string: "https://example.test/later-init?sig=secret")!, range: nil)))
        XCTAssertFalse(matches(item.header, range: .init(offset: 1, length: Int64(item.header.count))))
        XCTAssertFalse(matches(item.header, range: .init(offset: 0, length: Int64(item.header.count + 1))))
        XCTAssertFalse(matches(item.header, encryption: .aes128(keyURL: URL(string: "https://example.test/key")!, iv: Data(repeating: 0, count: 16))))
        var changed = item.header
        changed[0] ^= 1
        XCTAssertFalse(matches(changed))
        XCTAssertFalse(matches(Data(item.header.dropLast())))
        XCTAssertNil(receipts.plaintextByteCount(source: item.source, originalMediaURL: item.mediaURL,
            originalResource: .init(url: URL(string: "https://example.test/later-init?sig=secret")!, range: nil), originalEncryption: .none))
        let requests = await item.transport.requests
        XCTAssertFalse(requests.contains { $0.url.path == "/later-init" })
    }

    func testLegacyAndInjectedInspectionCannotMintInitializationReceipts() async throws {
        let item = try initializationCase(fragmented: false)
        let probe = HLSCompatibilityProbe(transport: item.transport)
        let legacy = try await probe.inspect(item.source)
        XCTAssertEqual(legacy.initializationReceipts.count, 0)
        let charge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
        let injected = try await HLSCompatibilityProbe(transport: item.transport, inspector: SourceFactInspector())
            .inspect(item.source, retainingFacts: charge)
        XCTAssertEqual(injected.initializationReceipts.count, 0)
        let rawSource = ResolvedPlaybackSource(context: item.source.context, responseURL: item.mediaURL,
            generation: item.source.generation, topology: .media(item.header + item.sample))
        let rawFacts = try await probe.inspect(rawSource, retainingFacts: charge)
        XCTAssertEqual(rawFacts.initializationReceipts.count, 0)
        let insufficient = try HLSApplicationLifetimeCharge(bytes: 1)
        do {
            _ = try await probe.inspect(item.source, retainingFacts: insufficient)
            XCTFail("unpaid receipt metadata was admitted")
        } catch { XCTAssertEqual(error as? HLSSourceError, .capacity) }
    }

    func testInitializationReceiptRetainsOriginalParentRoleDeclarations() async throws {
        let item = try initializationCase(fragmented: false)
        guard case let .hls(mediaGraph) = item.source.topology else { return XCTFail("missing media graph") }
        let masterURL = URL(string: "https://example.test/master?sig=secret")!
        func source(bandwidth: Int) throws -> ResolvedPlaybackSource {
            let master = try HLSManifestGraph.parse(data: Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth)\n\(item.mediaURL.absoluteString)\n".utf8), responseURL: masterURL)
            let documents = master.documents.merging(mediaGraph.documents) { first, _ in first }
            return ResolvedPlaybackSource(context: item.source.context, responseURL: masterURL, generation: item.source.generation,
                topology: .hls(HLSManifestGraph(rootURL: masterURL, documents: documents, aliases: [:])))
        }
        let original = try source(bandwidth: 1000)
        let charge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
        let facts = try await HLSCompatibilityProbe(transport: item.transport).inspect(original, retainingFacts: charge)
        XCTAssertNotNil(facts.initializationReceipts.plaintextByteCount(source: original, originalMediaURL: item.mediaURL,
            originalResource: item.map, originalEncryption: .none))
        XCTAssertNil(facts.initializationReceipts.plaintextByteCount(source: try source(bandwidth: 2000), originalMediaURL: item.mediaURL,
            originalResource: item.map, originalEncryption: .none))
    }

    func testInitializationReceiptAliasRetainsTheExistingFactsChargeUntilLastRelease() async throws {
        let item = try initializationCase(fragmented: false)
        weak var retained: HLSApplicationLifetimeCharge?
        var alias: HLSInitializationReceipts?
        do {
            let charge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
            retained = charge
            let facts = try await HLSCompatibilityProbe(transport: item.transport).inspect(item.source, retainingFacts: charge)
            alias = facts.initializationReceipts
        }
        XCTAssertNotNil(retained)
        XCTAssertEqual(alias?.count, 1)
        alias = nil
        XCTAssertNil(retained)
    }

    func testEncryptedInitializationReceiptIdentifiesInspectedPlaintextAcrossKeyLocatorRotation() async throws {
        let item = try initializationCase(fragmented: false, encryptedMap: true)
        let charge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
        let facts = try await HLSCompatibilityProbe(transport: item.transport).inspect(item.source, retainingFacts: charge)
        XCTAssertEqual(facts.initializationReceipts.plaintextByteCount(source: item.source, originalMediaURL: item.mediaURL,
            originalResource: item.map, originalEncryption: item.encryption), item.header.count)
        let renewedProtection = HLSManifestGraph.Encryption.aes128(keyURL: URL(string: "https://example.test/new-key?sig=rotated")!,
            iv: Data(repeating: 1, count: 16))
        XCTAssertTrue(facts.initializationReceipts.matches(plaintext: item.header, source: item.source, originalMediaURL: item.mediaURL,
            originalResource: item.map, originalEncryption: item.encryption, replacementRange: nil, replacementEncryption: renewedProtection))
        XCTAssertFalse(facts.initializationReceipts.matches(plaintext: item.header, source: item.source, originalMediaURL: item.mediaURL,
            originalResource: item.map, originalEncryption: item.encryption, replacementRange: nil, replacementEncryption: .none))
        let ciphertext = try encryptInitialization(item.header)
        XCTAssertFalse(facts.initializationReceipts.matches(plaintext: ciphertext, source: item.source, originalMediaURL: item.mediaURL,
            originalResource: item.map, originalEncryption: item.encryption, replacementRange: nil, replacementEncryption: renewedProtection))
    }

    func testInitializationReceiptCardinalityAdmissionPrecedesResourceLoading() async throws {
        let context = try sourceContext()
        let names = (0...HLSInitializationReceipts.maximumCount).map { "media\($0)" }
        let master = try HLSManifestGraph.parse(data: Data(("#EXTM3U\n" + names.map { "#EXT-X-STREAM-INF:BANDWIDTH=1\n\($0)\n" }.joined()).utf8), responseURL: context.entryURL)
        var documents = master.documents
        for name in names {
            let child = URL(string: "https://example.test/\(name)")!
            let media = try HLSManifestGraph.parse(data: Data("#EXTM3U\n#EXT-X-MAP:URI=\"init\"\n#EXTINF:1,\nsegment\n".utf8), responseURL: child)
            documents.merge(media.documents) { old, _ in old }
        }
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1,
            topology: .hls(HLSManifestGraph(rootURL: context.entryURL, documents: documents, aliases: [:])))
        let transport = SourceTestTransport(responses: [:])
        let charge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
        do {
            _ = try await HLSCompatibilityProbe(transport: transport, inspector: SourceFactInspector()).inspect(source, retainingFacts: charge)
            XCTFail("unbounded retained initialization metadata was admitted")
        } catch { XCTAssertEqual(error as? HLSSourceError, .graphLimit) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testMultiVariantMasterDoesNotShareCumulativeEightMiBCap() async throws {
        // 3 variants * 3 MiB = 9 MiB cumulative (> 8 MiB), but each variant stays
        // well within the 8 MiB per-variant working-memory cap.
        let context = try sourceContext()
        let variantSize = 3 * 1_024 * 1_024
        let names = ["v0", "v1", "v2"]
        let masterText = "#EXTM3U\n" + names.enumerated().map { idx, name in
            "#EXT-X-STREAM-INF:BANDWIDTH=\((idx + 1) * 1_000_000)\n\(name).m3u8\n"
        }.joined()
        let master = try HLSManifestGraph.parse(data: Data(masterText.utf8), responseURL: context.entryURL)
        var documents = master.documents
        var responses: [URL: HLSResourceResponse] = [:]
        for name in names {
            let playlistURL = URL(string: "https://example.test/\(name).m3u8")!
            let segmentURL = URL(string: "https://example.test/\(name).ts")!
            let media = try HLSManifestGraph.parse(
                data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n\(name).ts\n".utf8),
                responseURL: playlistURL
            )
            documents.merge(media.documents) { old, _ in old }
            responses[segmentURL] = HLSResourceResponse(
                responseURL: segmentURL,
                data: Data(repeating: 0x47, count: variantSize),
                completeness: .complete
            )
        }
        let source = ResolvedPlaybackSource(
            context: context,
            responseURL: context.entryURL,
            generation: 1,
            topology: .hls(HLSManifestGraph(rootURL: context.entryURL, documents: documents, aliases: [:]))
        )
        let facts = try await HLSCompatibilityProbe(
            transport: SourceTestTransport(responses: responses),
            inspector: SourceFactInspector()
        ).inspect(source)
        XCTAssertEqual(facts.media.count, 3)
        XCTAssertEqual(facts.inspectedBytes, variantSize)
        XCTAssertLessThanOrEqual(facts.inspectedBytes, HLSCompatibilityProbe.maximumBytes)
    }

    func testFMP4InitPlusSampleAndAES128DoNotDoubleCountBytes() async throws {
        // fMP4 init + sample totaling 5 MiB (> 4 MiB half-cap) must not fail from double-accounting.
        let context = try sourceContext(url: URL(string: "https://example.test/fmp4.m3u8")!)
        let initURL = URL(string: "https://example.test/init.mp4")!
        let sampleURL = URL(string: "https://example.test/seg0.m4s")!
        let fmp4Playlist = "#EXTM3U\n#EXT-X-MAP:URI=\"\(initURL.absoluteString)\"\n#EXTINF:4,\n\(sampleURL.absoluteString)\n"
        let fmp4Graph = try HLSManifestGraph.parse(data: Data(fmp4Playlist.utf8), responseURL: context.entryURL)
        let fmp4Source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .hls(fmp4Graph))
        let fmp4Transport = SourceTestTransport(responses: [
            initURL: HLSResourceResponse(responseURL: initURL, data: Data(repeating: 0x11, count: 64 * 1_024)),
            sampleURL: HLSResourceResponse(responseURL: sampleURL, data: Data(repeating: 0x22, count: 5 * 1_024 * 1_024)),
        ])
        let fmp4Facts = try await HLSCompatibilityProbe(transport: fmp4Transport, inspector: SourceFactInspector()).inspect(fmp4Source)
        XCTAssertEqual(fmp4Facts.media.count, 1)
        XCTAssertEqual(fmp4Facts.inspectedBytes, 64 * 1_024 + 5 * 1_024 * 1_024)

        // AES-128 encrypted 5 MiB segment (> 4 MiB half-cap) must not fail from double-accounting.
        let encContext = try sourceContext(url: URL(string: "https://example.test/enc.m3u8")!)
        let keyURL = URL(string: "https://example.test/key.bin")!
        let encSegURL = URL(string: "https://example.test/enc0.ts")!
        let encPlaylist = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"\(keyURL.absoluteString)\",IV=0x00000000000000000000000000000000\n#EXTINF:4,\n\(encSegURL.absoluteString)\n"
        let encGraph = try HLSManifestGraph.parse(data: Data(encPlaylist.utf8), responseURL: encContext.entryURL)
        let encSource = ResolvedPlaybackSource(context: encContext, responseURL: encContext.entryURL, generation: 2, topology: .hls(encGraph))
        let ciphertext = try encryptInitialization(Data(repeating: 0x47, count: 5 * 1_024 * 1_024))
        let encTransport = SourceTestTransport(responses: [
            keyURL: HLSResourceResponse(responseURL: keyURL, data: Data(0..<16)),
            encSegURL: HLSResourceResponse(responseURL: encSegURL, data: ciphertext),
        ])
        let encFacts = try await HLSCompatibilityProbe(transport: encTransport, inspector: SourceFactInspector()).inspect(encSource)
        XCTAssertEqual(encFacts.media.count, 1)
        XCTAssertLessThanOrEqual(encFacts.inspectedBytes, HLSCompatibilityProbe.maximumBytes)
    }

    private func initializationCase(fragmented: Bool, ranged: Bool = false, laterMap: Bool = false, encryptedMap: Bool = false) throws ->
        (source: ResolvedPlaybackSource, transport: SourceTestTransport, mediaURL: URL, map: HLSManifestGraph.Resource,
         encryption: HLSManifestGraph.Encryption, header: Data, sample: Data) {
        let header: Data
        let sample: Data
        if fragmented {
            header = try sourceFixture("progressive-init.mp4")
            sample = try sourceFixture("progressive-0.m4s")
        } else {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
            let bytes = try Data(contentsOf: url)
            // The public TS fixture begins with its ordinary SDT/PAT/PMT packets.
            // Partitioning preserves every original byte and all coded timestamps.
            header = Data(bytes.prefix(188 * 3)); sample = Data(bytes.dropFirst(188 * 3))
        }
        let context = try sourceContext(url: URL(string: "https://example.test/media?sig=secret")!)
        let mapURL = URL(string: "https://example.test/init?sig=secret")!
        let segmentURL = URL(string: "https://example.test/segment")!
        let byteRange = ranged ? ",BYTERANGE=\"\(header.count)@0\"" : ""
        let keyURL = URL(string: "https://example.test/key?sig=secret")!
        let keyLine = encryptedMap ? "#EXT-X-KEY:METHOD=AES-128,URI=\"\(keyURL.absoluteString)\",IV=0x00000000000000000000000000000000\n" : ""
        let clearSegment = encryptedMap ? "#EXT-X-KEY:METHOD=NONE\n" : ""
        var text = "#EXTM3U\n\(keyLine)#EXT-X-MAP:URI=\"\(mapURL.absoluteString)\"\(byteRange)\n\(clearSegment)#EXTINF:1,\n\(segmentURL.absoluteString)\n"
        if laterMap { text += "#EXT-X-MAP:URI=\"https://example.test/later-init?sig=secret\"\n#EXTINF:1,\nlater-segment\n" }
        let graph = try HLSManifestGraph.parse(data: Data(text.utf8), responseURL: context.entryURL)
        let first = try XCTUnwrap(graph.documents[context.entryURL]?.segments.first)
        let map = try XCTUnwrap(first.initialization)
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 7, topology: .hls(graph))
        let transportedHeader = try encryptedMap ? encryptInitialization(header) : header
        let transport = SourceTestTransport(responses: [mapURL: HLSResourceResponse(responseURL: mapURL, data: transportedHeader),
            keyURL: HLSResourceResponse(responseURL: keyURL, data: Data(0..<16)),
            segmentURL: HLSResourceResponse(responseURL: segmentURL, data: sample)])
        return (source, transport, context.entryURL, map, first.initializationEncryption, header, sample)
    }

    private func encryptInitialization(_ plaintext: Data) throws -> Data {
        // Ordinary in-memory test input only; no generated/persisted fixture or
        // production encryption/minting interface is added.
        let key = Data(0..<16), iv = Data(repeating: 0, count: 16)
        var output = Data(count: plaintext.count + kCCBlockSizeAES128)
        var written = 0
        let status = output.withUnsafeMutableBytes { target in
            plaintext.withUnsafeBytes { input in key.withUnsafeBytes { keyBytes in iv.withUnsafeBytes { ivBytes in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    keyBytes.baseAddress, key.count, ivBytes.baseAddress, input.baseAddress, input.count,
                    target.baseAddress, target.count, &written)
            } } }
        }
        guard status == kCCSuccess else { throw HLSSourceError.unsupportedMedia }
        output.removeSubrange(written..<output.count)
        return output
    }
}
