// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

/// Verifies compiled app and framework bundle compliance metadata via Bundle APIs
/// without reading repository source files from disk.
final class AppBundleComplianceTests: XCTestCase {
    #if !VPLAYER_MACOS_HEADLESS_TESTS
    func testHostAppBundleDeclaresComplianceAndPlatformInfoPlistKeys() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.vforce.vplayer")
        XCTAssertEqual(info["ITSAppUsesNonExemptEncryption"] as? Bool, false)
        XCTAssertEqual(PlaybackFoundation.contractVersion, 1)
        let version = AppVersionPresentation(bundle: .main)
        XCTAssertEqual(version.shortVersion, info["CFBundleShortVersionString"] as? String)
        XCTAssertNotNil(version.shortVersion)
        XCTAssertNotEqual(version.displayText, "未知")

        #if os(tvOS)
        XCTAssertEqual(VPlayerCore.deploymentTarget, "tvOS 27.0")
        XCTAssertEqual(
            info["BGTaskSchedulerPermittedIdentifiers"] as? [String],
            ["com.vforce.vplayer.refresh"]
        )
        XCTAssertEqual(
            info["TVTopShelfImage"] as? [String: String],
            [
                "TVTopShelfPrimaryImage": "Top Shelf Image",
                "TVTopShelfPrimaryImageWide": "Top Shelf Image Wide",
            ]
        )
        #elseif os(iOS)
        XCTAssertEqual(VPlayerCore.deploymentTarget, "iOS 27.0")
        XCTAssertEqual(
            info["BGTaskSchedulerPermittedIdentifiers"] as? [String],
            ["com.vforce.vplayer.refresh"]
        )
        #elseif os(macOS)
        XCTAssertEqual(VPlayerCore.deploymentTarget, "macOS 27.0")
        #endif
    }
    #endif

    func testCompiledBundlesShipValidPrivacyManifests() throws {
        var checks: [(label: String, bundle: Bundle, expected: [String: Set<String>])] = [
            (
                "VPlayerCore",
                Bundle(for: XMLTVParser.self),
                ["NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"]]
            ),
            (
                "VPlayerPlayback",
                Bundle(for: PlaybackSettingsStore.self),
                [
                    "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
                    "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
                ]
            ),
        ]
        #if !VPLAYER_MACOS_HEADLESS_TESTS
        checks.append((
            "VPlayerApp",
            Bundle.main,
            [
                "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
                "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
            ]
        ))
        #endif

        for (label, bundle, expected) in checks {
            let manifestURL = try XCTUnwrap(
                bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
                "Missing PrivacyInfo.xcprivacy in \(label)"
            )
            let data = try Data(contentsOf: manifestURL)
            let manifest = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                "Invalid PrivacyInfo.xcprivacy in \(label)"
            )
            XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false, label)
            XCTAssertEqual((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.count, 0, label)
            let entries = try XCTUnwrap(
                manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]],
                label
            )
            let actual = Dictionary(uniqueKeysWithValues: try entries.map { entry in
                let category = try XCTUnwrap(entry["NSPrivacyAccessedAPIType"] as? String)
                let reasons = try XCTUnwrap(entry["NSPrivacyAccessedAPITypeReasons"] as? [String])
                return (category, Set(reasons))
            })
            XCTAssertEqual(actual, expected, label)
        }
    }

    func testAppVersionPresentationFormatsMarketingVersionAndBuildNumber() {
        XCTAssertEqual(
            AppVersionPresentation(infoDictionary: [
                "CFBundleShortVersionString": "2.1.5",
                "CFBundleVersion": "1",
            ]).displayText,
            "2.1.5 (1)"
        )
        XCTAssertEqual(
            AppVersionPresentation(infoDictionary: [
                "CFBundleShortVersionString": "2.1.5",
                "CFBundleVersion": "2.1.5",
            ]).displayText,
            "2.1.5"
        )
        XCTAssertEqual(
            AppVersionPresentation(infoDictionary: [
                "CFBundleShortVersionString": " 2.1.5 ",
                "CFBundleVersion": "   ",
            ]).displayText,
            "2.1.5"
        )
        XCTAssertEqual(
            AppVersionPresentation(infoDictionary: [
                "CFBundleVersion": "42",
            ]).displayText,
            "42"
        )
        XCTAssertEqual(
            AppVersionPresentation(infoDictionary: [:]).displayText,
            "未知"
        )
        XCTAssertEqual(
            AppVersionPresentation(infoDictionary: nil).displayText,
            "未知"
        )
    }
}
