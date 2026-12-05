// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

/// 共享的 Dolby (AC-3 / E-AC-3) 传输流夹具与生产者辅助工具。
enum DolbyTSFixtureBuilder {
    static func fixtureFrame(enhanced: Bool, bundle: Bundle) throws -> Data {
        if enhanced {
            let url = try XCTUnwrap(bundle.url(forResource: "eac3-main-6x1block-5.1", withExtension: "eac3"))
            let bytes = try Data(contentsOf: url)
            let size = 2 * ((Int(bytes[2] & 7) << 8 | Int(bytes[3])) + 1)
            let frame = Data(bytes.prefix(size))
            XCTAssertEqual(try EAC3FrameInspector.inspect(frame).sampleCount, 256)
            return frame
        }
        let url = try XCTUnwrap(bundle.url(forResource: "ac3-48k-5point1", withExtension: "mov"))
        let bytes = try Data(contentsOf: url)
        var offset = 0
        while offset + 8 <= bytes.count {
            let size = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard size >= 8, size <= bytes.count - offset else { throw HLSSourceError.incompleteEvidence }
            if String(data: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) == "mdat" {
                // Existing pinned public fixture has 1792-byte AC-3 syncframes.
                guard size >= 8 + 1_792 else { throw HLSSourceError.incompleteEvidence }
                let frame = Data(bytes[(offset + 8)..<(offset + 8 + 1_792)])
                XCTAssertEqual(try AC3FrameInspector.inspect(frame).sampleCount, 1_536)
                return frame
            }
            offset += size
        }
        throw HLSSourceError.incompleteEvidence
    }

    static func makeTS(enhanced: Bool, payloads: [Data], timestamps: [Int64]) -> Data {
        func section(_ bytes: [UInt8]) -> [UInt8] {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                crc ^= UInt32(byte) << 24
                for _ in 0..<8 {
                    crc = (crc << 1) ^ (crc & 0x8000_0000 == 0 ? 0 : 0x04C1_1DB7)
                }
            }
            return bytes + [
                UInt8(truncatingIfNeeded: crc >> 24),
                UInt8(truncatingIfNeeded: crc >> 16),
                UInt8(truncatingIfNeeded: crc >> 8),
                UInt8(truncatingIfNeeded: crc),
            ]
        }
        func psi(pid: UInt16, bytes: [UInt8]) -> Data {
            let payload = [UInt8(0)] + section(bytes)
            return Data(
                [0x47, 0x40 | UInt8(pid >> 8), UInt8(truncatingIfNeeded: pid), 0x10]
                    + payload
                    + Array(repeating: 0xFF, count: 184 - payload.count)
            )
        }
        var result = psi(pid: 0, bytes: [0, 0xB0, 13, 0, 1, 0xC1, 0, 0, 0, 1, 0xF0, 0])
        let registration = Array((enhanced ? "EAC3" : "AC-3").utf8)
        result += psi(
            pid: 0x1000,
            bytes: [2, 0xB0, 24, 0, 1, 0xC1, 0, 0, 0xE1, 0, 0xF0, 0, enhanced ? 0x87 : 0x81, 0xE1, 0, 0xF0, 6, 5, 4]
                + registration
        )
        var continuity: UInt8 = 0
        for (payload, pts) in zip(payloads, timestamps) {
            let size = payload.count + 8
            let stamp: [UInt8] = [
                0x21 | UInt8((pts >> 29) & 14),
                UInt8((pts >> 22) & 255),
                UInt8((pts >> 14) & 254) | 1,
                UInt8((pts >> 7) & 255),
                UInt8((pts << 1) & 254) | 1,
            ]
            let pes = Data([0, 0, 1, 0xBD, UInt8(size >> 8), UInt8(size & 255), 0x80, 0x80, 5] + stamp) + payload
            var offset = 0
            while offset < pes.count {
                let count = min(184, pes.count - offset)
                var packet: [UInt8] = [0x47, offset == 0 ? 0x41 : 1, 0, (count == 184 ? 0x10 : 0x30) | continuity]
                if count < 184 {
                    let adaptation = 183 - count
                    packet.append(UInt8(adaptation))
                    if adaptation > 0 {
                        packet.append(0)
                        packet += Array(repeating: 0xFF, count: adaptation - 1)
                    }
                }
                packet += pes[offset..<(offset + count)]
                result += Data(packet)
                continuity = (continuity + 1) & 15
                offset += count
            }
        }
        return result
    }
}

final class DolbyProducerTestHarness {
    let source: AudioTrackDescriptor
    let copies: HLSAudioCopyOwnership
    let producer: DolbyAudioSourceProducer
    private var timeline: HLSTimelineCoordinator?

    init(sourceDescriptor: AudioTrackDescriptor? = nil) throws {
        source = sourceDescriptor ?? AudioTrackDescriptor(
            streamIndex: 1,
            codec: .eac3,
            timeBase: MediaRational(num: 1, den: 48_000)!,
            sampleRate: 48_000,
            channelLayout: .init(channelCount: 2, nativeMask: 3),
            extradata: Data(),
            metadata: .init(role: .main, service: .independentMain, dispositions: [.default])
        )
        copies = HLSAudioCopyOwnership(
            maximumCompressedBytes: 8 * 1_024 * 1_024,
            maximumPCMBytes: 1_024,
            capacity: 256
        )
        let executor = PlaybackControlExecutor(
            allocator: PlaybackIdentityAllocator(),
            applyIngress: { _ in .applied },
            applyTerminalIngress: { _ in },
            applyOutputControl: { _, _ in .rejected }
        )
        producer = try DolbyAudioSourceProducer(
            tracks: .init(selectedProgramID: 7, video: nil, audio: source),
            binding: .init(
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 1),
                itemGeneration: .init(rawValue: 1),
                mediaEpoch: .init(rawValue: 1),
                publicationParticipantID: .init(rawValue: 1),
                renditionIdentity: .init(rawValue: 1),
                writerIdentity: .init(rawValue: 1)
            ),
            sharedControlExecutor: executor,
            copyOwnership: copies
        )
    }

    func authorization() throws -> CompressedAudioCandidatePlanAuthorization {
        let output = try XCTUnwrap(producer.outputPlanBinding)
        let parser = ScriptedFFmpegParserFactory { handle, _, bytes, pts, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedAudioFrame(
                bytes: bytes,
                pts: pts,
                sampleRate: 48_000,
                channels: 2,
                frameSamples: 1_536,
                nativeMask: 3
            ))
        }
        let timeline = HLSTimelineCoordinator(parserFactory: parser, compressedAudioOutputPlanBinding: output)
        self.timeline = timeline
        _ = try timeline.consume(.tracks(.init(selectedProgramID: 7, video: nil, audio: source)))
        let bytes = EAC3AssemblerFixture.make(
            blockCount: 6,
            streamType: 0,
            substreamID: 0,
            bsid: 16,
            bsmod: 0,
            convsync: nil,
            hasJOC: false
        )
        _ = try timeline.consume(.packet(.init(
            streamIndex: 1,
            codec: .audio(.eac3),
            data: bytes,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid,
            duration: .invalid,
            isKey: false,
            isCorrupt: false
        )))
        return try XCTUnwrap(producer.coordinator.authorizeCompressedCandidate(
            try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
        ))
    }

    func proof(
        id: UInt64,
        sample: Int64,
        blocks: Int = 6,
        convsync: Bool? = nil,
        generation: UInt64 = 1,
        payload: Data? = nil
    ) throws -> DolbyAudioFrameProof {
        let bytes = payload ?? EAC3AssemblerFixture.make(
            blockCount: blocks,
            streamType: 0,
            substreamID: 0,
            bsid: 16,
            bsmod: 0,
            convsync: convsync,
            hasJOC: false
        )
        let tail = HLSAudioCopyTail(try XCTUnwrap(copies.compressedInput.acquire(bytes: bytes.count)))
        let framed = FramedCompressedAudioFrame(
            payload: bytes,
            presentationTimeStamp: CMTime(value: sample, timescale: 48_000),
            parserSampleCount: Int32(blocks * 256),
            parserSampleRate: 48_000,
            parserChannelLayout: source.channelLayout,
            containerMarkedCorrupt: false,
            hlsCopyTail: tail
        )
        let inspected = try EAC3AudioCodecProfile().inspect(framed, source: source)
        return try producer.makeProof(
            id: id,
            generation: .init(rawValue: generation),
            framed: framed,
            inspected: inspected
        )
    }
}
