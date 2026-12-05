// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore

final class SourceProfilePresentationTests: XCTestCase {
    private let rawURL = "https://user:pass@example.test/list.m3u?token=secret#fragment"

    func testPassiveM3UURLRemovesCredentialsQueryAndFragment() {
        let profile = makeProfile(m3uURL: URL(string: rawURL)!)

        XCTAssertEqual(
            SourceProfileURLPresentation.m3uURL(
                profile: profile,
                protectsAcceptanceValue: false
            ),
            "https://example.test/list.m3u"
        )
    }

    func testAcceptancePassiveM3UURLUsesProtectedCopy() {
        let profile = makeProfile(m3uURL: URL(string: rawURL)!)

        XCTAssertEqual(
            SourceProfileURLPresentation.m3uURL(
                profile: profile,
                protectsAcceptanceValue: true
            ),
            "Protected URL configured"
        )
    }

    #if os(tvOS)
    func testEditorM3UFieldPresentationHidesProtectedValueAndPreservesNormalValue() {
        let protected = SourceProfileEditorM3UFieldPresentation(
            rawValue: rawURL,
            protectsValue: true
        )
        let normal = SourceProfileEditorM3UFieldPresentation(
            rawValue: rawURL,
            protectsValue: false
        )

        XCTAssertTrue(protected.isProtected)
        XCTAssertEqual(protected.displayedValue, "Protected URL configured")
        XCTAssertFalse(protected.displayedValue.contains(rawURL))
        XCTAssertFalse(normal.isProtected)
        XCTAssertEqual(normal.displayedValue, rawURL)
    }
    #endif

    func testValidationMessageCoversAllFiveValidationCasesAndReturnsNilForUnknownErrors() {
        XCTAssertEqual(
            SourceProfileValidationMessage.text(for: SourceProfileValidationError.emptyName),
            "请输入播放列表名称。"
        )
        XCTAssertEqual(
            SourceProfileValidationMessage.text(for: SourceProfileValidationError.invalidURL(field: .m3u)),
            "请输入有效的 M3U 地址。"
        )
        XCTAssertEqual(
            SourceProfileValidationMessage.text(for: SourceProfileValidationError.invalidURL(field: .epg)),
            "请输入有效的 EPG 地址。"
        )
        XCTAssertEqual(
            SourceProfileValidationMessage.text(for: SourceProfileValidationError.unsupportedURL(field: .m3u)),
            "M3U 地址仅支持 HTTP 或 HTTPS。"
        )
        XCTAssertEqual(
            SourceProfileValidationMessage.text(for: SourceProfileValidationError.unsupportedURL(field: .epg)),
            "EPG 地址仅支持 HTTP 或 HTTPS。"
        )
        XCTAssertNil(SourceProfileValidationMessage.text(for: URLError(.badURL)))
    }

    private func makeProfile(m3uURL: URL) -> SourceProfile {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        return SourceProfile(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            name: "Source",
            m3uURL: m3uURL,
            epgURL: URL(string: "https://example.test/epg.xml")!,
            m3uRefreshInterval: .sixHours,
            epgRefreshInterval: .daily,
            m3uStatus: ResourceRefreshStatus(),
            epgStatus: ResourceRefreshStatus(),
            createdAt: now,
            updatedAt: now
        )
    }
}
