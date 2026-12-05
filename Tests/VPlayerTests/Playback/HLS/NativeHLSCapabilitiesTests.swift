// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AudioToolbox
import AVFoundation
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import XCTest
@testable import VPlayerPlayback

final class NativeHLSCapabilitiesTests: XCTestCase {
    func testPhoneEnvelopeDoesNotBorrowTVHardwareOrBypassMIMEDenial() throws {
        let (_, value) = try mimeSource()
        let phone = NativeHLSPlatformEvidence(platform: .iPhone, model: "iPhone17,1",
            hardwareH264: true, hardwareHEVC: true, hdrEligible: true, playable: { _ in true })
        let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: phone)
        XCTAssertEqual(result.videoFormats.count, 1)
        XCTAssertEqual(result.videoFormats.first?.maximumWidth, 1920)
        XCTAssertEqual(result.videoFormats.first?.maximumHeight, 1080)
        for model in ["unknown", "simulator", "AppleTV14,1"] {
            let denied = NativeHLSPlatformEvidence(platform: .iPhone, model: model,
                hardwareH264: true, hardwareHEVC: true, hdrEligible: true, playable: { _ in true })
            XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: denied).videoFormats.isEmpty)
        }
        let denied = NativeHLSPlatformEvidence(platform: .iPhone, model: "iPhone17,1",
            hardwareH264: true, hardwareHEVC: true, hdrEligible: true,
            playable: { $0 != "video/mp4; codecs=\"avc1.640028,mp4a.40.2\"" })
        XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: denied).nativeAudioCodecs.isEmpty)
        XCTAssertTrue(NativeHLSCapabilities.make(facts: try facts(codec: .aac, video: video(range: .hlg, rate: 50)),
            route: route(.airPlay), evidence: phone).videoFormats.isEmpty)
        XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay),
            evidence: evidence(model: "iPhone17,1")).videoFormats.isEmpty,
            "An iPhone identifier cannot enter the unchanged Apple TV envelope")
    }

    func testExactOwnedNativeDolbyCandidatesRemainIndependentOfGeneratedWriterProof() throws {
        for codec in [VPlayerPlayback.AudioCodec.ac3, .eac3] {
            let value = try facts(codec: codec)
            let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: evidence())
            XCTAssertTrue(result.nativeAudioCodecs.contains(codec))
            let native = try XCTUnwrap(result.nativeAudioAdmissionCandidates.first)
            XCTAssertTrue(native.matches(try XCTUnwrap(value.media.first?.audio.first), owner: try XCTUnwrap(value.owner)))
            XCTAssertTrue(result.verifiedCompressedAudioConfigurations.isEmpty, "Public system queries do not mint emitted writer proof")
            XCTAssertEqual(result.compressedAudioAdmissionCandidates.count, 1, "Generated writer trial remains a distinct candidate")
            let other = PlaybackSourceOwner(backendIdentity: try XCTUnwrap(value.owner).backendIdentity,
                prepareNonce: 2, outputLifecycleNonce: 2)
            XCTAssertFalse(native.matches(try XCTUnwrap(value.media.first?.audio.first), owner: other))
        }
    }
    func testWrongRouteMissingMIMEAndUnknownDolbyProfileCannotGrantNativeTrial() throws {
        for codec in [VPlayerPlayback.AudioCodec.ac3, .eac3] {
            let value = try facts(codec: codec)
            for ports in [PlaybackRoutePorts.hdmi, [.airPlay, .bluetooth]] {
                let result = NativeHLSCapabilities.make(facts: value, route: route(ports), evidence: evidence())
                XCTAssertTrue(result.nativeAudioAdmissionCandidates.isEmpty)
                XCTAssertTrue(result.compressedAudioAdmissionCandidates.isEmpty)
            }
            XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay),
                evidence: evidence(playable: false)).nativeAudioCodecs.isEmpty)
            XCTAssertTrue(NativeHLSCapabilities.make(facts: try facts(codec: codec, profile: -1), route: route(.airPlay),
                evidence: evidence()).nativeAudioAdmissionCandidates.isEmpty)
        }
    }
    func testDocumentedHEVCEnvelopeRequiresActualHDRAndExactFormatEvidence() throws {
        let hdr = video(range: .hlg, rate: 50)
        let value = try facts(codec: .aac, video: hdr)
        XCTAssertEqual(NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: evidence()).videoFormats.count, 1)
        XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: evidence(hdr: false)).videoFormats.isEmpty)
        XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: evidence(model: "AppleTV6,2")).videoFormats.isEmpty,
            "First generation envelope does not admit 50fps HDR")
        XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: evidence(model: "simulator")).videoFormats.isEmpty)
        XCTAssertTrue(NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: evidence(playable: false)).videoFormats.isEmpty)
        XCTAssertTrue(NativeHLSCapabilities.make(facts: try facts(codec: .aac, video: video(range: nil, rate: nil)),
            route: route(.airPlay), evidence: evidence()).videoFormats.isEmpty)
    }
    func testAACNativeAdmissionRequiresActualLCConfigRateAndSemanticLayout() throws {
        let good = try facts(codec: .aac)
        XCTAssertTrue(NativeHLSCapabilities.make(facts: good, route: route(.airPlay), evidence: evidence()).nativeAudioCodecs.contains(.aac))
        let wrong = try facts(codec: .aac, sampleRate: 44_100)
        XCTAssertFalse(NativeHLSCapabilities.make(facts: wrong, route: route(.airPlay), evidence: evidence()).nativeAudioCodecs.contains(.aac))
        let unknown = try facts(codec: .aac, mask: 0)
        XCTAssertFalse(NativeHLSCapabilities.make(facts: unknown, route: route(.airPlay), evidence: evidence()).nativeAudioCodecs.contains(.aac))
    }
    func testPlaylistContainerAndMediaCodecNamespacesKeepCompatibleTSNativeOrProxy() throws {
        for container in [HLSMediaFacts.Container.mpegTS, .fragmentedMP4] {
            for managed in [false, true] {
                let (source, value) = try mimeSource(managed: managed, container: container)
                let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: mimeEvidence())
                let plan = try HLSPlaybackPlanner.makePlan(source: source, facts: value, capabilities: result)
                XCTAssertEqual(plan.transport, managed ? .proxy : .native)
                XCTAssertEqual(plan.video, .source)
                XCTAssertEqual(plan.audio, .source)
                XCTAssertTrue(result.nativeAudioCodecs.contains(.aac), "44.1kHz LC with matching ASC remains supported")
            }
        }
    }

    func testMediaCodecCombinationDenialCannotBorrowPassingSibling() throws {
        let (source, value) = try mimeSource()
        for denied in ["application/vnd.apple.mpegurl", "video/mp4; codecs=\"avc1.640028,mp4a.40.2\"",
                       "video/mp4; codecs=\"avc1.640028\"", "audio/mp4; codecs=\"mp4a.40.2\""] {
            let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: mimeEvidence(denied: denied))
            XCTAssertEqual(try HLSPlaybackPlanner.makePlan(source: source, facts: value, capabilities: result).transport, .generated, denied)
        }
        let original = try XCTUnwrap(value.media.first)
        let sibling = HLSMediaFacts(url: URL(string: "https://example.test/sibling")!, container: .fragmentedMP4,
            video: video(range: .hlg, rate: 50), audio: original.audio, hasUnsupportedTracks: false)
        let mixed = HLSCompatibilityFacts(source: source, media: [original, sibling], complete: true, inspectedBytes: 376)
        let result = NativeHLSCapabilities.make(facts: mixed, route: route(.airPlay),
            evidence: mimeEvidence(denied: "video/mp4; codecs=\"avc1.640028,mp4a.40.2\""))
        XCTAssertTrue(result.videoFormats.isEmpty, "A passing sibling cannot lend its broad envelope to a rejected source codec combination")
        XCTAssertTrue(result.nativeAudioCodecs.isEmpty)
    }

    func testFragmentedMP4CombinedQueryAndHEVCTransportRestrictionRemainRequired() throws {
        let (source, value) = try mimeSource(container: .fragmentedMP4)
        let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay),
            evidence: mimeEvidence(denied: "video/mp4; codecs=\"avc1.640028,mp4a.40.2\""))
        XCTAssertEqual(try HLSPlaybackPlanner.makePlan(source: source, facts: value, capabilities: result).transport, .generated)
        let hevcTS = HLSCompatibilityFacts(source: source, media: [.init(url: source.responseURL, container: .mpegTS,
            video: video(range: .hlg, rate: 50), audio: try XCTUnwrap(value.media.first).audio, hasUnsupportedTracks: false)],
            complete: true, inspectedBytes: 188)
        let restricted = NativeHLSCapabilities.make(facts: hevcTS, route: route(.airPlay), evidence: mimeEvidence())
        XCTAssertTrue(restricted.videoFormats.isEmpty)
        XCTAssertTrue(restricted.nativeAudioCodecs.isEmpty)
    }

    func testMediaMIMEGateKeepsUnsupportedContainerTracksAndVideoFactsClosed() throws {
        for container in [HLSMediaFacts.Container.unknown, .isoBMFF, .webVTT] {
            let (_, value) = try mimeSource(container: container)
            let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: mimeEvidence())
            XCTAssertTrue(result.videoFormats.isEmpty)
            XCTAssertTrue(result.nativeAudioCodecs.isEmpty)
        }
        let (source, value) = try mimeSource()
        let original = try XCTUnwrap(value.media.first)
        let unsupported = HLSCompatibilityFacts(source: source, media: [.init(url: original.url, container: .mpegTS,
            video: original.video, audio: original.audio, hasUnsupportedTracks: true)], complete: true, inspectedBytes: 188)
        let result = NativeHLSCapabilities.make(facts: unsupported, route: route(.airPlay), evidence: mimeEvidence())
        XCTAssertTrue(result.videoFormats.isEmpty)
        XCTAssertTrue(result.nativeAudioCodecs.isEmpty)
        for model in ["simulator", "unknown", "AppleTV999,1"] {
            let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: mimeEvidence(model: model))
            XCTAssertEqual(try HLSPlaybackPlanner.makePlan(source: source, facts: value, capabilities: result).transport, .generated)
        }
    }

    func testAudioOnlyTSUsesValidatedHLSContractAndGeneratedDolbySurvivesVideoDenial() throws {
        let (source, value) = try mimeSource()
        let audio = try XCTUnwrap(value.media.first?.audio.first)
        let audioOnly = HLSCompatibilityFacts(source: source, media: [.init(url: source.responseURL, container: .mpegTS,
            video: nil, audio: [audio], hasUnsupportedTracks: false)], complete: true, inspectedBytes: 188)
        let admitted = NativeHLSCapabilities.make(facts: audioOnly, route: route(.airPlay), evidence: mimeEvidence())
        XCTAssertTrue(admitted.nativeAudioCodecs.contains(.aac))
        let denied = NativeHLSCapabilities.make(facts: audioOnly, route: route(.airPlay),
            evidence: mimeEvidence(denied: "audio/mp4; codecs=\"mp4a.40.2\""))
        XCTAssertTrue(denied.nativeAudioCodecs.isEmpty)
        for codec in [VPlayerPlayback.AudioCodec.ac3, .eac3] {
            let value = try facts(codec: codec, video: video(range: .hlg, rate: 50))
            let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: mimeEvidence(model: "simulator"))
            XCTAssertTrue(result.videoFormats.isEmpty)
            XCTAssertTrue(result.nativeAudioAdmissionCandidates.isEmpty)
            XCTAssertEqual(result.compressedAudioAdmissionCandidates.count, 1,
                "Generated Dolby trial remains audio-scoped when native video is unavailable")
            XCTAssertTrue(result.compressedAudioCodecs.contains(codec))
        }
    }

    func testStandaloneTSCannotBorrowTheHLSCarriageContract() throws {
        let (playlist, original) = try mimeSource()
        let direct = ResolvedPlaybackSource(context: playlist.context, responseURL: playlist.responseURL,
            generation: playlist.generation, topology: .media(Data([0x47])))
        let value = HLSCompatibilityFacts(source: direct, media: original.media, complete: true, inspectedBytes: 188)
        let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: mimeEvidence())
        XCTAssertEqual(try HLSPlaybackPlanner.makePlan(source: direct, facts: value, capabilities: result).transport, .generated)
    }

    func testTransportStreamCorrectionDoesNotAdmitUnverifiedDolbyCombination() throws {
        let (source, original) = try mimeSource()
        for codec in [VPlayerPlayback.AudioCodec.ac3, .eac3] {
            let dolby = try XCTUnwrap(try facts(codec: codec).media.first?.audio.first)
            let value = HLSCompatibilityFacts(source: source, media: [.init(url: source.responseURL, container: .mpegTS,
                video: original.media.first?.video, audio: [dolby], hasUnsupportedTracks: false)], complete: true, inspectedBytes: 188)
            let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: mimeEvidence())
            XCTAssertTrue(result.videoFormats.isEmpty)
            XCTAssertTrue(result.nativeAudioCodecs.isEmpty)
            XCTAssertTrue(result.nativeAudioAdmissionCandidates.isEmpty)
            XCTAssertEqual(result.compressedAudioAdmissionCandidates.count, 1)
        }
    }

    func testMixedFirstGenerationHDRCannotBorrowSDRSiblingEnvelope() throws {
        let (source, original) = try mimeSource()
        let audio = try XCTUnwrap(original.media.first?.audio.first)
        let sdr = HLSVideoFacts(codec: .hevc, profile: 2, scan: .progressive, parameterSetsValidated: true,
            width: 3_840, height: 2_160, chromaFormat: 1, bitDepth: 10, level: 153,
            compatibilityFlags: 0x20000000, constraintIndicatorFlags: 0xB00000000000,
            tier: .main, frameRate: MediaRational(num: 60, den: 1), videoRange: .sdr,
            colorPrimaries: .bt709, colorTransfer: .bt709, colorMatrix: .bt709, sampleEntry: "hvc1")
        let media = [sdr, video(range: .hlg, rate: 50)].enumerated().map { index, video in
            HLSMediaFacts(url: URL(string: "https://example.test/variant-\(index)")!, container: .fragmentedMP4,
                video: video, audio: [audio], hasUnsupportedTracks: false)
        }
        let mixed = HLSCompatibilityFacts(source: source, media: media, complete: true, inspectedBytes: 376)
        let result = NativeHLSCapabilities.make(facts: mixed, route: route(.airPlay), evidence: mimeEvidence(model: "AppleTV6,2"))
        XCTAssertTrue(result.videoFormats.isEmpty)
        XCTAssertTrue(result.nativeAudioCodecs.isEmpty)
    }

    func testCurrentSDKPublicMIMEQueriesKeepHLSAndCodecNamespacesSeparate() throws {
        let (source, value) = try mimeSource()
        let bare = AVURLAsset.isPlayableExtendedMIMEType("application/vnd.apple.mpegurl")
        let mp4 = AVURLAsset.isPlayableExtendedMIMEType("video/mp4; codecs=\"avc1.640028,mp4a.40.2\"")
        let ts = AVURLAsset.isPlayableExtendedMIMEType("video/mp2t; codecs=\"avc1.640028,mp4a.40.2\"")
        let qualifiedPlaylist = AVURLAsset.isPlayableExtendedMIMEType("application/vnd.apple.mpegurl; codecs=\"avc1.640028,mp4a.40.2\"")
        print("NATIVE_HLS_PUBLIC_MIME sdk-runtime=true bare-hls=\(bare) mp4=\(mp4) ts-bmff-codecs=\(ts) playlist-bmff-codecs=\(qualifiedPlaylist)")
        XCTAssertTrue(bare); XCTAssertTrue(mp4)
        // Only the documented model/hardware envelope is injected for simulator
        // coverage. Every MIME answer above and below comes from the real SDK.
        let evidence = NativeHLSPlatformEvidence(model: "AppleTV14,1", hardwareH264: true, hardwareHEVC: true,
            hdrEligible: true, playable: { AVURLAsset.isPlayableExtendedMIMEType($0) })
        let result = NativeHLSCapabilities.make(facts: value, route: route(.airPlay), evidence: evidence)
        XCTAssertEqual(try HLSPlaybackPlanner.makePlan(source: source, facts: value, capabilities: result).transport, .native)
    }

    private func mimeEvidence(denied: String? = nil, model: String = "AppleTV14,1") -> NativeHLSPlatformEvidence {
        .init(model: model, hardwareH264: true, hardwareHEVC: true, hdrEligible: true, playable: { mime in
            if mime == denied { return false }
            return mime == "application/vnd.apple.mpegurl" || mime.hasPrefix("video/mp4; codecs=") ||
                mime.hasPrefix("audio/mp4; codecs=")
        })
    }
    private func mimeSource(managed: Bool = false, container: HLSMediaFacts.Container = .mpegTS) throws
        -> (ResolvedPlaybackSource, HLSCompatibilityFacts) {
        let context = try sourceContext(attributes: managed ? ["Authorization": "Bearer fixture"] : [:])
        let graph = try HLSManifestGraph.parse(data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nsegment.ts\n".utf8), responseURL: context.entryURL)
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .hls(graph))
        let video = HLSVideoFacts(codec: .h264, profile: 100, scan: .progressive, parameterSetsValidated: true,
            configurationFingerprint: Data(repeating: 1, count: 32), width: 1_920, height: 1_080,
            chromaFormat: 1, bitDepth: 8, level: 40, compatibilityFlags: 0, tier: .main,
            frameRate: MediaRational(num: 30, den: 1), videoRange: .sdr,
            colorPrimaries: .bt709, colorTransfer: .bt709, colorMatrix: .bt709)
        let audio = HLSSourceAudioFacts(codec: .aac, profile: 1, sampleRate: 44_100, channelCount: 2,
            channelMask: 3, decoderConfiguration: Data([0x12, 0x10]), priming: .notSignaledPreserveTimestamps,
            service: .independentMain, formatValidated: true)
        return (source, .init(source: source, media: [.init(url: source.responseURL, container: container,
            video: video, audio: [audio], hasUnsupportedTracks: false)], complete: true, inspectedBytes: 188))
    }

    private func evidence(model: String = "AppleTV11,1", hdr: Bool = true, playable: Bool = true) -> NativeHLSPlatformEvidence {
        .init(model: model, hardwareH264: true, hardwareHEVC: true, hdrEligible: hdr, playable: { _ in playable })
    }
    private func route(_ ports: PlaybackRoutePorts) -> PlaybackRouteSemanticIdentity {
        .init(ports: ports, backend: .hlsAVPlayer, outputConfigurationIncarnation: .init(rawValue: 1), endpointTopologyToken: .init(rawValue: 1))
    }
    private func facts(codec: VPlayerPlayback.AudioCodec, profile: Int32? = nil, sampleRate: Int32 = 48_000, mask: UInt64? = nil,
                       video: HLSVideoFacts? = nil) throws -> HLSCompatibilityFacts {
        let context = try sourceContext()
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .media(Data()))
        let audio = HLSSourceAudioFacts(codec: codec, profile: profile ?? (codec == .aac ? 1 : codec == .ac3 ? 8 : 16),
            sampleRate: sampleRate, channelCount: codec == .aac ? 2 : 6, channelMask: mask ?? (codec == .aac ? 3 : 0x3F),
            decoderConfiguration: codec == .aac ? Data([0x11, 0x90]) : Data(),
            priming: .notSignaledPreserveTimestamps, service: .independentMain, formatValidated: true)
        return .init(source: source, media: [.init(url: source.responseURL, container: .fragmentedMP4,
            video: video, audio: [audio], hasUnsupportedTracks: false)], complete: true, inspectedBytes: 188)
    }
    private func video(range: HLSVideoRange?, rate: Int32?) -> HLSVideoFacts {
        .init(codec: .hevc, profile: 2, scan: .progressive, parameterSetsValidated: true,
            configurationFingerprint: Data([1]), width: 3_840, height: 2_160, chromaFormat: 1, bitDepth: 10, level: 153,
            parserProgressiveFrames: 2, compatibilityFlags: 0x20000000, constraintIndicatorFlags: 0xB00000000000,
            tier: .main, frameRate: rate.flatMap { MediaRational(num: $0, den: 1) }, videoRange: range,
            colorPrimaries: range == nil ? nil : .bt2020, colorTransfer: range == nil ? nil : .hlg,
            colorMatrix: range == nil ? nil : .bt2020Nonconstant, sampleEntry: "hvc1")
    }
}

@MainActor
extension NativeHLSCapabilitiesTests {
    func testNativeAACMatchesCompleteLCConfigurationsWithAbsentSBRExtension() throws {
        for (rate, base): (Int32, [UInt8]) in [(44_100, [0x12, 0x10]), (48_000, [0x11, 0x90])] {
            let configurations = [Data(base), Data(base + [0x56, 0xE5, 0])]
            var digest: Data?
            for sourceConfiguration in configurations {
                let sourceAudio = nativeAACSource(configuration: sourceConfiguration, rate: rate)
                let (_, expected) = try nativeAACExpected(sourceAudio)
                for selectedConfiguration in configurations {
                    let parsed = try AudioSpecificConfig.parse(selectedConfiguration)
                    XCTAssertEqual(parsed.kind, .aacLC)
                    XCTAssertEqual(parsed.outputSampleRate, rate)
                    for cookie in [selectedConfiguration, parsed.coreAudioMagicCookie] {
                        let format = try nativeAACFormat(cookie: cookie, rate: rate)
                        let selected = try SystemNativeHLSAssetInspector.audioFacts(format, expected: expected)
                        XCTAssertEqual(selected.0, sourceAudio, "The original source configuration must stay byte-for-byte intact")
                        if let digest { XCTAssertEqual(selected.1, digest) }
                        else { digest = selected.1 }
                    }
                }
            }
        }
    }

    func testNativeAACIdentityRejectsHEAndIncompleteOrUnsupportedLCConfigurations() throws {
        let rejectedBytes: [[UInt8]] = [
            [0x2B, 0x11, 0x88, 0], [0xEB, 0x09, 0x88, 0], // explicit HE-AAC v1/v2
            [0x0B, 0x90], [0x11, 0x80], [0x16, 0x90], // object type, PCE, reserved rate
            [0x11, 0x94], [0x11, 0x92], [0x11, 0x91], // frame length, core coder, extension
            [0x11, 0x90, 0x56], [0x11, 0x90, 0x56, 0xE5],
            [0x11, 0x90, 0x56, 0xE5, 0x80], [0x11, 0x90, 0x56, 0xE5, 1],
            [0x11, 0x90, 0], [0x11, 0x90, 0x56, 0xE5, 0, 0]
        ]
        for bytes in rejectedBytes {
            XCTAssertThrowsError(try NativeAACDecoderConfiguration.LCIdentity(configuration: Data(bytes)))
        }
        let ordinary = try NativeAACDecoderConfiguration.LCIdentity(configuration: Data([0x11, 0x90]))
        let extended = try NativeAACDecoderConfiguration.LCIdentity(configuration: Data([0x11, 0x90, 0x56, 0xE5, 0]))
        XCTAssertEqual(ordinary, extended)
        XCTAssertEqual(ordinary.canonicalBytes, extended.canonicalBytes)
        for distinct in [Data([0x12, 0x10]), Data([0x11, 0x88]), Data([0x17, 0x80, 0x5D, 0xC0, 0x10])] {
            let other = try NativeAACDecoderConfiguration.LCIdentity(configuration: distinct)
            XCTAssertNotEqual(ordinary, other, "Different rate, layout, or unproven frequency representation must stay distinct")
            XCTAssertNotEqual(ordinary.canonicalBytes, other.canonicalBytes)
        }
    }

    func testNativeAACIdentityHandlesSlicedValidatedLCConfigurations() throws {
        let ordinary = Data([0x11, 0x90])
        let identity = try NativeAACDecoderConfiguration.LCIdentity(configuration: ordinary)
        let format = try nativeAACFormat(cookie: ordinary)
        for configuration in [ordinary, ordinary + Data([0x56, 0xE5, 0])] {
            let prefixed = Data([0xAA, 0xBB]) + configuration
            let sliced = prefixed.dropFirst(2)
            XCTAssertEqual(sliced.startIndex, 2)
            XCTAssertEqual(try AudioSpecificConfig.parse(sliced).kind, .aacLC)
            XCTAssertEqual(try NativeAACDecoderConfiguration.LCIdentity(configuration: sliced), identity)
            let source = nativeAACSource(configuration: sliced)
            let (_, expected) = try nativeAACExpected(source)
            XCTAssertEqual(try SystemNativeHLSAssetInspector.audioFacts(format, expected: expected).0, source)
        }
    }

    func testNativeAACEquivalenceKeepsSourceFormatRateAndExactLayoutGuards() throws {
        let format = try nativeAACFormat(cookie: Data([0x11, 0x90, 0x56, 0xE5, 0]))
        for source in [
            nativeAACSource(profile: 4), nativeAACSource(validated: false), nativeAACSource(service: .unknown),
            nativeAACSource(rate: 44_100), nativeAACSource(channels: 1), nativeAACSource(mask: 0xC),
            nativeAACSource(configuration: Data([0x12, 0x10])),
            nativeAACSource(configuration: Data([0x11, 0x90, 0x56, 0xE5, 0x80])),
            nativeAACSource(configuration: Data([0x17, 0x80, 0x5D, 0xC0, 0x10]))
        ] {
            let (_, expected) = try nativeAACExpected(source)
            XCTAssertThrowsError(try SystemNativeHLSAssetInspector.audioFacts(format, expected: expected))
        }
        let (_, expected) = try nativeAACExpected(nativeAACSource())
        let wrongRate = try nativeAACFormat(cookie: Data([0x12, 0x10]), rate: 44_100)
        let wrongLayout = try nativeAACFormat(cookie: Data([0x11, 0x90]), mask: 0xC)
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.audioFacts(wrongRate, expected: expected))
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.audioFacts(wrongLayout, expected: expected))
        for formatID in [kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2] {
            let he = try nativeAACFormat(cookie: Data([0x11, 0x90]), formatID: formatID)
            XCTAssertEqual(CMAudioFormatDescriptionGetStreamBasicDescription(he)?.pointee.mFormatID, formatID)
            XCTAssertThrowsError(try SystemNativeHLSAssetInspector.audioFacts(he, expected: expected),
                "A selected HE decoder must never borrow the LC comparison identity")
        }
    }

    func testNativeAACEquivalenceKeepsExplicitSDKFrameLengthContradictions() throws {
        let (_, expected) = try nativeAACExpected(nativeAACSource())
        for frames in [UInt32(0), 1_024, 960, 2_048] {
            let format = try nativeAACFormat(cookie: Data([0x11, 0x90, 0x56, 0xE5, 0]), framesPerPacket: frames)
            XCTAssertEqual(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mFramesPerPacket, frames)
            if frames == 0 || frames == 1_024 {
                XCTAssertNoThrow(try SystemNativeHLSAssetInspector.audioFacts(format, expected: expected))
            } else {
                XCTAssertThrowsError(try SystemNativeHLSAssetInspector.audioFacts(format, expected: expected))
            }
        }
    }

    func testNativeAACEquivalentSelectionDigestPreservesTransitionIdentityGuards() throws {
        let (source, facts) = try nativeAACExpected(nativeAACSource())
        let sourceOwner = try XCTUnwrap(source.context.owner)
        let plan = HLSPlaybackPlan(owner: sourceOwner, resolutionGeneration: source.generation, transport: .native,
            video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: facts.formatFingerprint)
        let owned = try HLSOwnedSourcePlan(source: source, facts: facts, plan: plan, resolver: URLSessionPlaybackSourceResolver(),
            sourceCharge: HLSApplicationLifetimeCharge(bytes: 1_024), factsCharge: HLSApplicationLifetimeCharge(bytes: 1_024))
        let physical = NSObject(), selection = NSObject(), replacement = NSObject()
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: .init(backendIdentity: sourceOwner.backendIdentity,
            outputNonce: sourceOwner.outputLifecycleNonce), itemGeneration: 1)
        let first = try SystemNativeHLSAssetInspector.audioFacts(nativeAACFormat(cookie: Data([0x11, 0x90])), expected: facts)
        let next = try SystemNativeHLSAssetInspector.audioFacts(nativeAACFormat(cookie: Data([0x11, 0x90, 0x56, 0xE5, 0])), expected: facts)
        func snapshot(_ digest: Data, identity: AVPlayerItemInstanceIdentity, physicalID: ObjectIdentifier) throws -> NativeHLSSelectionSnapshot {
            try .init(item: identity, physicalItem: physicalID, audioSelection: ObjectIdentifier(selection), video: nil,
                audio: first.0, audioConfigurationDigest: digest, observedFrameRate: nil, sourceOwner: owned,
                retention: HLSApplicationLifetimeCharge(bytes: 8 * 1_024))
        }
        let prior = try snapshot(first.1, identity: item, physicalID: ObjectIdentifier(physical))
        XCTAssertTrue(try snapshot(next.1, identity: item, physicalID: ObjectIdentifier(physical)).permitsTransition(from: prior))
        for configuration in [Data([0x12, 0x10]), Data([0x11, 0x88]), Data([0x17, 0x80, 0x5D, 0xC0, 0x10])] {
            let identity = try NativeAACDecoderConfiguration.LCIdentity(configuration: configuration)
            let digest = Data(SHA256.hash(data: identity.canonicalBytes))
            XCTAssertFalse(try snapshot(digest, identity: item, physicalID: ObjectIdentifier(physical)).permitsTransition(from: prior))
        }
        let differentItem = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: item.outputLifecycleEpoch, itemGeneration: 2)
        XCTAssertFalse(try snapshot(next.1, identity: differentItem, physicalID: ObjectIdentifier(physical)).permitsTransition(from: prior))
        XCTAssertFalse(try snapshot(next.1, identity: item, physicalID: ObjectIdentifier(replacement)).permitsTransition(from: prior))
    }

    private func nativeAACSource(configuration: Data = Data([0x11, 0x90]), profile: Int32 = 1, rate: Int32 = 48_000,
        channels: Int32 = 2, mask: UInt64 = 3, service: HLSSourceAudioService = .independentMain,
        validated: Bool = true) -> HLSSourceAudioFacts {
        .init(codec: .aac, profile: profile, sampleRate: rate, channelCount: channels, channelMask: mask,
            decoderConfiguration: configuration, priming: .notSignaledPreserveTimestamps, service: service, formatValidated: validated)
    }

    private func nativeAACExpected(_ audio: HLSSourceAudioFacts) throws -> (ResolvedPlaybackSource, HLSCompatibilityFacts) {
        let context = try sourceContext()
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .media(Data()))
        return (source, .init(source: source, media: [.init(url: source.responseURL, container: .mpegTS,
            video: nil, audio: [audio], hasUnsupportedTracks: false)], complete: true, inspectedBytes: 188))
    }

    private func nativeAACFormat(cookie: Data, rate: Int32 = 48_000, mask: UInt32 = 3,
        framesPerPacket: UInt32 = 1_024, formatID: AudioFormatID = kAudioFormatMPEG4AAC) throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: formatID,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var layout = AudioToolbox.AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap
        layout.mChannelBitmap = AudioChannelBitmap(rawValue: mask)
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: MemoryLayout<AudioToolbox.AudioChannelLayout>.size, layout: &layout,
                magicCookieSize: cookie.count, magicCookie: bytes.baseAddress, extensions: nil, formatDescriptionOut: &format)
        }
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(format)
    }

    // MARK: - Native Dolby Audio Configuration

    func testSelectedDolbyRawBoxAndCoreAudioCookieRepresentationsHaveSameSemanticFacts() throws {
        for codec in [AudioCodec.ac3, .eac3] {
            let box = dolbyConfiguration(codec)
            let raw = Data(box.dropFirst(8))
            let wire: [UInt8] = codec == .ac3 ? [0x61, 0x63, 0x2D, 0x33] : [0x65, 0x63, 0x2D, 0x33]
            let cookie = Data([0, 0, 0, 12, 0x66, 0x72, 0x6D, 0x61] + wire) + box
            let expected = try NativeDolbyAudioConfiguration.parse(cookie: box, codec: codec, sampleRate: 48_000)
            for bytes in [raw, box, cookie, cookie + Data([0, 0, 0, 8, 0, 0, 0, 0])] {
                XCTAssertEqual(try NativeDolbyAudioConfiguration.parse(cookie: bytes, codec: codec, sampleRate: 48_000), expected)
            }
            XCTAssertEqual(expected.profile, codec == .ac3 ? 8 : 16)
            XCTAssertEqual(expected.channelCount, 6)
            XCTAssertTrue(expected.matches(dolbySource(codec), observedChannelMask: 0x3F),
                "Absent original bytes still require the parsed selected bsid/rate/layout and independent service")
            XCTAssertTrue(expected.matches(dolbySource(codec, configuration: raw), observedChannelMask: 0x3F))
            XCTAssertTrue(expected.matches(dolbySource(codec, configuration: cookie), observedChannelMask: 0x3F))
        }
    }

    func testNativeMonoUsesCenterAndSameChannelCountCannotHideBackVersusSideChange() throws {
        for codec in [AudioCodec.ac3, .eac3] {
            let mono = try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(codec, mode: 1, lfe: false), codec: codec, sampleRate: 48_000)
            XCTAssertTrue(mono.matches(dolbySource(codec, channels: 1, mask: 4), observedChannelMask: 4))
            XCTAssertFalse(mono.matches(dolbySource(codec, channels: 1, mask: 1), observedChannelMask: 1))
            let surround = try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(codec), codec: codec, sampleRate: 48_000)
            XCTAssertTrue(surround.matches(dolbySource(codec, mask: 0x60F), observedChannelMask: 0x60F))
            XCTAssertFalse(surround.matches(dolbySource(codec, mask: 0x60F), observedChannelMask: 0x3F))
            XCTAssertFalse(surround.matches(dolbySource(codec, mask: 0x3F), observedChannelMask: 0x60F))
        }
    }

    func testActualProfileRateAndConfigurationMustMatchOriginalSourceFacts() throws {
        for codec in [AudioCodec.ac3, .eac3] {
            let bytes = dolbyConfiguration(codec)
            XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: bytes, codec: codec, sampleRate: 44_100),
                "Passing a caller rate into the existing parser cannot validate fscod")
            let value = try NativeDolbyAudioConfiguration.parse(cookie: bytes, codec: codec, sampleRate: 48_000)
            XCTAssertFalse(value.matches(dolbySource(codec, profile: codec == .ac3 ? 9 : 15), observedChannelMask: 0x3F))
            XCTAssertFalse(value.matches(dolbySource(codec, configuration: dolbyConfiguration(codec, bitrate: 11)), observedChannelMask: 0x3F))
            XCTAssertFalse(value.matches(dolbySource(codec, service: .associated), observedChannelMask: 0x3F))
        }
        XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(.eac3, fscod: 3), codec: .eac3, sampleRate: 24_000),
            "dec3 fscod3 alone cannot distinguish its half-rate")
        XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(.ac3, profile: 9), codec: .ac3, sampleRate: 48_000))
        XCTAssertEqual(try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(.ac3, profile: 9), codec: .ac3, sampleRate: 24_000).sampleRate, 24_000)
    }

    func testMissingAmbiguousOrWrongCodecCookieDoesNotGrantNativeAdmission() throws {
        for codec in [AudioCodec.ac3, .eac3] {
            XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: Data(), codec: codec, sampleRate: 48_000))
            XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: Data([0, 0]), codec: codec, sampleRate: 48_000))
            XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(codec, mode: 0), codec: codec, sampleRate: 48_000))
            XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(codec, bsmod: 2), codec: codec, sampleRate: 48_000))
        }
        XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(.eac3), codec: .ac3, sampleRate: 48_000))
        XCTAssertThrowsError(try NativeDolbyAudioConfiguration.parse(cookie: dolbyConfiguration(.ac3), codec: .eac3, sampleRate: 48_000))
    }

    // MARK: - Selected Native Video Format

    @MainActor
    func testSameParameterSetsCannotBorrowPreflightColorAfterContainerTransferChanges() throws {
        let fixture = try NativeSelectedColorFixture()
        let admitted = try fixture.facts(sampleEntry: "avc1")
        XCTAssertNoThrow(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(), expected: admitted))
        for transfer in [kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG] {
            let changed = try fixture.format(transfer: transfer)
            XCTAssertEqual(try extractH264ParameterSets(changed), fixture.parameters,
                "The regression must keep SPS/PPS and dimensions identical")
            XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(changed, expected: admitted))
        }
    }

    @MainActor
    func testKnownPreflightColorDoesNotFillMissingUnknownOrContradictoryCurrentFields() throws {
        let fixture = try NativeSelectedColorFixture(), admitted = try fixture.facts(sampleEntry: "avc1")
        for key in [kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionExtension_YCbCrMatrix] {
            XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(omit: key), expected: admitted))
        }
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(primaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020), expected: admitted))
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(matrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020), expected: admitted))
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(transfer: "Unspecified" as CFString), expected: admitted))
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(alternativeTransfer: true), expected: admitted))
    }

    @MainActor
    func testRec601SelectedAppearanceUsesCoreVideoAliasesAndKeepsSourceCodes() throws {
        let fixture = try NativeSelectedColorFixture()
        let nativeMatrices: [CFString] = [
            try XCTUnwrap(CVYCbCrMatrixGetStringForIntegerCodePoint(5)).takeUnretainedValue(),
            kCVImageBufferYCbCrMatrix_ITU_R_601_4
        ]
        XCTAssertEqual(try XCTUnwrap(CVYCbCrMatrixGetStringForIntegerCodePoint(6)).takeUnretainedValue() as String,
            kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        for primaries: UInt16 in [5, 6] {
            for transfer: UInt16 in [1, 6] {
                for matrix: UInt16 in [5, 6] {
                    let color = (try XCTUnwrap(DemuxColorPrimaries(rawValue: primaries)),
                        try XCTUnwrap(DemuxColorTransfer(rawValue: transfer)),
                        try XCTUnwrap(DemuxColorMatrix(rawValue: matrix)))
                    let expected = try fixture.facts(sampleEntry: "avc1", color: color)
                    let nativePrimaries = try XCTUnwrap(CVColorPrimariesGetStringForIntegerCodePoint(Int32(primaries))).takeUnretainedValue()
                    let nativeTransfer = try XCTUnwrap(CVTransferFunctionGetStringForIntegerCodePoint(Int32(transfer))).takeUnretainedValue()
                    XCTAssertEqual(nativePrimaries as String, (primaries == 5
                        ? kCVImageBufferColorPrimaries_EBU_3213 : kCVImageBufferColorPrimaries_SMPTE_C) as String)
                    for nativeMatrix in nativeMatrices {
                        let actual = try SystemNativeHLSAssetInspector.videoFacts(fixture.format(primaries: nativePrimaries,
                            transfer: nativeTransfer, matrix: nativeMatrix), expected: expected)
                        XCTAssertEqual(actual.colorPrimaries?.rawValue, primaries)
                        XCTAssertEqual(actual.colorTransfer?.rawValue, transfer)
                        XCTAssertEqual(actual.colorMatrix?.rawValue, matrix)
                        let otherPrimaries = primaries == 5 ? kCVImageBufferColorPrimaries_SMPTE_C : kCVImageBufferColorPrimaries_EBU_3213
                        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(primaries: otherPrimaries,
                            transfer: nativeTransfer, matrix: nativeMatrix), expected: expected))
                        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(primaries: nativePrimaries,
                            transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, matrix: nativeMatrix), expected: expected))
                    }
                    let rejectedMatrices: [CFString] = [kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                        kCVImageBufferYCbCrMatrix_ITU_R_2020, "Unspecified" as CFString]
                    for rejected in rejectedMatrices {
                        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(fixture.format(primaries: nativePrimaries,
                            transfer: nativeTransfer, matrix: rejected), expected: expected))
                    }
                }
            }
        }
    }

    @MainActor
    func testSourceRec601MetadataCannotEnterSharedGeneratedFormatBuilder() throws {
        let fixture = try NativeSelectedColorFixture()
        for metadata in [DemuxVideoMetadata(primaries: .bt470BG), .init(primaries: .smpte170M),
                         .init(transfer: .smpte170M), .init(matrix: .bt470BG), .init(matrix: .smpte170M)] {
            XCTAssertThrowsError(try VideoFormatDescriptionBuilder.make(codec: .h264,
                parameterSets: fixture.parameters, videoMetadata: metadata))
        }
    }

    @MainActor
    func testNativeSampleEntryDoesNotSilentlyCollapseContainerAliases() throws {
        let fixture = try NativeSelectedColorFixture(), format = try fixture.format()
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_H264)
        XCTAssertNoThrow(try SystemNativeHLSAssetInspector.videoFacts(format, expected: fixture.facts(sampleEntry: "avc1")))
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(format, expected: fixture.facts(sampleEntry: "avc3")))
        XCTAssertNoThrow(try SystemNativeHLSAssetInspector.videoFacts(format, expected: fixture.facts(sampleEntry: nil, container: .mpegTS)))
        XCTAssertThrowsError(try SystemNativeHLSAssetInspector.videoFacts(format, expected: fixture.facts(sampleEntry: nil, container: .fragmentedMP4)))
    }

    @MainActor
    func testSelectedSPSPeriodRequiresExplicitProgressiveFixedTiming() throws {
        let fixed = try NativeSelectedColorFixture(fixedTiming: true)
        XCTAssertEqual(SystemNativeHLSAssetInspector.selectedFixedFrameRate(parameterSets: fixed.parameters, codec: .h264),
            MediaRational(num: 25, den: 1))
        for unsupported in [try NativeSelectedColorFixture(), try NativeSelectedColorFixture(fixedTiming: false)] {
            XCTAssertNil(SystemNativeHLSAssetInspector.selectedFixedFrameRate(parameterSets: unsupported.parameters, codec: .h264))
        }
        XCTAssertNil(SystemNativeHLSAssetInspector.selectedFixedFrameRate(parameterSets: fixed.parameters, codec: .hevc),
            "HEVC POC timing alone is not an explicit fixed presentation cadence")
        let different = try NativeSelectedColorFixture(fixedTiming: true, timeScale: 60)
        XCTAssertNil(SystemNativeHLSAssetInspector.selectedFixedFrameRate(
            parameterSets: fixed.parameters + [different.parameters[0]], codec: .h264))
    }

    private func dolbySource(_ codec: VPlayerPlayback.AudioCodec, profile: Int32? = nil, channels: Int32 = 6, mask: UInt64 = 0x3F,
                             configuration: Data = Data(), service: HLSSourceAudioService = .independentMain) -> HLSSourceAudioFacts {
        .init(codec: codec, profile: profile ?? (codec == .ac3 ? 8 : 16), sampleRate: 48_000,
            channelCount: channels, channelMask: mask, decoderConfiguration: configuration,
            priming: .notSignaledPreserveTimestamps, service: service, formatValidated: true)
    }

    private func dolbyConfiguration(_ codec: VPlayerPlayback.AudioCodec, mode: UInt8 = 7, lfe: Bool = true,
                                    fscod: UInt8 = 0, profile: UInt8? = nil, bsmod: UInt8 = 0, bitrate: UInt32 = 10) -> Data {
        if codec == .ac3 {
            let payload = UInt32(fscod) << 22 | UInt32(profile ?? 8) << 17 | UInt32(bsmod) << 14 |
                UInt32(mode) << 11 | UInt32(lfe ? 1 : 0) << 10 | bitrate << 5
            return Data([0, 0, 0, 11, 0x64, 0x61, 0x63, 0x33,
                UInt8((payload >> 16) & 255), UInt8((payload >> 8) & 255), UInt8(payload & 255)])
        }
        let payload = UInt32(fscod) << 22 | UInt32(profile ?? 16) << 17 | UInt32(bsmod) << 12 |
            UInt32(mode) << 9 | UInt32(lfe ? 1 : 0) << 8
        return Data([0, 0, 0, 13, 0x64, 0x65, 0x63, 0x33, UInt8((bitrate << 3) >> 8), UInt8((bitrate << 3) & 255),
            UInt8((payload >> 16) & 255), UInt8((payload >> 8) & 255), UInt8(payload & 255)])
    }

    private func extractH264ParameterSets(_ format: CMFormatDescription) throws -> [Data] {
        var count = 0, width: Int32 = 0
        var values: [Data] = []
        for index in 0..<2 {
            var pointer: UnsafePointer<UInt8>?, length = 0
            XCTAssertEqual(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                parameterSetPointerOut: &pointer, parameterSetSizeOut: &length, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &width), noErr)
            values.append(Data(bytes: try XCTUnwrap(pointer), count: length))
        }
        XCTAssertEqual(count, 2)
        return values
    }
}

/// Ordinary High-profile 1080p parameter sets omit VUI color, so the only
/// effective color comes from the container's Core Media extension dictionary.
private struct NativeSelectedColorFixture {
    let parameters: [Data]
    let base: CMFormatDescription
    init(fixedTiming: Bool? = nil, timeScale: UInt64 = 50) throws {
        var sps = BitstreamTestWriter()
        sps.write(100, count: 8); sps.write(0, count: 8); sps.write(40, count: 8)
        sps.writeUE(0); sps.writeUE(1); sps.writeUE(0); sps.writeUE(0)
        sps.write(0, count: 1); sps.write(0, count: 1)
        sps.writeUE(0); sps.writeUE(0); sps.writeUE(0); sps.writeUE(4); sps.write(0, count: 1)
        sps.writeUE(119); sps.writeUE(67); sps.write(1, count: 1); sps.write(1, count: 1)
        sps.write(1, count: 1); sps.writeUE(0); sps.writeUE(0); sps.writeUE(0); sps.writeUE(4)
        if let fixedTiming {
            sps.write(1, count: 1)
            sps.write(0, count: 1); sps.write(0, count: 1); sps.write(0, count: 1); sps.write(0, count: 1)
            sps.write(1, count: 1); sps.write(1, count: 32); sps.write(timeScale, count: 32)
            sps.write(fixedTiming ? 1 : 0, count: 1)
            sps.write(0, count: 1); sps.write(0, count: 1); sps.write(0, count: 1); sps.write(0, count: 1)
        } else { sps.write(0, count: 1) }
        var pps = BitstreamTestWriter()
        pps.writeUE(0); pps.writeUE(0); pps.write(0, count: 1); pps.write(0, count: 1)
        pps.writeUE(0); pps.writeUE(0); pps.writeUE(0); pps.write(0, count: 1); pps.write(0, count: 2)
        pps.writeUE(0); pps.writeUE(0); pps.writeUE(0); pps.write(1, count: 1); pps.write(0, count: 1); pps.write(0, count: 1)
        parameters = [
            BitstreamTestWriter.makeH264NAL(header: 0x67, rbsp: sps.finishRBSP()),
            BitstreamTestWriter.makeH264NAL(header: 0x68, rbsp: pps.finishRBSP()),
        ]
        base = try VideoFormatDescriptionBuilder.make(codec: .h264, parameterSets: parameters)
    }

    func format(primaries: CFString = kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
                transfer: CFString = kCMFormatDescriptionTransferFunction_ITU_R_709_2,
                matrix: CFString = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
                omit: CFString? = nil, alternativeTransfer: Bool = false) throws -> CMFormatDescription {
        var extensions = CMFormatDescriptionGetExtensions(base) as? [String: Any] ?? [:]
        extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] = primaries
        extensions[kCMFormatDescriptionExtension_TransferFunction as String] = transfer
        extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] = matrix
        if let omit { extensions.removeValue(forKey: omit as String) }
        if alternativeTransfer { extensions[kCMFormatDescriptionExtension_AlternativeTransferCharacteristics as String] = 18 }
        var result: CMFormatDescription?
        let size = CMVideoFormatDescriptionGetDimensions(base)
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264,
            width: size.width, height: size.height, extensions: extensions as CFDictionary, formatDescriptionOut: &result)
        guard status == noErr else { throw HLSSourceError.unsupportedMedia }
        return try XCTUnwrap(result)
    }

    func facts(sampleEntry: String?, container: HLSMediaFacts.Container = .fragmentedMP4,
               color: (DemuxColorPrimaries, DemuxColorTransfer, DemuxColorMatrix) = (.bt709, .bt709, .bt709)) throws -> HLSCompatibilityFacts {
        let context = try sourceContext()
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .media(Data()))
        let dimensions = CMVideoFormatDescriptionGetDimensions(base)
        let video = HLSVideoFacts(codec: .h264, profile: 100, scan: .progressive, parameterSetsValidated: true,
            configurationFingerprint: try HLSVideoConfigurationFingerprint.make(codec: .h264, parameterSets: parameters),
            width: dimensions.width, height: dimensions.height, chromaFormat: 1, bitDepth: 8, level: 40,
            tier: .main, frameRate: MediaRational(num: 25, den: 1), videoRange: .sdr,
            colorPrimaries: color.0, colorTransfer: color.1, colorMatrix: color.2, sampleEntry: sampleEntry)
        return .init(source: source, media: [.init(url: context.entryURL, container: container, video: video,
            audio: [], hasUnsupportedTracks: false)], complete: true, inspectedBytes: 32)
    }
}
