// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Dispatch
import Foundation
import XCTest
@testable import VPlayerPlayback

final class FFmpegDemuxerTrackMetadataTests: XCTestCase, FFmpegDemuxerTestSupport {
    func testUnknownExplicitRoleIsCopiedAsUnclassifiableRatherThanAbsent() throws {
        for scenario in [VPFF_TRACK_EXTRAS_DEBUG_UNKNOWN_ROLE_TOKEN,
                         VPFF_TRACK_EXTRAS_DEBUG_UNKNOWN_ROLE_COMMENT,
                         VPFF_TRACK_EXTRAS_DEBUG_UNKNOWN_ROLE_DUB] {
            let bridge = ProductionExtrasDemuxBridge(scenario: scenario)
            let demuxer = FFmpegDemuxer(bridge: bridge)
            let received = expectation(description: "tracks \(scenario.rawValue)")
            let tracks = DemuxLockedValue<DemuxTrackSet?>(nil)
            try demuxer.start(url: URL(string: "https://example.invalid/source.ts")!) { event in
                if case let .tracks(value) = event {
                    tracks.set(value)
                    received.fulfill()
                }
            }
            wait(for: [received], timeout: 1)
            XCTAssertEqual(tracks.value?.audio?.metadata.roleEvidence, .unclassifiable)
            XCTAssertNil(tracks.value?.audio?.metadata.role)
        }
    }

    func testPrimaryReceiptIsRebuiltOrRejectedByProductionRefresh() {
        var competing = VPFFPrimaryRefreshDebugResult()
        XCTAssertEqual(vp_ffmpeg_demuxer_debug_refresh_audio_primary(
            VPFF_PRIMARY_REFRESH_DEBUG_COMPETING_AUDIO, &competing), 0)
        XCTAssertEqual(competing.initial_audio_count, 1)
        XCTAssertEqual(competing.refreshed_audio_count, 2)
        XCTAssertEqual(competing.refreshed_basis, VPFF_AUDIO_PRIMARY_NONE)
        XCTAssertEqual(competing.discontinuity_count, 1)

        var defaults = VPFFPrimaryRefreshDebugResult()
        XCTAssertEqual(vp_ffmpeg_demuxer_debug_refresh_audio_primary(
            VPFF_PRIMARY_REFRESH_DEBUG_DEFAULT_DRIFT, &defaults), 0)
        XCTAssertEqual(defaults.initial_basis, VPFF_AUDIO_PRIMARY_UNIQUE_DEFAULT)
        XCTAssertEqual(defaults.refreshed_basis, VPFF_AUDIO_PRIMARY_NONE)
        XCTAssertEqual(defaults.discontinuity_count, 1)

        var role = VPFFPrimaryRefreshDebugResult()
        XCTAssertEqual(vp_ffmpeg_demuxer_debug_refresh_audio_primary(
            VPFF_PRIMARY_REFRESH_DEBUG_ROLE_DRIFT, &role), 0)
        XCTAssertEqual(role.initial_basis, VPFF_AUDIO_PRIMARY_UNIQUE_DEFAULT)
        XCTAssertEqual(role.refreshed_basis, VPFF_AUDIO_PRIMARY_NONE)
        XCTAssertEqual(role.discontinuity_count, 1)

        var removed = VPFFPrimaryRefreshDebugResult()
        XCTAssertLessThan(vp_ffmpeg_demuxer_debug_refresh_audio_primary(
            VPFF_PRIMARY_REFRESH_DEBUG_SELECTED_REMOVED, &removed), 0)
    }

    func testRawBorrowedTrackAndPacketBytesAreCopiedBeforeCallbackReturns() throws {
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(
                programID: 42,
                video: .h264(fieldOrder: 2, extradata: Data([1, 2, 3])),
                audio: .aac(extradata: Data([0x12, 0x10])),
                mutateBorrowedBytesAfterCallback: true
            )
            handle.emitPacket(
                .init(
                    streamIndex: 7,
                    codec: VPFF_CODEC_H264,
                    data: Data([0, 0, 1, 9, 0xF0]),
                    pts: 90_000,
                    dts: 87_000,
                    duration: 3_003,
                    isKey: true,
                    isCorrupt: true
                ),
                mutateBorrowedBytesAfterCallback: true
            )
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge)

        try subject.start(url: try httpURL(), sink: recorder.record)
        let events = recorder.waitForTerminal()

        guard case let .tracks(tracks) = events.first else {
            return XCTFail("tracks must be first")
        }
        XCTAssertEqual(tracks.selectedProgramID, 42)
        XCTAssertEqual(tracks.video?.extradata, Data([1, 2, 3]))
        XCTAssertEqual(tracks.video?.fieldOrder, .tt)
        XCTAssertEqual(tracks.audio?.extradata, Data([0x12, 0x10]))
        guard case let .packet(packet) = events.dropFirst().first else {
            return XCTFail("packet must follow tracks")
        }
        XCTAssertEqual(packet.data, Data([0, 0, 1, 9, 0xF0]))
        XCTAssertEqual(packet.presentationTimeStamp, CMTime(value: 1, timescale: 1))
        XCTAssertEqual(packet.decodeTimeStamp, CMTime(value: 29, timescale: 30))
        XCTAssertEqual(packet.duration, CMTime(value: 1_001, timescale: 30_000))
        XCTAssertTrue(packet.isKey)
        XCTAssertTrue(packet.isCorrupt)
        XCTAssertEqual(events.last, .endOfStream)
    }

    func testCopiesValidVideoFrameRateAndTreatsInvalidRateAsUnknown() throws {
        let valid = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(video: .h264(frameRateNum: 25, frameRateDen: 1))
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        guard case let .tracks(tracks) = try run(bridge: valid).first else {
            return XCTFail("missing tracks")
        }
        XCTAssertEqual(tracks.video?.frameRate, MediaRational(num: 25, den: 1))

        for (numerator, denominator) in [(Int32(0), Int32(1)), (25, 0), (-1, 1), (1, -1)] {
            let invalid = FakeFFmpegDemuxBridge { handle in
                handle.emitTracks(video: .h264(frameRateNum: numerator, frameRateDen: denominator))
                handle.emitTerminal(VPFF_EVENT_END)
                return 0
            }
            guard case let .tracks(invalidTracks) = try run(bridge: invalid).first else {
                return XCTFail("missing tracks for invalid frame rate \(numerator)/\(denominator)")
            }
            XCTAssertNil(invalidTracks.video?.frameRate, "invalid frame rate \(numerator)/\(denominator) must remain unknown")
            XCTAssertEqual(invalidTracks.video?.width, 1_920)
        }
    }

    func testCopiesProgramPresenceAndUnspecifiedAndNativeChannelLayouts() throws {
        let unspecified = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(audio: .aac(
                channelOrder: VPFF_CHANNEL_ORDER_UNSPECIFIED,
                hasMask: false
            ))
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let native = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(
                programID: 0,
                audio: .aac(
                    channelOrder: VPFF_CHANNEL_ORDER_NATIVE,
                    hasMask: true,
                    mask: 3
                )
            )
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }

        let unspecifiedEvents = try run(bridge: unspecified)
        let nativeEvents = try run(bridge: native)
        guard case let .tracks(first) = unspecifiedEvents.first,
              case let .tracks(second) = nativeEvents.first else {
            return XCTFail("missing track events")
        }
        XCTAssertNil(first.selectedProgramID)
        XCTAssertNil(first.audio?.channelLayout.nativeMask)
        XCTAssertEqual(second.selectedProgramID, 0)
        XCTAssertEqual(second.audio?.channelLayout.nativeMask, 3)
    }

    func testCopiesEveryNonnegativeVideoDelayExactly() throws {
        for expected in [Int32(0), 1, 3] {
            let bridge = FakeFFmpegDemuxBridge { handle in
                handle.emitTracks(video: .h264(videoDelay: expected))
                handle.emitTerminal(VPFF_EVENT_END)
                return 0
            }

            let events = try run(bridge: bridge)

            guard case let .tracks(tracks) = events.first else {
                return XCTFail("missing tracks for video delay \(expected)")
            }
            XCTAssertEqual(tracks.video?.videoDelay, expected)
            XCTAssertEqual(events.last, .endOfStream)
        }
    }

    func testMapsEverySupportedCodecAndPreservesNegativeAndInvalidTimes() throws {
        XCTAssertEqual(VPFF_CODEC_MP1.rawValue, 7)
        XCTAssertEqual(VPFF_CODEC_MP3.rawValue, 8)
        let specs: [(VPFFCodec, MediaCodec)] = [
            (VPFF_CODEC_H264, .video(.h264)),
            (VPFF_CODEC_HEVC, .video(.hevc)),
            (VPFF_CODEC_AAC, .audio(.aac)),
            (VPFF_CODEC_AC3, .audio(.ac3)),
            (VPFF_CODEC_EAC3, .audio(.eac3)),
            (VPFF_CODEC_MP2, .audio(.mp2)),
            (VPFF_CODEC_MP1, .audio(.mp1)),
            (VPFF_CODEC_MP3, .audio(.mp3)),
        ]
        let bridge = FakeFFmpegDemuxBridge { handle in
            for (index, entry) in specs.enumerated() {
                handle.emitPacket(.init(
                    streamIndex: Int32(index),
                    codec: entry.0,
                    data: Data([UInt8(index)]),
                    pts: -3_003,
                    dts: Int64.min,
                    duration: -1
                ))
            }
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }

        let events = try run(bridge: bridge)
        let packets = events.compactMap(\.packet)
        XCTAssertEqual(packets.map(\.codec), specs.map { $0.1 })
        XCTAssertTrue(packets.allSatisfy { $0.presentationTimeStamp == CMTime(value: -1_001, timescale: 30_000) })
        XCTAssertTrue(packets.allSatisfy { !$0.decodeTimeStamp.isValid })
        XCTAssertTrue(packets.allSatisfy { !$0.duration.isValid })

        let unsupported = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(audio: .unsupportedAudio)
            return 0
        }
        XCTAssertEqual(try run(bridge: unsupported).last, .failure(.unsupportedAudioCodec))
    }

    func testUnsupportedCodecCustomAndAmbisonicLayoutsBecomePreciseTerminalFailures() throws {
        for order in [VPFF_CHANNEL_ORDER_CUSTOM, VPFF_CHANNEL_ORDER_AMBISONIC] {
            let bridge = FakeFFmpegDemuxBridge { handle in
                handle.emitTracks(audio: .aac(channelOrder: order))
                return 0
            }
            XCTAssertEqual(try run(bridge: bridge).last, .failure(.unsupportedAudioCodec))
        }

        let unsupportedAudio = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(audio: .unsupportedAudio)
            return 0
        }
        let unsupportedVideo = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(video: .unsupportedVideo)
            return 0
        }
        XCTAssertEqual(try run(bridge: unsupportedAudio).last, .failure(.unsupportedAudioCodec))
        XCTAssertEqual(try run(bridge: unsupportedVideo).last, .failure(.unsupportedVideoCodec))
    }

    func testNativeDemuxABIValuesAndAppendOnlyEventLayoutAreStable() {
        XCTAssertEqual(VPFF_DISCONTINUITY_NONE.rawValue, 0)
        XCTAssertEqual(VPFF_DISCONTINUITY_FORMAT_CHANGE.rawValue, 1)
        XCTAssertEqual(VPFF_DISCONTINUITY_TIMELINE_RESET.rawValue, 2)
        XCTAssertEqual(VPFF_FIELD_ORDER_UNKNOWN.rawValue, 0)
        XCTAssertEqual(VPFF_FIELD_ORDER_PROGRESSIVE.rawValue, 1)
        XCTAssertEqual(VPFF_FIELD_ORDER_TT.rawValue, 2)
        XCTAssertEqual(VPFF_FIELD_ORDER_BB.rawValue, 3)
        XCTAssertEqual(VPFF_FIELD_ORDER_TB.rawValue, 4)
        XCTAssertEqual(VPFF_FIELD_ORDER_BT.rawValue, 5)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.kind), 0)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.has_program_id), 4)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.selected_program_id), 8)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.video), 16)
        XCTAssertEqual(MemoryLayout<VPFFTrack>.offset(of: \.field_order), 53)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.audio), 96)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.packet), 176)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.error_kind), 240)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.error_stage), 244)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.ffmpeg_error), 248)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.offset(of: \.discontinuity_reason), 252)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.size, 256)
    }

    func testVersionedTrackExtrasPreserveLegacyABIAndUseStableOffsets() {
        XCTAssertEqual(MemoryLayout<VPFFTrack>.size, 80)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEvent>.size, 256)
        XCTAssertEqual(VPFF_DEMUX_EVENT_EXTRAS_VERSION_1, 1)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtras>.size, 16)
        XCTAssertEqual(MemoryLayout<VPFFTrackExtrasV1>.size, 152)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV1>.offset(of: \.header), 0)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV1>.offset(of: \.video), 16)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV1>.offset(of: \.audio), 168)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV1>.size, 320)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV2>.offset(of: \.header), 0)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV2>.offset(of: \.video), 16)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV2>.offset(of: \.audio), 168)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV2>.offset(of: \.has_audio_primary_evidence), 320)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV2>.offset(of: \.audio_primary_evidence), 324)
        XCTAssertEqual(MemoryLayout<VPFFAudioPrimaryEvidenceV1>.size, 40)
        XCTAssertEqual(MemoryLayout<VPFFDemuxEventExtrasV2>.size, 368)
    }

    func testRejectsMalformedV2PrimaryEvidenceBeforeCopyingReceipt() throws {
        // 若复制器接受未知 V2、截断 V2 或不自洽的 receipt，容器外部输入即可伪造主服务依据。
        for malformed in MalformedV2PrimaryEvidence.allCases {
            let bridge = ExtrasDemuxBridge { handle in
                handle.emitMalformedV2PrimaryEvidence(malformed)
                return 0
            }
            let events = try run(extrasBridge: bridge)
            guard case let .failure(.demuxRead(code)) = events.last else {
                XCTFail("\(malformed) 未被拒绝")
                continue
            }
            XCTAssertLessThan(code, 0, "\(malformed) 必须作为 malformed event 终止")
            XCTAssertEqual(events.count, 1, "\(malformed) 不得先发布 tracks")
        }
    }

    func testMasteringDisplayConstructorRequiresEveryChromaticityPairInsideUnitTriangle() {
        let nearOne = DemuxHDRRational(num: Int32.max - 1, den: Int32.max)!
        let nearZero = DemuxHDRRational(num: 1, den: Int32.max)!
        let validPairs: [(x: DemuxHDRRational, y: DemuxHDRRational)] = [
            (nearOne, nearZero),
            (DemuxHDRRational(num: 13, den: 50)!, DemuxHDRRational(num: 69, den: 100)!),
            (DemuxHDRRational(num: 3, den: 20)!, DemuxHDRRational(num: 3, den: 50)!),
            (DemuxHDRRational(num: 3_127, den: 10_000)!, DemuxHDRRational(num: 329, den: 1_000)!),
        ]
        func metadata(
            _ pairs: [(x: DemuxHDRRational, y: DemuxHDRRational)]
        ) -> DemuxMasteringDisplayMetadata? {
            DemuxMasteringDisplayMetadata(
                redX: pairs[0].x,
                redY: pairs[0].y,
                greenX: pairs[1].x,
                greenY: pairs[1].y,
                blueX: pairs[2].x,
                blueY: pairs[2].y,
                whitePointX: pairs[3].x,
                whitePointY: pairs[3].y,
                minimumLuminance: DemuxHDRRational(num: 0, den: 1)!,
                maximumLuminance: DemuxHDRRational(num: 1_000, den: 1)!
            )
        }

        XCTAssertNotNil(metadata(validPairs), "精确落在单位三角形边界应合法")
        for (index, label) in ["red", "green", "blue", "white point"].enumerated() {
            var invalidPairs = validPairs
            invalidPairs[index] = (
                DemuxHDRRational(num: 3, den: 5)!,
                DemuxHDRRational(num: 1, den: 2)!
            )
            XCTAssertNil(metadata(invalidPairs), "\(label) 的 x+y>1 应被拒绝")
        }
    }

    func testCopiesAllBorrowedTrackExtrasAndCarriesMetadataDriftOnFormatChange() throws {
        let bridge = ExtrasDemuxBridge { handle in
            handle.emitTracks(
                video: true,
                audio: true,
                videoLanguage: Array("zh-Hant".utf8),
                audioLanguage: Array("en".utf8)
            ) { extras in
                extras.video.presence = 0xFFF
                extras.video.role = VPFF_TRACK_ROLE_MAIN
                extras.video.service = VPFF_TRACK_SERVICE_INDEPENDENT_MAIN
                extras.video.dispositions = 0x3
                extras.video.sample_aspect_ratio = .init(num: 4, den: 3)
                extras.video.color_range = VPFF_COLOR_RANGE_FULL
                extras.video.color_primaries = VPFF_COLOR_PRIMARIES_BT2020
                extras.video.color_transfer = VPFF_COLOR_TRANSFER_PQ
                extras.video.color_matrix = VPFF_COLOR_MATRIX_BT2020_NONCONSTANT
                extras.video.chroma_location = VPFF_CHROMA_LOCATION_TOP_LEFT
                ExtrasDemuxHandle.fillMasteringDisplay(&extras.video)
                extras.video.maximum_content_light_level = 1_000
                extras.video.maximum_frame_average_light_level = 400

                extras.audio.presence = 0xF
                extras.audio.role = VPFF_TRACK_ROLE_ALTERNATE
                extras.audio.service = VPFF_TRACK_SERVICE_ASSOCIATED
                extras.audio.dispositions = 0x30
            }
            handle.emitTracks(
                video: true,
                audio: true,
                kind: VPFF_EVENT_DISCONTINUITY,
                reason: VPFF_DISCONTINUITY_FORMAT_CHANGE,
                videoLanguage: Array("zh-Hant".utf8),
                audioLanguage: Array("en".utf8)
            ) { extras in
                extras.video.presence = 0xFFF
                extras.video.role = VPFF_TRACK_ROLE_MAIN
                extras.video.service = VPFF_TRACK_SERVICE_INDEPENDENT_MAIN
                extras.video.dispositions = 0x3
                extras.video.sample_aspect_ratio = .init(num: 4, den: 3)
                extras.video.color_range = VPFF_COLOR_RANGE_FULL
                extras.video.color_primaries = VPFF_COLOR_PRIMARIES_BT2020
                extras.video.color_transfer = VPFF_COLOR_TRANSFER_PQ
                extras.video.color_matrix = VPFF_COLOR_MATRIX_BT2020_NONCONSTANT
                extras.video.chroma_location = VPFF_CHROMA_LOCATION_TOP_LEFT
                ExtrasDemuxHandle.fillMasteringDisplay(&extras.video)
                extras.video.maximum_content_light_level = 2_000
                extras.video.maximum_frame_average_light_level = 800

                extras.audio.presence = 0xF
                extras.audio.role = VPFF_TRACK_ROLE_ALTERNATE
                extras.audio.service = VPFF_TRACK_SERVICE_ASSOCIATED
                extras.audio.dispositions = 0x30
            }
            handle.emitTerminal()
            return 0
        }

        let events = try run(extrasBridge: bridge)
        guard case let .tracks(first) = events[0],
              case let .discontinuity(second, reason) = events[1] else {
            return XCTFail("缺少扩展轨道事件")
        }
        XCTAssertEqual(reason, .formatChange)
        XCTAssertEqual(first.video?.metadata.role, .main)
        XCTAssertEqual(first.video?.metadata.language, "zh-Hant")
        XCTAssertEqual(first.video?.metadata.service, .independentMain)
        XCTAssertEqual(first.video?.metadata.dispositions, [.default, .forced])
        XCTAssertEqual(first.audio?.metadata.role, .alternate)
        XCTAssertEqual(first.audio?.metadata.language, "en")
        XCTAssertEqual(first.audio?.metadata.service, .associated)
        XCTAssertEqual(first.audio?.metadata.dispositions, [.commentary, .dependent])
        XCTAssertEqual(first.video?.videoMetadata.sampleAspectRatio, MediaRational(num: 4, den: 3))
        XCTAssertEqual(first.video?.videoMetadata.range, .full)
        XCTAssertEqual(first.video?.videoMetadata.primaries, .bt2020)
        XCTAssertEqual(first.video?.videoMetadata.transfer, .pq)
        XCTAssertEqual(first.video?.videoMetadata.matrix, .bt2020Nonconstant)
        XCTAssertEqual(first.video?.videoMetadata.chromaLocation, .topLeft)
        XCTAssertEqual(first.video?.videoMetadata.masteringDisplay?.displayPrimariesX, [
            DemuxHDRRational(num: 17, den: 50)!,
            DemuxHDRRational(num: 13, den: 50)!,
            DemuxHDRRational(num: 3, den: 20)!,
        ])
        XCTAssertEqual(first.video?.videoMetadata.masteringDisplay?.maximumLuminance, DemuxHDRRational(num: 1_000, den: 1))
        XCTAssertEqual(first.video?.videoMetadata.contentLightLevel, .init(
            maximumContentLightLevel: 1_000,
            maximumFrameAverageLightLevel: 400
        ))
        XCTAssertEqual(second.video?.videoMetadata.contentLightLevel, .init(
            maximumContentLightLevel: 2_000,
            maximumFrameAverageLightLevel: 800
        ))
    }

    func testMissingExtrasStayUnknownAndDefaultDispositionDoesNotInventMainRole() throws {
        let bridge = ExtrasDemuxBridge { handle in
            handle.emitTracks(video: true, audio: true) { extras in
                extras.audio.presence = 1 << 3
                extras.audio.dispositions = 1
            }
            handle.emitTerminal()
            return 0
        }

        let events = try run(extrasBridge: bridge)
        guard case let .tracks(tracks) = events[0] else { return XCTFail("缺少轨道事件") }
        XCTAssertNil(tracks.audio?.metadata.role)
        XCTAssertNil(tracks.audio?.metadata.language)
        XCTAssertNil(tracks.audio?.metadata.service)
        XCTAssertEqual(tracks.audio?.metadata.dispositions, [.default])
        XCTAssertEqual(tracks.video?.metadata, DemuxTrackMetadata())
        XCTAssertEqual(tracks.video?.videoMetadata, DemuxVideoMetadata())
    }

    func testRejectsMalformedVersionSizeOffsetPresenceUTF8AndRationals() throws {
        let cases: [(String, MalformedDemuxExtras)] = [
            ("version", .version),
            ("size", .size),
            ("offset", .offset),
            ("presence", .presence),
            ("utf8", .utf8),
            ("sample aspect ratio", .sampleAspectRatio),
            ("mastering display", .masteringDisplay),
            ("mastering chromaticity", .masteringChromaticity),
            ("content light level", .contentLightLevel),
        ]

        for (label, malformed) in cases {
            let bridge = ExtrasDemuxBridge { handle in
                handle.emitMalformedTracks(malformed)
                return 0
            }
            XCTAssertEqual(
                try run(extrasBridge: bridge).last,
                .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode)),
                label
            )
            XCTAssertEqual(waitForDestroy(bridge.handle), 1, label)
            XCTAssertEqual(bridge.handle?.cancelCount, 1, label)
        }
    }

#if DEBUG
    func testPrimaryEvidenceFromProductionSelectionCoversProgramAndFormatScopes() throws {
        let cases: [(VPFFTrackExtrasDebugScenario, DemuxTrackSet.AudioPrimaryScope, Int, Int, DemuxTrackSet.AudioPrimaryBasis?)] = [
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_SOLE, .avProgram(index: 0, id: 1), 1, 0, .soleAudio),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_MAIN, .avProgram(index: 0, id: 1), 2, 0, .explicitMain),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_UNIQUE_DEFAULT, .avProgram(index: 0, id: 1), 2, 1, .uniqueDefault),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_AMBIGUOUS, .avProgram(index: 0, id: 1), 2, 0, nil),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_MULTI_DEFAULT, .avProgram(index: 0, id: 1), 2, 2, nil),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_MAIN_DEFAULT_COMPETITION, .avProgram(index: 0, id: 1), 2, 1, nil),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_UNKNOWN_OR_AUXILIARY, .avProgram(index: 0, id: 1), 2, 0, nil),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_FORMAT_SCOPE, .formatStreamTableWithoutProgram, 2, 1, .uniqueDefault),
        ]
        for (scenario, scope, audioCount, defaultCount, basis) in cases {
            let events = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(scenario: scenario))
            guard case let .tracks(tracks) = events.first,
                  let evidence = tracks.audioPrimaryEvidence else {
                return XCTFail("\\(scenario.rawValue) 未从真实 C selection 事件复制 primary receipt")
            }
            XCTAssertEqual(tracks.audio?.streamIndex, evidence.selectedStreamIndex, "选中 stream 必须绑定 receipt")
            XCTAssertEqual(tracks.selectedProgramID, scope == .formatStreamTableWithoutProgram ? nil : 1)
            XCTAssertEqual(evidence.scope, scope)
            XCTAssertEqual(evidence.audioStreamCount, UInt32(audioCount), "不支持 codec 也必须留在 scope")
            XCTAssertEqual(evidence.defaultAudioStreamCount, UInt32(defaultCount))
            XCTAssertEqual(evidence.primaryBasis, basis)
        }
    }
#endif

#if DEBUG
    func testProductionSelectionReceiptDrivesAudioServiceSemanticAcrossEightScopes() throws {
        let cases: [(VPFFTrackExtrasDebugScenario, AudioServiceSemantic)] = [
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_SOLE, .independentMain),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_MAIN, .independentMain),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_UNIQUE_DEFAULT, .independentMain),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_AMBIGUOUS, .unknown),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_MULTI_DEFAULT, .unknown),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_MAIN_DEFAULT_COMPETITION, .unknown),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_PROGRAM_UNKNOWN_OR_AUXILIARY, .unknown),
            (VPFF_TRACK_EXTRAS_DEBUG_PRIMARY_FORMAT_SCOPE, .independentMain),
        ]
        for (scenario, expectedSemantic) in cases {
            let events = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(scenario: scenario))
            guard case let .tracks(tracks) = events.first,
                  let audio = tracks.audio,
                  let evidence = tracks.audioPrimaryEvidence else {
                XCTFail("\(scenario.rawValue) 未从 C selection 取得 audio receipt")
                continue
            }
            let header: AudioServiceInputUnit?
            if audio.codec == .ac3 {
                let headerBytes = AssemblerTestFixtures.syntheticAC3Frame(bsmod: 0)
                header = try AudioServiceInputUnit(
                    identity: .init(rawValue: UInt64(scenario.rawValue)),
                    backing: .init(identity: .init(rawValue: UInt64(scenario.rawValue) + 100), bytes: headerBytes),
                    byteRange: .init(offset: 0, length: headerBytes.count)!,
                    presentationTimeStamp: .zero,
                    parserSampleCount: 1_536,
                    parserSampleRate: audio.sampleRate,
                    parserChannelLayout: audio.channelLayout,
                    containerMarkedCorrupt: false
                )
            } else {
                XCTAssertEqual(audio.codec, .aac, "\(scenario.rawValue) selection 不应伪造未知 codec")
                header = nil
            }
            let coordinator = AudioServiceSemanticCoordinator(
                source: audio,
                sourceTrackIdentity: .init(streamIndex: audio.streamIndex, trackNonce: UInt64(scenario.rawValue)),
                inputFormatGeneration: .init(rawValue: 1),
                allocator: PlaybackIdentityAllocator(),
                applicationLedger: HLSDeliveryApplicationChargeLedger()
            )
            let receipt = try coordinator.establishReceipt(
                selectedProgramID: tracks.selectedProgramID,
                firstInputUnit: header,
                audioPrimaryEvidence: evidence
            )
            XCTAssertEqual(receipt.semantic, expectedSemantic, "\(scenario.rawValue) 必须由 C receipt 裁决")
        }
    }
#endif

#if DEBUG
    func testProductionMapperExportsEvidenceRejectsDefaultInferenceAndDetectsMetadataDrift() throws {
        let full = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
            scenario: VPFF_TRACK_EXTRAS_DEBUG_FULL_EVIDENCE
        ))
        guard case let .tracks(fullTracks) = full.first else {
            return XCTFail("真实 C mapper 未产出轨道事件")
        }
        XCTAssertEqual(fullTracks.video?.metadata.role, .main)
        XCTAssertEqual(fullTracks.video?.metadata.language, "zh-Hant")
        XCTAssertEqual(fullTracks.video?.metadata.service, .independentMain)
        XCTAssertEqual(fullTracks.video?.metadata.dispositions, [.default, .forced])
        XCTAssertEqual(fullTracks.video?.videoMetadata.sampleAspectRatio, MediaRational(num: 4, den: 3))
        XCTAssertEqual(fullTracks.video?.videoMetadata.range, .full)
        XCTAssertEqual(fullTracks.video?.videoMetadata.primaries, .bt2020)
        XCTAssertEqual(fullTracks.video?.videoMetadata.transfer, .pq)
        XCTAssertEqual(fullTracks.video?.videoMetadata.matrix, .bt2020Nonconstant)
        XCTAssertEqual(fullTracks.video?.videoMetadata.chromaLocation, .topLeft)
        XCTAssertEqual(fullTracks.video?.videoMetadata.masteringDisplay, DemuxMasteringDisplayMetadata(
            redX: DemuxHDRRational(num: 17, den: 50)!,
            redY: DemuxHDRRational(num: 33, den: 100)!,
            greenX: DemuxHDRRational(num: 13, den: 50)!,
            greenY: DemuxHDRRational(num: 69, den: 100)!,
            blueX: DemuxHDRRational(num: 3, den: 20)!,
            blueY: DemuxHDRRational(num: 3, den: 50)!,
            whitePointX: DemuxHDRRational(num: 3_127, den: 10_000)!,
            whitePointY: DemuxHDRRational(num: 329, den: 1_000)!,
            minimumLuminance: DemuxHDRRational(num: 1, den: 10_000)!,
            maximumLuminance: DemuxHDRRational(num: 1_000, den: 1)!
        ))
        XCTAssertEqual(fullTracks.video?.videoMetadata.contentLightLevel, .init(
            maximumContentLightLevel: 1_000,
            maximumFrameAverageLightLevel: 400
        ))
        XCTAssertEqual(fullTracks.audio?.metadata.role, .commentary)
        XCTAssertEqual(fullTracks.audio?.metadata.language, "en")
        XCTAssertEqual(fullTracks.audio?.metadata.service, .associated)
        XCTAssertEqual(fullTracks.audio?.metadata.dispositions, [.commentary])

        let defaultOnly = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
            scenario: VPFF_TRACK_EXTRAS_DEBUG_DEFAULT_ONLY
        ))
        guard case let .tracks(defaultTracks) = defaultOnly.first else {
            return XCTFail("default-only 场景未产出轨道事件")
        }
        XCTAssertNil(defaultTracks.audio?.metadata.role)
        XCTAssertNil(defaultTracks.audio?.metadata.language)
        XCTAssertNil(defaultTracks.audio?.metadata.service)
        XCTAssertEqual(defaultTracks.audio?.metadata.dispositions, [.default])

        let audioServiceMain = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
            scenario: VPFF_TRACK_EXTRAS_DEBUG_AUDIO_SERVICE_MAIN
        ))
        guard case let .tracks(mainServiceTracks) = audioServiceMain.first else {
            return XCTFail("audio-service MAIN 场景未产出轨道事件")
        }
        XCTAssertNil(mainServiceTracks.audio?.metadata.role, "service MAIN 不是 primary track role 证据")
        XCTAssertEqual(mainServiceTracks.audio?.metadata.service, .independentMain)

        let conflict = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
            scenario: VPFF_TRACK_EXTRAS_DEBUG_SERVICE_CONFLICT
        ))
        guard case let .tracks(conflictTracks) = conflict.first else {
            return XCTFail("多来源冲突场景未产出轨道事件")
        }
        XCTAssertNil(conflictTracks.audio?.metadata.role)
        XCTAssertNil(conflictTracks.audio?.metadata.service, "冲突证据不得按优先级吞掉")
        XCTAssertEqual(conflictTracks.audio?.metadata.serviceEvidence, .unclassifiable)
        XCTAssertEqual(conflictTracks.audio?.metadata.dispositions, [.dependent])

        for (label, scenario) in [
            ("未知metadata service", VPFF_TRACK_EXTRAS_DEBUG_UNKNOWN_SERVICE_TOKEN),
            ("Karaoke side-data", VPFF_TRACK_EXTRAS_DEBUG_KARAOKE_SERVICE),
        ] {
            let events = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
                scenario: scenario
            ))
            guard case let .tracks(tracks) = events.first else {
                XCTFail("\(label) 场景未产出轨道事件")
                continue
            }
            XCTAssertEqual(tracks.audio?.metadata.role, .main, label)
            XCTAssertNil(tracks.audio?.metadata.service, label)
            XCTAssertEqual(tracks.audio?.metadata.serviceEvidence, .unclassifiable, label)
        }

        let malformedAudioService = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
            scenario: VPFF_TRACK_EXTRAS_DEBUG_MALFORMED_AUDIO_SERVICE
        ))
        guard case let .failure(.demuxRead(code)) = malformedAudioService.last else {
            return XCTFail("损坏audio-service side-data未被拒绝")
        }
        XCTAssertLessThan(code, 0)
        XCTAssertEqual(malformedAudioService.count, 1)

        let zeroMinimum = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
            scenario: VPFF_TRACK_EXTRAS_DEBUG_ZERO_MIN_LUMINANCE
        ))
        guard case let .tracks(zeroMinimumTracks) = zeroMinimum.first else {
            return XCTFail("零最小亮度应是合法 MDCV")
        }
        XCTAssertEqual(
            zeroMinimumTracks.video?.videoMetadata.masteringDisplay?.minimumLuminance,
            DemuxHDRRational(num: 0, den: 1)
        )

        for (label, scenario) in [
            ("MDCV", VPFF_TRACK_EXTRAS_DEBUG_INVALID_MASTERING_DISPLAY),
            ("MDCV unit triangle", VPFF_TRACK_EXTRAS_DEBUG_INVALID_MASTERING_DISPLAY_SUM),
            ("CLLI", VPFF_TRACK_EXTRAS_DEBUG_INVALID_CONTENT_LIGHT_LEVEL),
        ] {
            let events = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
                scenario: scenario
            ))
            guard case let .failure(.demuxRead(code)) = events.last else {
                XCTFail("非自洽 \(label) 未被生产 mapper 拒绝")
                continue
            }
            XCTAssertLessThan(code, 0, label)
            XCTAssertEqual(events.count, 1, label)
        }

        let drift = try run(productionExtrasBridge: ProductionExtrasDemuxBridge(
            scenario: VPFF_TRACK_EXTRAS_DEBUG_FORMAT_DRIFT
        ))
        guard case let .tracks(initial) = drift.first,
              case let .discontinuity(changed, reason) = drift.dropFirst().first else {
            return XCTFail("元数据漂移未产出 format-change discontinuity")
        }
        XCTAssertEqual(reason, .formatChange)
        XCTAssertEqual(initial.video?.videoMetadata.contentLightLevel, .init(
            maximumContentLightLevel: 1_000,
            maximumFrameAverageLightLevel: 400
        ))
        XCTAssertEqual(changed.video?.videoMetadata.contentLightLevel, .init(
            maximumContentLightLevel: 2_000,
            maximumFrameAverageLightLevel: 800
        ))
    }
#endif
}
