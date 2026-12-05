// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class AudioFormatDescriptionTests: XCTestCase {
    func testCheckerUsesOnlyInjectedDecodeFormatIDs() {
        let checker = CoreAudioDecodeCapabilityChecker(
            inventoryLoader: { [kAudioFormatMPEG4AAC, kAudioFormatAC3] }
        )

        XCTAssertTrue(checker.supportsDecoding(formatID: kAudioFormatMPEG4AAC))
        XCTAssertTrue(checker.supportsDecoding(formatID: kAudioFormatAC3))
        XCTAssertFalse(checker.supportsDecoding(formatID: kAudioFormatEnhancedAC3))
        XCTAssertFalse(checker.supportsDecoding(formatID: kAudioFormatLinearPCM))
    }

    func testCheckerCachesTheInstalledDecoderInventory() {
        let loadCount = LockedAudioCapabilityLoadCount()
        let checker = CoreAudioDecodeCapabilityChecker {
            loadCount.increment()
            return [kAudioFormatMPEG4AAC]
        }

        XCTAssertTrue(checker.supportsDecoding(formatID: kAudioFormatMPEG4AAC))
        XCTAssertFalse(checker.supportsDecoding(formatID: kAudioFormatAC3))
        XCTAssertTrue(checker.supportsDecoding(formatID: kAudioFormatMPEG4AAC))
        XCTAssertEqual(loadCount.value, 1)
    }

    func testPCMValidatorRejectsMalformedLinearPCMDescription() throws {
        let validator = PCMOutputFormatValidator()

        XCTAssertTrue(validator.isValidPCMOutput(try makePCMFormat(bits: 32, bytesPerFrame: 8)))
        XCTAssertFalse(validator.isValidPCMOutput(try makePCMFormat(bits: 16, bytesPerFrame: 4)))
    }

    func testBuilderUsesCanonicalSystemFormatWithoutCodecSwitch() throws {
        let format = SystemCompressedAudioFormat(
            profileID: .mpegLayer1,
            codec: .aac,
            formatID: kAudioFormatMPEGLayer1,
            sampleRate: 32_000,
            channelCount: 2,
            framesPerPacket: 384,
            layout: .bitmap(AudioChannelBitmap(rawValue: 3)),
            magicCookie: nil
        )

        let built = try AudioFormatDescriptionBuilder.make(format)
        let stream = try XCTUnwrap(
            CMAudioFormatDescriptionGetStreamBasicDescription(built.description)?.pointee
        )

        XCTAssertEqual(stream.mFormatID, kAudioFormatMPEGLayer1)
        XCTAssertEqual(stream.mSampleRate, 32_000)
        XCTAssertEqual(stream.mChannelsPerFrame, 2)
        XCTAssertEqual(stream.mFramesPerPacket, 384)
        XCTAssertNil(try copiedMagicCookie(built.description))
    }

    func testBuilderPreservesNamedTagBitmapAndDiscreteLayoutSemantics() throws {
        let named51 = try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: .ac3,
            codec: .ac3,
            formatID: kAudioFormatAC3,
            sampleRate: 48_000,
            channelCount: 6,
            framesPerPacket: 1_536,
            layout: .tag(
                kAudioChannelLayoutTag_MPEG_5_1_A,
                equivalentBitmap: AudioChannelBitmap(rawValue: 0x3F)
            ),
            magicCookie: nil
        ))
        let named71 = try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: .eac3,
            codec: .eac3,
            formatID: kAudioFormatEnhancedAC3,
            sampleRate: 48_000,
            channelCount: 8,
            framesPerPacket: 1_536,
            layout: .tag(
                kAudioChannelLayoutTag_MPEG_7_1_A,
                equivalentBitmap: AudioChannelBitmap(rawValue: 0xFF)
            ),
            magicCookie: nil
        ))
        let bitmap = try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: .aacLC,
            codec: .aac,
            formatID: kAudioFormatMPEG4AAC,
            sampleRate: 48_000,
            channelCount: 2,
            framesPerPacket: 1_024,
            layout: .bitmap(AudioChannelBitmap(rawValue: 3)),
            magicCookie: Data([0x11, 0x90])
        ))
        let discrete = try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: .mpegLayer2,
            codec: .mp2,
            formatID: kAudioFormatMPEGLayer2,
            sampleRate: 48_000,
            channelCount: 3,
            framesPerPacket: 1_152,
            layout: .discrete(3),
            magicCookie: nil
        ))

        let named51Layout = try copiedLayout(named51.description)
        XCTAssertEqual(named51Layout.mChannelLayoutTag, kAudioChannelLayoutTag_MPEG_5_1_A)
        XCTAssertEqual(named51Layout.mChannelBitmap.rawValue, 0)
        let named71Layout = try copiedLayout(named71.description)
        XCTAssertEqual(named71Layout.mChannelLayoutTag, kAudioChannelLayoutTag_MPEG_7_1_A)
        XCTAssertEqual(named71Layout.mChannelBitmap.rawValue, 0)
        let bitmapLayout = try copiedLayout(bitmap.description)
        XCTAssertEqual(bitmapLayout.mChannelLayoutTag, kAudioChannelLayoutTag_UseChannelBitmap)
        XCTAssertEqual(bitmapLayout.mChannelBitmap.rawValue, 3)
        let discreteLayout = try copiedLayout(discrete.description)
        XCTAssertEqual(discreteLayout.mChannelLayoutTag, kAudioChannelLayoutTag_DiscreteInOrder | 3)
        XCTAssertEqual(discreteLayout.mChannelBitmap.rawValue, 0)
    }

    func testBuilderRejectsInvalidSampleRateChannelCountAndUnknownBitmapMasks() {
        let valid = SystemCompressedAudioFormat(
            profileID: .aacLC,
            codec: .aac,
            formatID: kAudioFormatMPEG4AAC,
            sampleRate: 48_000,
            channelCount: 2,
            framesPerPacket: 1_024,
            layout: .bitmap(AudioChannelBitmap(rawValue: 3)),
            magicCookie: Data([0x11, 0x90])
        )

        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: 0, channelCount: valid.channelCount,
            framesPerPacket: valid.framesPerPacket, layout: valid.layout,
            magicCookie: valid.magicCookie
        )))
        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: valid.sampleRate, channelCount: 0,
            framesPerPacket: valid.framesPerPacket, layout: .discrete(0),
            magicCookie: valid.magicCookie
        )))
        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: valid.sampleRate, channelCount: 2,
            framesPerPacket: valid.framesPerPacket,
            layout: .bitmap(AudioChannelBitmap(rawValue: 1)), magicCookie: valid.magicCookie
        )))
        // Bit 18 and above are outside CoreAudio's supported 18-bit channel mask.
        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: valid.sampleRate, channelCount: 2,
            framesPerPacket: valid.framesPerPacket,
            layout: .bitmap(AudioChannelBitmap(rawValue: (1 << 18) | 1)),
            magicCookie: valid.magicCookie
        )))
        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: valid.sampleRate, channelCount: 2,
            framesPerPacket: valid.framesPerPacket, layout: .discrete(1),
            magicCookie: valid.magicCookie
        )))
        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: valid.sampleRate, channelCount: 1,
            framesPerPacket: valid.framesPerPacket,
            layout: .tag(
                kAudioChannelLayoutTag_Stereo,
                equivalentBitmap: AudioChannelBitmap(rawValue: 3)
            ),
            magicCookie: valid.magicCookie
        )))
        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: valid.sampleRate, channelCount: 6,
            framesPerPacket: valid.framesPerPacket,
            layout: .tag(
                kAudioChannelLayoutTag_Stereo,
                equivalentBitmap: AudioChannelBitmap(rawValue: 0x3F)
            ),
            magicCookie: valid.magicCookie
        )))
        XCTAssertThrowsError(try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: valid.profileID, codec: valid.codec, formatID: valid.formatID,
            sampleRate: valid.sampleRate, channelCount: 2,
            framesPerPacket: valid.framesPerPacket,
            layout: .tag(
                kAudioChannelLayoutTag_UseChannelBitmap,
                equivalentBitmap: AudioChannelBitmap(rawValue: 3)
            ),
            magicCookie: valid.magicCookie
        )))
    }

    private func makePCMFormat(
        bits: UInt32,
        bytesPerFrame: UInt32
    ) throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked |
                kAudioFormatFlagsNativeEndian,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: 2,
            mBitsPerChannel: bits,
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(description)
    }

    private func copiedLayout(
        _ format: CMAudioFormatDescription
    ) throws -> AudioToolbox.AudioChannelLayout {
        var size = 0
        return try XCTUnwrap(
            CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size)?.pointee
        )
    }

    private func copiedMagicCookie(_ format: CMAudioFormatDescription) throws -> Data? {
        var size = 0
        guard let pointer = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size) else {
            XCTAssertEqual(size, 0)
            return nil
        }
        return Data(bytes: pointer, count: size)
    }
}

private final class LockedAudioCapabilityLoadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
