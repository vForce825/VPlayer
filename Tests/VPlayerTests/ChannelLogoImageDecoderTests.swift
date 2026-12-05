// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import ImageIO
import UniformTypeIdentifiers
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif

final class ChannelLogoImageDecoderTests: XCTestCase {
    func testDimensionPredicateRejectsZeroNegativeOversizedAndOverflowingImages() {
        let decoder = ChannelLogoImageDecoder()

        XCTAssertTrue(decoder.accepts(width: 8_192, height: 2_048))
        XCTAssertFalse(decoder.accepts(width: 0, height: 100))
        XCTAssertFalse(decoder.accepts(width: 100, height: 0))
        XCTAssertFalse(decoder.accepts(width: -1, height: 100))
        XCTAssertFalse(decoder.accepts(width: 8_193, height: 1))
        XCTAssertFalse(decoder.accepts(width: 4_097, height: 4_096))
        XCTAssertFalse(decoder.accepts(width: Int.max, height: 2))
    }

    func testEmptyMalformedAndSVGPayloadsAreRejected() {
        let decoder = ChannelLogoImageDecoder()
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\"><rect width=\"64\" height=\"64\"/></svg>".utf8)

        XCTAssertNil(decoder.decodeThumbnail(from: Data()))
        XCTAssertNil(decoder.decodeThumbnail(from: Data("not-an-image".utf8)))
        XCTAssertNil(decoder.decodeThumbnail(from: svg))
    }

    func testRealOversizedPNGMetadataIsRejectedBeforeThumbnailDecode() throws {
        let decoder = ChannelLogoImageDecoder()
        let axisOversized = try FixtureLoader.data("Images/logo-axis-8193x1.png")
        let pixelOversized = try FixtureLoader.data("Images/logo-pixels-4097x4096.png")

        XCTAssertNil(decoder.decodeThumbnail(from: axisOversized))
        XCTAssertNil(decoder.decodeThumbnail(from: pixelOversized))
    }

    func testValidWideImageIsDownsampledToThumbnailLimit() throws {
        let encoded = try makeEncodedImage(width: 2_048, height: 1, type: .png)

        let decoded = try XCTUnwrap(
            ChannelLogoImageDecoder().decodeThumbnail(from: encoded)
        )

        let cgImage = try XCTUnwrap(decoded.image.logoCGImage)
        XCTAssertEqual(cgImage.width, 1_024)
        XCTAssertEqual(cgImage.height, 1)
        XCTAssertEqual(
            decoded.cost,
            cgImage.bytesPerRow * cgImage.height
        )
    }

    func testSmallImageIsNotUpscaledBeyondNativeDimensions() throws {
        let encoded = try makeEncodedImage(width: 24, height: 12, type: .png)

        let decoded = try XCTUnwrap(
            ChannelLogoImageDecoder().decodeThumbnail(from: encoded)
        )

        let cgImage = try XCTUnwrap(decoded.image.logoCGImage)
        XCTAssertEqual(cgImage.width, 24)
        XCTAssertEqual(cgImage.height, 12)
    }

    func testEXIFOrientationTransformIsAppliedDuringDecode() throws {
        // Orientation 6 = 90° clockwise rotation, swapping 40x20 into 20x40.
        let encoded = try makeEncodedImage(
            width: 40,
            height: 20,
            type: .jpeg,
            properties: [kCGImagePropertyOrientation: 6]
        )

        let decoded = try XCTUnwrap(
            ChannelLogoImageDecoder().decodeThumbnail(from: encoded)
        )

        let cgImage = try XCTUnwrap(decoded.image.logoCGImage)
        XCTAssertEqual(cgImage.width, 20)
        XCTAssertEqual(cgImage.height, 40)
    }

    func testExtensionlessWebPBytesDecodeWhenSupported() throws {
        // Minimal valid lossless 1x1 VP8L WebP bitstream (no filename/MIME hint).
        let webpBytes = try XCTUnwrap(Data(base64Encoded:
            "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA="
        ))

        let decoded = try XCTUnwrap(
            ChannelLogoImageDecoder().decodeThumbnail(from: webpBytes)
        )

        let cgImage = try XCTUnwrap(decoded.image.logoCGImage)
        XCTAssertEqual(cgImage.width, 1)
        XCTAssertEqual(cgImage.height, 1)
    }

    func testOnePixelPNGRemainsDecodable() throws {
        let data = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))

        let decoded = try XCTUnwrap(
            ChannelLogoImageDecoder().decodeThumbnail(from: data)
        )

        let cgImage = try XCTUnwrap(decoded.image.logoCGImage)
        XCTAssertEqual(cgImage.width, 1)
        XCTAssertEqual(cgImage.height, 1)
    }

    private func makeEncodedImage(
        width: Int,
        height: Int,
        type: UTType,
        properties: [CFString: Any]? = nil
    ) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            encoded,
            type.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary?)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return encoded as Data
    }
}
