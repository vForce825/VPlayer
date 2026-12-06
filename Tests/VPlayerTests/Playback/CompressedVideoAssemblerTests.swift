// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class CompressedVideoAssemblerTests: XCTestCase, VideoAssemblerTestSupport {
    // 灰色合成帧的 Main 10 参数集；SPS 使用兼容曲线，HLG 由解复用器解析 SEI 得到。
    private let compatibilityParameterSets = [
            Data([0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00,
                  0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x1E, 0x95, 0x98, 0x09]),
            Data([0x42, 0x01, 0x01, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00,
                  0x03, 0x00, 0x00, 0x03, 0x00, 0x1E, 0xA0, 0x10, 0x20, 0x49, 0x36, 0x59,
                  0x59, 0xA4, 0x93, 0x2B, 0xC0, 0x5A, 0x84, 0x87, 0x04, 0x82, 0x00, 0x00,
                  0x03, 0x00, 0x02, 0x00, 0x00, 0x03, 0x00, 0x32, 0x10]),
            Data([0x44, 0x01, 0xC1, 0x72, 0xB4, 0x22, 0x40]),
    ]

    func testFractional5994FPSParserPTSReachFinalSampleTimingWithoutTimelineStretch() throws {
        let generation = MediaGeneration(rawValue: 1)
        let duration = CMTime(value: 1_001, timescale: 60_000)
        let tracks = DemuxTrackSet(selectedProgramID: 1, video: VideoTrackDescriptor(
            streamIndex: 0, codec: .h264,
            timeBase: try XCTUnwrap(MediaRational(num: 1, den: 60_000)),
            width: 64, height: 36, videoDelay: 0, extradata: Data(),
            frameRate: MediaRational(num: 60_000, den: 1_001)), audio: nil)
        var units: [CompressedVideoAccessUnit] = []
        let assembler = try CompressedVideoAssembler(trackSet: tracks,
            generationProvider: { generation }, eventSink: {
                if case .accessUnit(let unit) = $0 { units.append(unit) }
            }, parserFactory: ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                    bytes: AssemblerTestFixtures.h264AccessUnit(),
                    pts: Int64(index) * 1_001, dts: Int64(index) * 1_001,
                    duration: duration, fieldOrder: 1, topFieldFirst: nil, interlaced: false))
            }, formatState: AssemblyFormatState(trackSet: tracks))
        for index in 0..<60 {
            let pts = CMTime(value: Int64(index) * 1_001, timescale: 60_000)
            try assembler.push(AssemblerTestFixtures.videoPacket(pts: pts, dts: pts, duration: duration))
        }
        try assembler.drain()
        XCTAssertEqual(units.count, 60)
        XCTAssertTrue(units.allSatisfy { $0.parserMetadata.sourcePTS90k != nil },
            "Legal fractional transport ticks are timestamps, not missing PTS")

        let pixelBuffer = try VideoTestFactories.nv12()
        var normalizer = PresentationTimestampNormalizer(generation: generation)
        let frames = units.map { unit in
            DecodedVideoFrame(accessUnitID: unit.id, pixelBuffer: pixelBuffer,
                presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(unit.sampleBuffer),
                duration: duration, generation: generation, parserMetadata: unit.parserMetadata,
                formatMetadata: VideoTestFactories.metadata())
        }
        let normalized = frames.flatMap { normalizer.push($0, discontinuity: false) } + normalizer.drain()
        let builder = VideoImageSampleBufferBuilder()
        XCTAssertEqual(normalized.count, 60)
        for (index, frame) in normalized.enumerated() {
            let sample = try builder.make(frame: VideoPresentationFrame(pixelBuffer: pixelBuffer,
                presentationTimeStamp: frame.presentationTimeStamp, duration: frame.frameDuration,
                generation: generation, sequenceNumber: UInt64(index),
                sourceAccessUnitID: frame.frame.accessUnitID, formatMetadata: frame.frame.formatMetadata))
            let expected = Double(index) * 1_001 / 60_000
            XCTAssertEqual(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)),
                expected, accuracy: 0.5 / 90_000 + 1e-12)
            XCTAssertEqual(CMTimeGetSeconds(CMSampleBufferGetDuration(sample)),
                1_001.0 / 60_000, accuracy: 1.0 / 90_000 + 1e-12)
            XCTAssertFalse(frame.timingWasSynthesized)
        }
    }

    func testHEVCAssemblerPreservesEffectiveHLGMetadataFromDemuxForLegacyAndOwnedFormats() throws {
        let parameterSets = compatibilityParameterSets
        let tracks = DemuxTrackSet(selectedProgramID: 1, video: VideoTrackDescriptor(
            streamIndex: 0, codec: .hevc,
            timeBase: try XCTUnwrap(MediaRational(num: 1, den: 90_000)),
            width: 128, height: 72, videoDelay: 0,
            extradata: AssemblerTestFixtures.annexBParameterSets(parameterSets),
            videoMetadata: DemuxVideoMetadata(range: .limited, primaries: .bt2020,
                transfer: .hlg, matrix: .bt2020Nonconstant)), audio: nil)
        for owned in [false, true] {
            var formats: [CMFormatDescription] = []
            var samples: [CMSampleBuffer] = []
            let factory = ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                    bytes: AssemblerTestFixtures.annexBParameterSets(parameterSets)
                        + AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false)))
            }
            let state = AssemblyFormatState(trackSet: tracks)
            let ownership = owned ? HLSVideoCopyOwnership(maximumPayloadBytes: 4_096,
                applicationLedger: HLSDeliveryApplicationChargeLedger()) : nil
            var subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: {
                    switch $0 {
                    case let .format(format, _): formats.append(format)
                    case let .accessUnit(unit): samples.append(unit.sampleBuffer)
                    }
                }, parserFactory: factory, formatState: state, hlsCopyOwnership: ownership)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            // 同一参数集恢复后仍应保持有效传递函数。
            subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 2) }, eventSink: {
                    switch $0 {
                    case let .format(format, _): formats.append(format)
                    case let .accessUnit(unit): samples.append(unit.sampleBuffer)
                    }
                }, parserFactory: factory, formatState: state, hlsCopyOwnership: ownership)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            XCTAssertEqual(formats.count, 2)
            for format in formats + samples.compactMap(CMSampleBufferGetFormatDescription) {
                XCTAssertEqual(CMFormatDescriptionGetExtension(format,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                    kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                XCTAssertEqual(CMFormatDescriptionGetExtension(format,
                    extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String,
                    kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String)
                XCTAssertEqual(CMFormatDescriptionGetExtension(format,
                    extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String,
                    kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String)
            }
        }
    }

    func testHEVCChangedSPSAndRestoreDoNotReuseOldDemuxColorMetadata() throws {
        let initial = compatibilityParameterSets
        var changed = initial
        changed[1][31] = 0x88 // 合成 SPS 的传递函数从 BT.2020 兼容曲线改为 PQ。
        let tracks = DemuxTrackSet(selectedProgramID: 1, video: VideoTrackDescriptor(
            streamIndex: 0, codec: .hevc,
            timeBase: try XCTUnwrap(MediaRational(num: 1, den: 90_000)),
            width: 128, height: 72, videoDelay: 0,
            extradata: AssemblerTestFixtures.annexBParameterSets(initial),
            videoMetadata: DemuxVideoMetadata(range: .limited, primaries: .bt2020,
                transfer: .hlg, matrix: .bt2020Nonconstant)), audio: nil)
        for owned in [false, true] {
            var formats: [CMFormatDescription] = []
            var samples: [CMSampleBuffer] = []
            let factory = ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
                let parameters = handle.pushCount == 1 ? initial : changed
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                    bytes: AssemblerTestFixtures.annexBParameterSets(parameters)
                        + AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false)))
            }
            let state = AssemblyFormatState(trackSet: tracks)
            let ownership = owned ? HLSVideoCopyOwnership(maximumPayloadBytes: 4_096,
                applicationLedger: HLSDeliveryApplicationChargeLedger()) : nil
            let sink: (VideoAssemblerEvent) -> Void = {
                switch $0 {
                case let .format(format, _): formats.append(format)
                case let .accessUnit(unit): samples.append(unit.sampleBuffer)
                }
            }
            var subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: sink,
                parserFactory: factory, formatState: state, hlsCopyOwnership: ownership)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            let snapshot = state.snapshot()
            let restoredState = AssemblyFormatState(trackSet: tracks,
                videoParameterSets: snapshot.videoParameterSets,
                hlsVideoParameterSetOwner: snapshot.hlsVideoParameterSetOwner,
                audioSystemFormat: snapshot.audioSystemFormat,
                videoPreferredTransfer: snapshot.videoPreferredTransfer,
                videoSequenceEnded: snapshot.videoSequenceEnded)
            XCTAssertEqual(try restoredState.fingerprint(), try state.fingerprint())
            subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 2) }, eventSink: sink,
                parserFactory: ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
                    try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                        bytes: AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false)))
                }, formatState: restoredState, hlsCopyOwnership: ownership)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            XCTAssertEqual(formats.count, 3)
            XCTAssertEqual(samples.count, 3)
            for format in Array(formats.dropFirst())
                + samples.dropFirst().compactMap(CMSampleBufferGetFormatDescription) {
                XCTAssertEqual(CMFormatDescriptionGetExtension(format,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                    kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            }
        }
    }

    func testHEVCAssemblerReadsATCWhenDemuxOnlyReportsCompatibilityTransferAndRestoresIt() throws {
        let parameters = compatibilityParameterSets
        let tracks = DemuxTrackSet(selectedProgramID: 1, video: VideoTrackDescriptor(
            streamIndex: 0, codec: .hevc,
            timeBase: try XCTUnwrap(MediaRational(num: 1, den: 90_000)),
            width: 128, height: 72, videoDelay: 0,
            extradata: AssemblerTestFixtures.annexBParameterSets(parameters),
            videoMetadata: DemuxVideoMetadata(range: .limited, primaries: .bt2020,
                transfer: .bt2020, matrix: .bt2020Nonconstant)), audio: nil)
        for owned in [false, true] {
            var formats: [(CMFormatDescription, MediaFormatFingerprint)] = []
            var samples: [CMSampleBuffer] = []
            let sink: (VideoAssemblerEvent) -> Void = {
                switch $0 {
                case let .format(format, fingerprint): formats.append((format, fingerprint))
                case let .accessUnit(unit): samples.append(unit.sampleBuffer)
                }
            }
            let state = AssemblyFormatState(trackSet: tracks)
            let ownership = owned ? HLSVideoCopyOwnership(maximumPayloadBytes: 4_096,
                applicationLedger: HLSDeliveryApplicationChargeLedger()) : nil
            var subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: sink,
                parserFactory: ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
                    let sei = index == 0 ? Data([0, 0, 1, 0x4E, 1, 147, 1, 18, 0x80]) : Data()
                    try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: sei
                        + AssemblerTestFixtures.annexBParameterSets(parameters)
                        + AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false,
                            nal: Data([0x02, 1, 0x80]))))
                }, formatState: state, hlsCopyOwnership: ownership)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            let snapshot = state.snapshot()
            let restoredState = AssemblyFormatState(trackSet: tracks,
                videoParameterSets: snapshot.videoParameterSets,
                hlsVideoParameterSetOwner: snapshot.hlsVideoParameterSetOwner,
                audioSystemFormat: snapshot.audioSystemFormat,
                videoPreferredTransfer: snapshot.videoPreferredTransfer,
                videoSequenceEnded: snapshot.videoSequenceEnded)
            XCTAssertEqual(try restoredState.fingerprint(), try state.fingerprint())
            subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 2) }, eventSink: sink,
                parserFactory: ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
                    let sei = index == 1 ? Data([0, 0, 1, 0x4E, 1, 147, 1, 16, 0x80]) : Data()
                    try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: sei
                        + AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false,
                            nal: Data([0x02, 1, 0x80]))))
                }, formatState: restoredState, hlsCopyOwnership: ownership)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            XCTAssertEqual(formats.count, 3)
            XCTAssertEqual(samples.count, 4)
            for format in formats.dropLast().map(\.0)
                + samples.dropLast().compactMap(CMSampleBufferGetFormatDescription) {
                XCTAssertEqual(CMFormatDescriptionGetExtension(format,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                    kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            }
            XCTAssertEqual(CMFormatDescriptionGetExtension(try XCTUnwrap(formats.last?.0),
                extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            XCTAssertNotEqual(formats.first?.1, formats.last?.1)
        }
    }

    func testHEVCAssemblerUsesATCFromExtradataWithoutRepeatedSEIInFrames() throws {
        let parameters = compatibilityParameterSets
        let tracks = DemuxTrackSet(selectedProgramID: 1, video: VideoTrackDescriptor(
            streamIndex: 0, codec: .hevc,
            timeBase: try XCTUnwrap(MediaRational(num: 1, den: 90_000)),
            width: 128, height: 72, videoDelay: 0,
            extradata: AssemblerTestFixtures.annexBParameterSets(parameters)
                + Data([0, 0, 1, 0x4E, 1, 147, 1, 18, 0x80]),
            videoMetadata: DemuxVideoMetadata(transfer: .bt2020)), audio: nil)
        for owned in [false, true] {
            var format: CMFormatDescription?
            let subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: {
                    if case let .accessUnit(unit) = $0 { format = CMSampleBufferGetFormatDescription(unit.sampleBuffer) }
                }, parserFactory: ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
                    try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes:
                        AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false,
                            nal: Data([0x26, 1, 0x80]))))
                }, formatState: AssemblyFormatState(trackSet: tracks),
                hlsCopyOwnership: owned ? HLSVideoCopyOwnership(maximumPayloadBytes: 4_096,
                    applicationLedger: HLSDeliveryApplicationChargeLedger()) : nil)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            XCTAssertEqual(CMFormatDescriptionGetExtension(try XCTUnwrap(format),
                extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        }
    }

    func testHEVCEOSKeepsSharedFormatFingerprintUntilNextVideoFormatIsKnown() throws {
        let parameters = compatibilityParameterSets
        let tracks = DemuxTrackSet(selectedProgramID: 1, video: VideoTrackDescriptor(
            streamIndex: 0, codec: .hevc,
            timeBase: try XCTUnwrap(MediaRational(num: 1, den: 90_000)),
            width: 128, height: 72, videoDelay: 0,
            extradata: AssemblerTestFixtures.annexBParameterSets(parameters),
            videoMetadata: DemuxVideoMetadata(transfer: .bt2020)), audio: nil)
        for owned in [false, true] {
            let state = AssemblyFormatState(trackSet: tracks)
            let subject = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: { _ in },
                parserFactory: ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
                    let sei = index == 1 ? Data() : Data([0, 0, 1, 0x4E, 1, 147, 1, 18, 0x80])
                    let eos = index == 1 ? Data([0, 0, 1, 0x48, 1, 0x80]) : Data()
                    try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: sei
                        + AssemblerTestFixtures.hevcAccessUnit(includeParameterSets: false,
                            nal: Data([index == 2 ? 0x26 : 0x02, 1, 0x80])) + eos))
                }, formatState: state, hlsCopyOwnership: owned ? HLSVideoCopyOwnership(
                    maximumPayloadBytes: 4_096, applicationLedger: HLSDeliveryApplicationChargeLedger()) : nil)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            let active = try state.fingerprint()
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            // 音频消费者读取同一状态，EOS 本身不能虚构一次音频格式漂移。
            XCTAssertEqual(try state.fingerprint(), active)
            try subject.push(AssemblerTestFixtures.videoPacket(codec: .hevc))
            XCTAssertEqual(try state.fingerprint(), active)
        }
    }

    func testMissingParserDurationFallsBackToFrozenTrackFrameRate() throws {
        let expectedFrameRate = try XCTUnwrap(MediaRational(num: 30_000, den: 1_001))
        let tracks = try AssemblerTestFixtures.videoTracks(frameRate: expectedFrameRate)
        var accessUnit: CompressedVideoAccessUnit?
        let factory = ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                bytes: AssemblerTestFixtures.h264AccessUnit(), duration: .invalid))
        }
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { if case let .accessUnit(value) = $0 { accessUnit = value } },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks))

        try subject.push(AssemblerTestFixtures.videoPacket())

        XCTAssertEqual(
            CMSampleBufferGetDuration(try XCTUnwrap(accessUnit).sampleBuffer),
            CMTime(value: Int64(expectedFrameRate.den), timescale: expectedFrameRate.num))
    }

    func testHLSAssemblerChargesLengthPrefixedOwnedBlockBeforeCopyAndKeepsItAtSampleAlias() throws {
        let tracks = try AssemblerTestFixtures.videoTracks()
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(
            maximumPayloadBytes: 4_096,
            applicationLedger: ledger
        )
        func makeIndependentAlias() throws -> CMSampleBuffer {
            var accessUnit: CompressedVideoAccessUnit?
            let factory = ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                    bytes: AssemblerTestFixtures.h264AccessUnit()
                ))
            }
            let formatState = AssemblyFormatState(trackSet: tracks)
            let subject = try CompressedVideoAssembler(
                trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) },
                eventSink: { event in
                    if case let .accessUnit(value) = event { accessUnit = value }
                },
                parserFactory: factory,
                formatState: formatState,
                hlsCopyOwnership: ownership
            )
            try subject.push(AssemblerTestFixtures.videoPacket())
            return try XCTUnwrap(accessUnit).sampleBuffer
        }

        var alias: CMSampleBuffer? = try makeIndependentAlias()
        let expectedPayload = CMSampleBufferGetTotalSampleSize(try XCTUnwrap(alias))
        XCTAssertGreaterThan(ledger.chargedBytes, expectedPayload,
                             "复制前必须连同独立 block 的 owner 元数据一起收费")
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "原 AU 释放后，CM sample alias 仍是最后允许持有者")
        alias = nil
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testHLSOwnedParameterSetsBuildH264AndHEVCFormatsWithLegacyFingerprint() throws {
        try assertHLSOwnedParameterSetsMatchLegacy(
            codec: .h264,
            parameterSets: [AssemblerTestFixtures.h264SPS, AssemblerTestFixtures.h264PPS]
        )
        try assertHLSOwnedParameterSetsMatchLegacy(
            codec: .hevc,
            parameterSets: [
                AssemblerTestFixtures.hevcVPS,
                AssemblerTestFixtures.hevcSPS,
                AssemblerTestFixtures.hevcPPS,
            ]
        )
    }

    func testHLSParameterUpdatesReuseUnchangedEntriesAndKeepOldSnapshotAlive() throws {
        var changedSPS = AssemblerTestFixtures.h264SPS
        changedSPS[3] = 0x20
        let frames = [
            AssemblerTestFixtures.h264AccessUnit(),
            AssemblerTestFixtures.h264AccessUnit(sps: changedSPS),
            AssemblerTestFixtures.h264AccessUnit(sps: changedSPS),
        ]
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 4_096, applicationLedger: ledger)
        let tracks = try AssemblerTestFixtures.videoTracks(extradata: Data())
        let state = AssemblyFormatState(trackSet: tracks)
        let factory = ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: frames[index]))
        }
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { _ in },
            parserFactory: factory,
            formatState: state,
            hlsCopyOwnership: ownership
        )

        try subject.push(AssemblerTestFixtures.videoPacket())
        let oldSnapshot = state.snapshot()
        let oldOwner = try XCTUnwrap(oldSnapshot.hlsVideoParameterSetOwner)
        try subject.push(AssemblerTestFixtures.videoPacket())
        let changedOwner = try XCTUnwrap(state.snapshot().hlsVideoParameterSetOwner)
        XCTAssertFalse(oldOwner.entries[0] === changedOwner.entries[0])
        XCTAssertTrue(oldOwner.entries[1] === changedOwner.entries[1])
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "旧 snapshot 仍持有被替换参数集的 owner lease")

        try subject.push(AssemblerTestFixtures.videoPacket())
        let repeatedOwner = try XCTUnwrap(state.snapshot().hlsVideoParameterSetOwner)
        XCTAssertTrue(changedOwner.entries[0] === repeatedOwner.entries[0])
        XCTAssertTrue(changedOwner.entries[1] === repeatedOwner.entries[1])
    }

#if DEBUG
    func testSmallParameterDomainAdmitsCurrentAndCandidateWithoutSelfWaiting() throws {
        let ownership = HLSVideoCopyOwnership(
            maximumPayloadBytes: 64,
            parameterSetSnapshotMaximumCount: 2,
            parameterSetSnapshotMaximumBytes: 16,
            applicationLedger: HLSDeliveryApplicationChargeLedger()
        )
        let current = try [Data([0x67, 1]), Data([0x68, 2])].map(ownership.makeParameterSetEntry)
        let candidate = try [Data([0x67, 3]), Data([0x68, 4])].map(ownership.makeParameterSetEntry)
        XCTAssertEqual(current.count, 2)
        XCTAssertEqual(candidate.count, 2,
                       "合法 current 与 candidate 的重叠必须在有限 aggregate 域内一次通过")
        XCTAssertEqual(ownership.parameterSetAdmissionWaitingCount, 0)
    }
#endif

#if DEBUG
    func testSmallParameterDomainWaitsForExternalOldSnapshotThenProgresses() throws {
        let ownership = HLSVideoCopyOwnership(
            maximumPayloadBytes: 64,
            parameterSetSnapshotMaximumCount: 2,
            parameterSetSnapshotMaximumBytes: 16,
            applicationLedger: HLSDeliveryApplicationChargeLedger()
        )
        var current: HLSVideoParameterSetRetention? = try ownership.makeParameterSetOwner(
            entries: try [Data([0x67, 1]), Data([0x68, 2])].map(ownership.makeParameterSetEntry))
        var externalOldSnapshot = current
        current = try ownership.makeParameterSetOwner(
            entries: try [Data([0x67, 3]), Data([0x68, 4])].map(ownership.makeParameterSetEntry))
        let completion = DispatchSemaphore(value: 0)
        let result = ParameterSetEntryResult()
        DispatchQueue.global().async {
            do { result.record(try ownership.makeParameterSetEntry(Data([0x67, 5]))) }
            catch { result.record(error) }
            completion.signal()
        }
        XCTAssertTrue(ownership.waitUntilParameterSetAdmissionWaits(1),
                      "满 aggregate 时只能等待外部旧 snapshot，不能丢弃其 lease")
        withExtendedLifetime(externalOldSnapshot) {}
        externalOldSnapshot = nil
        XCTAssertEqual(completion.wait(timeout: .now() + 2), .success)
        XCTAssertNil(result.error)
        XCTAssertNotNil(result.entry)
        withExtendedLifetime(current) {}
        current = nil
    }
#endif

    func testGenerationRebindDropsLateParserCallbackAndRebuildsAtNextPush() throws {
        let factory = ScriptedFFmpegParserFactory()
        let tracks = try AssemblerTestFixtures.videoTracks()
        let binding = AssemblyEpochBinding(epochID: AssemblyEpochID(
            timelineEpoch: TimelineEpochID(rawValue: 1),
            instanceToken: 1
        ))
        var events: [VideoAssemblerEvent] = []
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { events.append($0) },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks),
            binding: binding
        )
        let oldHandle = try XCTUnwrap(factory.handles.first)

        _ = binding.rebind()
        try oldHandle.emit(AssemblerTestFixtures.parsedVideoFrame(
            bytes: AssemblerTestFixtures.h264AccessUnit()
        ))
        XCTAssertTrue(events.isEmpty)

        try subject.push(AssemblerTestFixtures.videoPacket())
        XCTAssertEqual(oldHandle.destroyCount, 1)
        XCTAssertEqual(factory.handles.count, 2)
        try XCTUnwrap(factory.handles.last).emit(AssemblerTestFixtures.parsedVideoFrame(
            bytes: AssemblerTestFixtures.h264AccessUnit()
        ))
        XCTAssertEqual(events.compactMap(\.accessUnit).count, 1)
    }

    func testCanInitializeAndDrainWithoutFrames() throws {
        let timeBase = try XCTUnwrap(MediaRational(num: 1, den: 90_000))
        let tracks = DemuxTrackSet(
            selectedProgramID: 1,
            video: VideoTrackDescriptor(
                streamIndex: 0,
                codec: .h264,
                timeBase: timeBase,
                width: 1_920,
                height: 1_080,
                videoDelay: 0,
                extradata: Data()
            ),
            audio: nil
        )
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { _ in },
            formatState: AssemblyFormatState(trackSet: tracks)
        )

        try subject.drain()
    }

    func testDropsParsedFramesUntilRequiredParameterSetsArrive() throws {
        let earlyFrame = AssemblerTestFixtures.h264AccessUnit(
            sps: nil,
            pps: nil,
            nal: Data([0x41, 0x9A, 0x22])
        )
        let decodableFrame = AssemblerTestFixtures.h264AccessUnit()
        let factory = ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                bytes: index == 0 ? earlyFrame : decodableFrame,
                pts: Int64(90_000 + index * 3_600),
                dts: Int64(86_400 + index * 3_600),
                keyFrame: index != 0
            ))
        }
        let tracks = try AssemblerTestFixtures.videoTracks(extradata: Data())
        var events: [VideoAssemblerEvent] = []
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { events.append($0) },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks)
        )

        XCTAssertNoThrow(try subject.push(AssemblerTestFixtures.videoPacket()))
        XCTAssertTrue(events.isEmpty)
        try subject.push(AssemblerTestFixtures.videoPacket())

        XCTAssertEqual(events.compactMap(\.formatFingerprint).count, 1)
        XCTAssertEqual(events.compactMap(\.accessUnit).count, 1)
        XCTAssertTrue(events.compactMap(\.accessUnit)[0].isRandomAccess)
    }

    func testInjectedFramingBuildsThreeCopiedReadyAccessUnitsWithExactMetadata() throws {
        let firstAU = AssemblerTestFixtures.h264AccessUnit()
        let secondAU = AssemblerTestFixtures.h264AccessUnit(
            sps: nil,
            pps: nil,
            nal: Data([0x41, 0x9A, 0x22])
        )
        let thirdAU = AssemblerTestFixtures.h264AccessUnit(
            sps: nil,
            pps: nil,
            nal: Data([0x41, 0x9B, 0x23])
        )
        let factory = ScriptedFFmpegParserFactory { handle, pushIndex, _, _, _, _ in
            switch pushIndex {
            case 0:
                break
            case 1:
                var callbackStorage = firstAU
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: callbackStorage))
                callbackStorage.resetBytes(in: callbackStorage.indices)
            default:
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                    bytes: secondAU,
                    pts: 93_000,
                    dts: 90_000,
                    keyFrame: false,
                    fieldOrder: 1,
                    pictureStructure: 1,
                    topFieldFirst: nil,
                    interlaced: false
                ))
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                    bytes: thirdAU,
                    pts: 96_000,
                    dts: 93_000,
                    keyFrame: false
                ))
            }
        }
        var events: [VideoAssemblerEvent] = []
        let tracks = try AssemblerTestFixtures.videoTracks()
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 4) },
            eventSink: { events.append($0) },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks)
        )

        try subject.push(AssemblerTestFixtures.videoPacket(data: Data([0, 0, 0, 1, 0x65])))
        XCTAssertTrue(events.isEmpty)
        try subject.push(AssemblerTestFixtures.videoPacket(data: Data([0x88, 0x84])))
        try subject.push(AssemblerTestFixtures.videoPacket(data: Data([9, 9, 9])))

        XCTAssertEqual(events.count, 4)
        guard events.count == 4 else { return }
        guard case .format = events[0] else { return XCTFail("format must be first") }
        let accessUnits = events.compactMap(\.accessUnit)
        XCTAssertEqual(accessUnits.map(\.id), [1, 2, 3])
        guard accessUnits.count == 3 else { return }
        XCTAssertTrue(accessUnits.allSatisfy { CMSampleBufferDataIsReady($0.sampleBuffer) })
        XCTAssertEqual(try accessUnits.map { try copiedSampleData($0.sampleBuffer) }, [
            try AnnexBScanner.scan(firstAU, codec: .h264).lengthPrefixedData,
            try AnnexBScanner.scan(secondAU, codec: .h264).lengthPrefixedData,
            try AnnexBScanner.scan(thirdAU, codec: .h264).lengthPrefixedData,
        ])
        XCTAssertEqual(accessUnits.map(\.generation), Array(repeating: MediaGeneration(rawValue: 4), count: 3))
        XCTAssertEqual(accessUnits.map(\.isRandomAccess), [true, false, false])
        XCTAssertEqual(accessUnits[0].parserMetadata, VideoParserMetadata(
            fieldOrder: .tt,
            pictureStructure: .frame,
            isInterlaced: true,
            repeatFirstField: false,
            topFieldFirst: true,
            sourcePTS90k: 90_000
        ))
        XCTAssertEqual(accessUnits[1].parserMetadata.fieldOrder, .progressive)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(accessUnits[0].sampleBuffer), CMTime(value: 1, timescale: 1))
        XCTAssertEqual(CMSampleBufferGetDecodeTimeStamp(accessUnits[0].sampleBuffer), CMTime(value: 29, timescale: 30))
        XCTAssertFalse(CMSampleBufferGetDuration(accessUnits[0].sampleBuffer).isValid)
        XCTAssertFalse(try notSyncAttachment(accessUnits[0].sampleBuffer))
        XCTAssertTrue(try notSyncAttachment(accessUnits[1].sampleBuffer))
    }

    func testDTSGlitchDoesNotOverwriteBFramePresentationTimestampsIntoDecodeOrder() throws {
        let generation = MediaGeneration(rawValue: 1)
        let duration = CMTime(value: 3_600, timescale: 90_000)
        let tracks = DemuxTrackSet(selectedProgramID: 1, video: VideoTrackDescriptor(
            streamIndex: 0, codec: .h264,
            timeBase: try XCTUnwrap(MediaRational(num: 1, den: 90_000)),
            width: 64, height: 36, videoDelay: 2, extradata: Data(),
            frameRate: MediaRational(num: 25, den: 1)), audio: nil)
        // Decode order: I0, glitched P4 (DTS jumped forward during network hiccup), B2, B1, B3, P8.
        let scripted: [(pts: Int64, dts: Int64, key: Bool)] = [
            (90_000, 82_800, true),
            (104_400, 120_000, false),
            (97_200, 90_000, false),
            (93_600, 93_600, false),
            (100_800, 97_200, false),
            (118_800, 100_800, false),
        ]
        var units: [CompressedVideoAccessUnit] = []
        let assembler = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { generation },
            eventSink: { if case let .accessUnit(unit) = $0 { units.append(unit) } },
            parserFactory: ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
                let item = scripted[index]
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                    bytes: AssemblerTestFixtures.h264AccessUnit(),
                    pts: item.pts,
                    dts: item.dts,
                    duration: duration,
                    keyFrame: item.key,
                    fieldOrder: 1,
                    topFieldFirst: nil,
                    interlaced: false
                ))
            },
            formatState: AssemblyFormatState(trackSet: tracks)
        )
        for item in scripted {
            try assembler.push(AssemblerTestFixtures.videoPacket(
                pts: CMTime(value: item.pts, timescale: 90_000),
                dts: CMTime(value: item.dts, timescale: 90_000),
                duration: duration
            ))
        }
        try assembler.drain()

        XCTAssertEqual(units.map(\.parserMetadata.sourcePTS90k), scripted.map { UInt64($0.pts) },
            "Live playback must never overwrite B-frame sourcePTS90k with synthetically bumped DTS")
        XCTAssertEqual(
            units.map { CMSampleBufferGetPresentationTimeStamp($0.sampleBuffer) },
            scripted.map { CMTime(value: $0.pts, timescale: 90_000) },
            "Live playback must preserve true presentation timestamps on sample buffers"
        )
        // Reordering through PresentationTimestampNormalizer with videoDelay-derived depth must produce monotonic order.
        let pixelBuffer = try VideoTestFactories.nv12()
        var normalizer = PresentationTimestampNormalizer(generation: generation)
        normalizer.configureMaximumReorderDepth(4)
        let decoded = units.map { unit in
            DecodedVideoFrame(
                accessUnitID: unit.id,
                pixelBuffer: pixelBuffer,
                presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(unit.sampleBuffer),
                duration: duration,
                generation: generation,
                parserMetadata: unit.parserMetadata,
                formatMetadata: VideoTestFactories.metadata()
            )
        }
        let normalized = decoded.flatMap { normalizer.push($0, discontinuity: false) } + normalizer.drain()
        XCTAssertEqual(
            normalized.map { $0.presentationTimeStamp.value },
            [90_000, 93_600, 97_200, 100_800, 104_400, 118_800]
        )
    }

    func testChangedSPSCommitsFormatBeforeGenerationProviderAndSuppressesIdenticalSets() throws {
        var changedSPS = AssemblerTestFixtures.h264SPS
        changedSPS[3] = 0x20
        let frames = [
            AssemblerTestFixtures.h264AccessUnit(),
            AssemblerTestFixtures.h264AccessUnit(),
            AssemblerTestFixtures.h264AccessUnit(sps: changedSPS),
        ]
        let factory = ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                bytes: frames[index],
                pts: Int64(90_000 + index * 3_000),
                dts: Int64(87_000 + index * 3_000)
            ))
        }
        var generation = MediaGeneration(rawValue: 0)
        var timeline: [String] = []
        var events: [VideoAssemblerEvent] = []
        let tracks = try AssemblerTestFixtures.videoTracks()
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: {
                timeline.append("generation-\(generation.rawValue)")
                return generation
            },
            eventSink: { event in
                events.append(event)
                if case .format = event {
                    generation = MediaGeneration(rawValue: generation.rawValue + 1)
                    timeline.append("format-\(generation.rawValue)")
                }
            },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks)
        )

        for _ in frames {
            try subject.push(AssemblerTestFixtures.videoPacket())
        }

        let fingerprints = events.compactMap(\.formatFingerprint)
        XCTAssertEqual(fingerprints.count, 2)
        guard fingerprints.count == 2 else { return }
        XCTAssertNotEqual(fingerprints[0], fingerprints[1])
        XCTAssertEqual(events.compactMap(\.accessUnit).map(\.generation), [
            MediaGeneration(rawValue: 1),
            MediaGeneration(rawValue: 1),
            MediaGeneration(rawValue: 2),
        ])
        XCTAssertEqual(timeline, [
            "format-1", "generation-1", "generation-1", "format-2", "generation-2",
        ])
    }

    func testExactDuplicateParameterSetsDoNotReemitFormatOrAdvanceGeneration() throws {
        let firstFrame = AssemblerTestFixtures.h264AccessUnit()
        var duplicateFrame = AssemblerTestFixtures.annexBParameterSets([
            AssemblerTestFixtures.h264SPS,
            AssemblerTestFixtures.h264SPS,
            AssemblerTestFixtures.h264PPS,
        ])
        duplicateFrame.append(contentsOf: [0, 0, 0, 1, 0x41, 0x9A, 0x22])
        let frames = [firstFrame, duplicateFrame]
        let factory = ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                bytes: frames[index],
                pts: Int64(90_000 + index * 3_000),
                dts: Int64(87_000 + index * 3_000),
                keyFrame: index == 0
            ))
        }
        var generation = MediaGeneration(rawValue: 0)
        var timeline: [String] = []
        var events: [VideoAssemblerEvent] = []
        let tracks = try AssemblerTestFixtures.videoTracks()
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: {
                timeline.append("generation-\(generation.rawValue)")
                return generation
            },
            eventSink: { event in
                events.append(event)
                if case .format = event {
                    generation = MediaGeneration(rawValue: generation.rawValue + 1)
                    timeline.append("format-\(generation.rawValue)")
                }
            },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks)
        )

        try subject.push(AssemblerTestFixtures.videoPacket())
        try subject.push(AssemblerTestFixtures.videoPacket())

        XCTAssertEqual(events.compactMap(\.formatFingerprint).count, 1)
        let accessUnits = events.compactMap(\.accessUnit)
        XCTAssertEqual(accessUnits.map(\.generation), [
            MediaGeneration(rawValue: 1),
            MediaGeneration(rawValue: 1),
        ])
        XCTAssertTrue(accessUnits.allSatisfy { CMSampleBufferDataIsReady($0.sampleBuffer) })
        XCTAssertEqual(timeline, ["format-1", "generation-1", "generation-1"])
    }

    func testSharedAVFingerprintsRemainCompleteAfterVideoThenAudioReset() throws {
        try assertSharedAVFingerprintsRemainComplete(resetVideoFirst: true)
    }

    func testSharedAVFingerprintsRemainCompleteAfterAudioThenVideoReset() throws {
        try assertSharedAVFingerprintsRemainComplete(resetVideoFirst: false)
    }

    func testMalformedRuntimeVideoWaitsForSyntaxRandomAccessAndContinuesForLegacyAndHLS() throws {
        for codec in [VideoCodec.h264, .hevc] {
            for owned in [false, true] {
                let key = codec == .h264 ? AssemblerTestFixtures.h264AccessUnit()
                    : AssemblerTestFixtures.hevcAccessUnit()
                let dependent = codec == .h264 ? Data([0, 0, 1, 0x41, 0x80])
                    : Data([0, 0, 1, 0x02, 0x01, 0x80])
                let frames = [key, Data([0, 0, 1]), dependent, key, dependent]
                let factory = ScriptedFFmpegParserFactory { handle, index, _, _, _, _ in
                    try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                        bytes: frames[index], pts: Int64(index) * 3_600, dts: Int64(index) * 3_600,
                        duration: CMTime(value: 1, timescale: 25),
                        // 坏帧后的依赖帧被容器误标为 key；恢复关键帧反而没有 key 标记。
                        keyFrame: index == 2 || index == 0))
                }
                let tracks = try AssemblerTestFixtures.videoTracks(codec: codec)
                var units: [CompressedVideoAccessUnit] = []
                let assembler = try CompressedVideoAssembler(trackSet: tracks,
                    generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: {
                        if case .accessUnit(let unit) = $0 { units.append(unit) }
                    }, parserFactory: factory, formatState: AssemblyFormatState(trackSet: tracks),
                    hlsCopyOwnership: owned ? HLSVideoCopyOwnership(maximumPayloadBytes: 4_096,
                        applicationLedger: HLSDeliveryApplicationChargeLedger()) : nil)
                for _ in frames { XCTAssertNoThrow(try assembler.push(AssemblerTestFixtures.videoPacket(codec: codec))) }
                XCTAssertEqual(units.map(\.id), [1, 2, 3])
                XCTAssertEqual(units.map { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0.sampleBuffer)) }, [0, 0.12, 0.16])
                XCTAssertTrue(try XCTUnwrap(units.dropFirst().first).isRandomAccess)
                XCTAssertEqual(factory.handles.count, 1, "扫描坏帧无需重建健康解析器")
            }
        }
    }

    func testHEVCRecoveryWaitsPastCRAAndLeadingPicturesForIDR() throws {
        for owned in [false, true] {
            let tracks = try AssemblerTestFixtures.videoTracks(codec: .hevc)
            let factory = ScriptedFFmpegParserFactory()
            var units: [CompressedVideoAccessUnit] = []
            let assembler = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: {
                    if case .accessUnit(let unit) = $0 { units.append(unit) }
                }, parserFactory: factory, formatState: AssemblyFormatState(trackSet: tracks),
                hlsCopyOwnership: owned ? HLSVideoCopyOwnership(maximumPayloadBytes: 65_536,
                    applicationLedger: HLSDeliveryApplicationChargeLedger()) : nil)
            let handle = try XCTUnwrap(factory.handles.first)
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1])))
            // CRA、RASL_N、RASL_R、TRAIL_R 都不能证明旧参考图已被清空。
            for type: UInt8 in [21, 8, 9, 1] {
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes:
                    AssemblerTestFixtures.hevcAccessUnit(nal: Data([type << 1, 1, 0x80])), keyFrame: true))
            }
            XCTAssertTrue(units.isEmpty)
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes:
                AssemblerTestFixtures.hevcAccessUnit(), keyFrame: false))
            XCTAssertEqual(units.count, 1)
            XCTAssertTrue(try XCTUnwrap(units.first).isRandomAccess)
            withExtendedLifetime(assembler) {}
        }
    }

    func testMalformedVideoRecoveryIsBoundedAndRearmedByAValidKeyFrame() throws {
        let tracks = try AssemblerTestFixtures.videoTracks()
        let factory = ScriptedFFmpegParserFactory()
        let assembler = try CompressedVideoAssembler(trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: { _ in },
            parserFactory: factory, formatState: AssemblyFormatState(trackSet: tracks))
        let handle = try XCTUnwrap(factory.handles.first)
        let bad = AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1]))
        for _ in 0..<8 { XCTAssertNoThrow(try handle.emit(bad)) }
        XCTAssertNoThrow(try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: AssemblerTestFixtures.h264AccessUnit())))
        for _ in 0..<8 { XCTAssertNoThrow(try handle.emit(bad)) }
        XCTAssertThrowsError(try handle.emit(bad)) { error in
            XCTAssertEqual(error as? PlaybackCoreError, .videoDecode(-1_448_143_366))
        }
        withExtendedLifetime(assembler) {}
    }

    func testMalformedVideoCannotWaitForeverForAKeyFrame() throws {
        let tracks = try AssemblerTestFixtures.videoTracks()
        let factory = ScriptedFFmpegParserFactory()
        var units: [CompressedVideoAccessUnit] = []
        let assembler = try CompressedVideoAssembler(trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: {
                if case .accessUnit(let unit) = $0 { units.append(unit) }
            }, parserFactory: factory, formatState: AssemblyFormatState(trackSet: tracks))
        let handle = try XCTUnwrap(factory.handles.first)
        XCTAssertNoThrow(try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1]))))
        let dependent = AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1, 0x41, 0x80]))
        for _ in 0..<249 { XCTAssertNoThrow(try handle.emit(dependent)) }
        XCTAssertThrowsError(try handle.emit(dependent)) { error in
            XCTAssertEqual(error as? PlaybackCoreError, .videoDecode(-1_448_143_366))
        }
        XCTAssertTrue(units.isEmpty)
        withExtendedLifetime(assembler) {}
    }

    func testVideoRecoveryStateDoesNotCrossAnAssemblyRebind() throws {
        let tracks = try AssemblerTestFixtures.videoTracks(extradata:
            AssemblerTestFixtures.annexBParameterSets([AssemblerTestFixtures.h264SPS, AssemblerTestFixtures.h264PPS]))
        let binding = AssemblyEpochBinding(epochID: AssemblyEpochID(
            timelineEpoch: TimelineEpochID(rawValue: 1), instanceToken: 1))
        let factory = ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1, 0x41, 0x80]), keyFrame: false))
        }
        var units: [CompressedVideoAccessUnit] = []
        let assembler = try CompressedVideoAssembler(trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: {
                if case .accessUnit(let unit) = $0 { units.append(unit) }
            }, parserFactory: factory, formatState: AssemblyFormatState(trackSet: tracks), binding: binding)
        let old = try XCTUnwrap(factory.handles.first)
        XCTAssertNoThrow(try old.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1]))))
        _ = binding.rebind()
        try assembler.push(AssemblerTestFixtures.videoPacket())
        XCTAssertEqual(units.count, 1)
        XCTAssertEqual(old.destroyCount, 1)
    }

    func testVideoRecoveryRetainsParameterSetsWhileWaitingForRandomAccess() throws {
        let replacementPPS = Data([0x68, 0xEE, 0x06, 0xE2])
        let tracks = try AssemblerTestFixtures.videoTracks(extradata:
            AssemblerTestFixtures.annexBParameterSets([AssemblerTestFixtures.h264SPS, AssemblerTestFixtures.h264PPS]))
        let state = AssemblyFormatState(trackSet: tracks)
        let factory = ScriptedFFmpegParserFactory()
        var units: [CompressedVideoAccessUnit] = []
        let assembler = try CompressedVideoAssembler(trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: {
                if case .accessUnit(let unit) = $0 { units.append(unit) }
            }, parserFactory: factory, formatState: state)
        let handle = try XCTUnwrap(factory.handles.first)
        XCTAssertNoThrow(try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1]))))
        try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: AssemblerTestFixtures.annexBParameterSets([replacementPPS])))
        XCTAssertTrue(units.isEmpty, "等待关键帧时只更新有效格式参数")
        XCTAssertEqual(state.snapshot().videoParameterSets, [AssemblerTestFixtures.h264SPS, replacementPPS])
        try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1, 0x65, 0x80])))
        XCTAssertEqual(units.count, 1)
        withExtendedLifetime(assembler) {}
    }

    func testUnrecoveredVideoAtEOFReportsRecoveryFailureInsteadOfSilentlyFinishing() throws {
        let tracks = try AssemblerTestFixtures.videoTracks()
        let factory = ScriptedFFmpegParserFactory()
        let assembler = try CompressedVideoAssembler(trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: { _ in },
            parserFactory: factory, formatState: AssemblyFormatState(trackSet: tracks))
        XCTAssertNoThrow(try XCTUnwrap(factory.handles.first).emit(
            AssemblerTestFixtures.parsedVideoFrame(bytes: Data([0, 0, 1]))))
        XCTAssertThrowsError(try assembler.drain()) { error in
            XCTAssertEqual(error as? PlaybackCoreError, .videoDecode(-1_448_143_366))
        }
    }

    func testVideoRecoveryDoesNotHideInvalidInitialExtradataOrHLSOwnershipFailures() throws {
        let badTracks = try AssemblerTestFixtures.videoTracks(extradata: Data([0, 0, 1]))
        XCTAssertThrowsError(try CompressedVideoAssembler(trackSet: badTracks,
            generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: { _ in },
            parserFactory: ScriptedFFmpegParserFactory(), formatState: AssemblyFormatState(trackSet: badTracks))) { error in
            XCTAssertEqual(error as? PlaybackCoreError, .videoDecode(AnnexBScanner.invalidDataErrorCode))
        }
        let ledger = HLSDeliveryApplicationChargeLedger()
        do {
            let tracks = try AssemblerTestFixtures.videoTracks()
            let factory = ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: AssemblerTestFixtures.h264AccessUnit()))
            }
            let assembler = try CompressedVideoAssembler(trackSet: tracks,
                generationProvider: { MediaGeneration(rawValue: 1) }, eventSink: { _ in },
                parserFactory: factory, formatState: AssemblyFormatState(trackSet: tracks),
                hlsCopyOwnership: HLSVideoCopyOwnership(maximumPayloadBytes: 1, applicationLedger: ledger))
            XCTAssertThrowsError(try assembler.push(AssemblerTestFixtures.videoPacket())) { error in
                XCTAssertEqual(error as? PlaybackCoreError, .videoDecode(SampleBufferBuilder.invalidDataErrorCode))
            }
        }
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    private func assertSharedAVFingerprintsRemainComplete(resetVideoFirst: Bool) throws {
        let initialASC = Data([0x11, 0x90])
        let initialAudio = try XCTUnwrap(AssemblerTestFixtures.audioTracks(
            extradata: initialASC
        ).audio)
        let initialParameterSets = [
            AssemblerTestFixtures.h264SPS,
            AssemblerTestFixtures.h264PPS,
        ]
        let initialTracks = try AssemblerTestFixtures.videoTracks(
            audio: initialAudio,
            extradata: AssemblerTestFixtures.annexBParameterSets(initialParameterSets)
        )
        let formatState = AssemblyFormatState(trackSet: initialTracks)
        let videoFactory = ScriptedFFmpegParserFactory { handle, _, _, _, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                bytes: AssemblerTestFixtures.h264AccessUnit(sps: nil, pps: nil)
            ))
        }
        var videoEvents: [VideoAssemblerEvent] = []
        var audioEvents: [AudioAssemblerEvent] = []
        let video = try CompressedVideoAssembler(
            trackSet: initialTracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { videoEvents.append($0) },
            parserFactory: videoFactory,
            formatState: formatState
        )
        let audio = try CompressedAudioAssembler(
            trackSet: initialTracks,
            generationProvider: { MediaGeneration(rawValue: 1) },
            eventSink: { audioEvents.append($0) },
            formatState: formatState
        )

        try video.push(AssemblerTestFixtures.videoPacket())
        try audio.push(AssemblerTestFixtures.audioPacket(
            data: Data([0x21, 0x10]),
            codec: .aac
        ))

        let initialExpected = try MediaFormatFingerprint(
            trackSet: initialTracks,
            videoParameterSets: initialParameterSets,
            audioSystemFormat: audioSystemFingerprintComponent(
                descriptor: initialAudio,
                magicCookie: try AudioSpecificConfig.parse(initialASC).coreAudioMagicCookie
            )
        )
        XCTAssertEqual(videoEvents.compactMap(\.formatFingerprint).last, initialExpected)
        XCTAssertEqual(audioEvents.compactMap(\.formatFingerprint).last, initialExpected)

        var changedSPS = AssemblerTestFixtures.h264SPS
        changedSPS[3] = 0x20
        let resetASC = Data([0x12, 0x10])
        let resetAudio = try XCTUnwrap(AssemblerTestFixtures.audioTracks(
            streamIndex: 3,
            sampleRate: 44_100,
            extradata: resetASC
        ).audio)
        let resetParameterSets = [changedSPS, AssemblerTestFixtures.h264PPS]
        let resetTracks = try AssemblerTestFixtures.videoTracks(
            streamIndex: 2,
            audio: resetAudio,
            extradata: AssemblerTestFixtures.annexBParameterSets(resetParameterSets)
        )
        let resetState = AssemblyFormatState(trackSet: resetTracks)
        let resetVideo: CompressedVideoAssembler
        let resetAudioAssembler: CompressedAudioAssembler
        if resetVideoFirst {
            resetVideo = try CompressedVideoAssembler(
                trackSet: resetTracks,
                generationProvider: { MediaGeneration(rawValue: 2) },
                eventSink: { videoEvents.append($0) },
                parserFactory: videoFactory,
                formatState: resetState
            )
            resetAudioAssembler = try CompressedAudioAssembler(
                trackSet: resetTracks,
                generationProvider: { MediaGeneration(rawValue: 2) },
                eventSink: { audioEvents.append($0) },
                formatState: resetState
            )
        } else {
            resetAudioAssembler = try CompressedAudioAssembler(
                trackSet: resetTracks,
                generationProvider: { MediaGeneration(rawValue: 2) },
                eventSink: { audioEvents.append($0) },
                formatState: resetState
            )
            resetVideo = try CompressedVideoAssembler(
                trackSet: resetTracks,
                generationProvider: { MediaGeneration(rawValue: 2) },
                eventSink: { videoEvents.append($0) },
                parserFactory: videoFactory,
                formatState: resetState
            )
        }

        try resetVideo.push(AssemblerTestFixtures.videoPacket(streamIndex: 2))
        try resetAudioAssembler.push(AssemblerTestFixtures.audioPacket(
            data: Data([0x22, 0x11]),
            streamIndex: 3,
            codec: .aac,
            pts: CMTime(value: 180_000, timescale: 90_000)
        ))

        let resetExpected = try MediaFormatFingerprint(
            trackSet: resetTracks,
            videoParameterSets: resetParameterSets,
            audioSystemFormat: audioSystemFingerprintComponent(
                descriptor: resetAudio,
                magicCookie: try AudioSpecificConfig.parse(resetASC).coreAudioMagicCookie
            )
        )
        XCTAssertEqual(videoEvents.compactMap(\.formatFingerprint).last, resetExpected)
        XCTAssertEqual(audioEvents.compactMap(\.formatFingerprint).last, resetExpected)
        XCTAssertEqual(
            videoEvents.compactMap(\.formatFingerprint).last,
            audioEvents.compactMap(\.formatFingerprint).last
        )
    }

    private func assertHLSOwnedParameterSetsMatchLegacy(
        codec: VideoCodec,
        parameterSets: [Data]
    ) throws {
        let tracks = try AssemblerTestFixtures.videoTracks(codec: codec)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let ownership = HLSVideoCopyOwnership(maximumPayloadBytes: 16_384, applicationLedger: ledger)
        let entries = try parameterSets.map(ownership.makeParameterSetEntry)
        let owner = try ownership.makeParameterSetOwner(entries: entries)
        let legacyFormat = try VideoFormatDescriptionBuilder.make(codec: codec, parameterSets: parameterSets)
        let ownedFormat = try VideoFormatDescriptionBuilder.make(codec: codec, parameterSetOwner: owner)
        XCTAssertTrue(CMFormatDescriptionEqual(legacyFormat, otherFormatDescription: ownedFormat))

        let state = AssemblyFormatState(trackSet: tracks)
        state.commitHLSVideoParameterSets(owner)
        XCTAssertEqual(
            try state.fingerprint(),
            try MediaFormatFingerprint(
                trackSet: tracks,
                videoParameterSets: parameterSets,
                audioSystemFormat: nil
            )
        )
    }

    private func audioSystemFingerprintComponent(
        descriptor: AudioTrackDescriptor,
        magicCookie: Data
    ) -> AudioSystemFormatFingerprintComponent {
        let layout: CoreAudioLayoutSpec
        if let nativeMask = descriptor.channelLayout.nativeMask {
            layout = .bitmap(AudioChannelBitmap(rawValue: UInt32(nativeMask)))
        } else {
            layout = .discrete(UInt32(descriptor.channelLayout.channelCount))
        }
        return AudioSystemFormatFingerprintComponent(
            profileID: .aacLC,
            formatID: kAudioFormatMPEG4AAC,
            sampleRate: descriptor.sampleRate,
            channelCount: descriptor.channelLayout.channelCount,
            framesPerPacket: 1_024,
            layout: layout,
            magicCookie: magicCookie
        )
    }
}

private extension AudioAssemblerEvent {
    var formatFingerprint: MediaFormatFingerprint? {
        guard case let .format(configuration) = self else { return nil }
        return configuration.fingerprint
    }
}
