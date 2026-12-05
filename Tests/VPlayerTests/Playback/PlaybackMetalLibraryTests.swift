// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import Metal
import XCTest
@testable import VPlayerPlayback

final class PlaybackMetalLibraryTests: XCTestCase {
    func testMakeLibraryLoadsPrecompiledPlaybackShadersAndExposesExpectedKernels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        let library = try PlaybackMetalLibrary.makeLibrary(
            device: device,
            bundle: Bundle(for: YADIFNV12Kernel.self)
        )

        for kernelName in [
            "yadifPlane8",
            "yadifPlane16",
            "yadifChroma8",
            "yadifChroma16",
            "scanProbe",
        ] {
            XCTAssertNotNil(
                library.makeFunction(name: kernelName),
                "Missing expected Metal kernel function \(kernelName)"
            )
        }
    }

    func testMakeLibraryThrowsStructuredResourceErrorWhenMetallibIsMissingFromBundle() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        let emptyBundleDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VPlayerEmptyMetalBundle-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: emptyBundleDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyBundleDir) }
        let emptyBundle = try XCTUnwrap(Bundle(url: emptyBundleDir))

        XCTAssertThrowsError(try PlaybackMetalLibrary.makeLibrary(device: device, bundle: emptyBundle)) { error in
            let description = String(reflecting: error)
            XCTAssertTrue(
                description.contains("resourceUnavailable"),
                "Unexpected error: \(description)"
            )
            XCTAssertTrue(
                description.contains("VPlayerPlayback-"),
                "Expected platform-scoped metallib resource name in error: \(description)"
            )
        }
    }
}
