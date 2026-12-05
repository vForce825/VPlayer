// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

final class DomainTests: XCTestCase {
    func testSourceURLIdentityPreservesAbsoluteStringBytes() {
        let url = URL(
            string: "https://User:Pass@EXAMPLE.test:443/a%2Fb?sig=A%2BB#x"
        )!
        let differentlySpelledURL = URL(
            string: "https://User:Pass@example.test/a%2Fb?sig=A%2BB#x"
        )!

        XCTAssertEqual(SourceURLIdentity(url: url).rawValue, url.absoluteString)
        XCTAssertNotEqual(
            SourceURLIdentity(url: url),
            SourceURLIdentity(url: differentlySpelledURL)
        )
    }

    func testSourceProfileReturnsURLForRequestedResource() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let playlistURL = URL(string: "https://playlist.example/source.m3u")!
        let epgURL = URL(string: "https://epg.example/source.xml")!
        let profile = SourceProfile(
            id: UUID(),
            name: "Source",
            m3uURL: playlistURL,
            epgURL: epgURL,
            m3uRefreshInterval: .sixHours,
            epgRefreshInterval: .daily,
            m3uStatus: ResourceRefreshStatus(),
            epgStatus: ResourceRefreshStatus(),
            createdAt: now,
            updatedAt: now
        )

        XCTAssertEqual(profile.sourceURL(for: .playlist), playlistURL)
        XCTAssertEqual(profile.sourceURL(for: .epg), epgURL)
    }

    func testSourceInputRequiresNonEmptyNameAndRemoteHTTPURLs() throws {
        let valid = try SourceProfileInput(
            name: "  上海 IPTV  ",
            m3uURLString: "  HTTP://iptv.router/custom.m3u  ",
            epgURLString: "  HTTPS://example.test/epg.xml  ",
            m3uRefreshInterval: .sixHours,
            epgRefreshInterval: .daily
        ).validated()
        XCTAssertEqual(valid.name, "上海 IPTV")
        XCTAssertEqual(valid.m3uURL.scheme?.lowercased(), "http")
        XCTAssertEqual(valid.epgURL.scheme?.lowercased(), "https")

        for blankName in ["", "   \n\t  "] {
            XCTAssertThrowsError(try SourceProfileInput(
                name: blankName,
                m3uURLString: "https://example.test/list.m3u",
                epgURLString: "https://example.test/epg.xml",
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated()) { error in
                XCTAssertEqual(error as? SourceProfileValidationError, .emptyName)
            }
        }

        let m3uCases: [(String, SourceProfileValidationError)] = [
            ("file:///tmp/list.m3u", .unsupportedURL(field: .m3u)),
            ("rtsp://example.test/list.m3u", .unsupportedURL(field: .m3u)),
            ("example.test/list.m3u", .invalidURL(field: .m3u)),
            ("https:///missing-host.m3u", .invalidURL(field: .m3u)),
            ("http://", .invalidURL(field: .m3u)),
            ("", .invalidURL(field: .m3u)),
            ("http://[bad host/list.m3u", .invalidURL(field: .m3u)),
        ]
        for (rawURL, expected) in m3uCases {
            XCTAssertThrowsError(try SourceProfileInput(
                name: "Source",
                m3uURLString: rawURL,
                epgURLString: "https://example.test/epg.xml",
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated(), rawURL) { error in
                XCTAssertEqual(error as? SourceProfileValidationError, expected, rawURL)
            }
        }

        let epgCases: [(String, SourceProfileValidationError)] = [
            ("file:///tmp/epg.xml", .unsupportedURL(field: .epg)),
            ("ftp://example.test/epg.xml", .unsupportedURL(field: .epg)),
            ("example.test/epg.xml", .invalidURL(field: .epg)),
            ("https:///missing-host.xml", .invalidURL(field: .epg)),
            ("https://", .invalidURL(field: .epg)),
            ("   ", .invalidURL(field: .epg)),
        ]
        for (rawURL, expected) in epgCases {
            XCTAssertThrowsError(try SourceProfileInput(
                name: "Source",
                m3uURLString: "https://example.test/list.m3u",
                epgURLString: rawURL,
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated(), rawURL) { error in
                XCTAssertEqual(error as? SourceProfileValidationError, expected, rawURL)
            }
        }
    }

    func testRefreshDueCalculationTreatsNeverSucceededAsDue() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertTrue(RefreshInterval.hourly.isDue(lastSuccessAt: nil, now: now))
        XCTAssertFalse(RefreshInterval.manual.isDue(lastSuccessAt: nil, now: now))
        XCTAssertFalse(RefreshInterval.hourly.isDue(lastSuccessAt: now.addingTimeInterval(-3_599), now: now))
        XCTAssertTrue(RefreshInterval.hourly.isDue(lastSuccessAt: now.addingTimeInterval(-3_600), now: now))
        XCTAssertFalse(RefreshInterval.sixHours.isDue(lastSuccessAt: now.addingTimeInterval(-21_599), now: now))
        XCTAssertTrue(RefreshInterval.sixHours.isDue(lastSuccessAt: now.addingTimeInterval(-21_600), now: now))
        XCTAssertFalse(RefreshInterval.twelveHours.isDue(lastSuccessAt: now.addingTimeInterval(-43_199), now: now))
        XCTAssertTrue(RefreshInterval.twelveHours.isDue(lastSuccessAt: now.addingTimeInterval(-43_200), now: now))
        XCTAssertFalse(RefreshInterval.daily.isDue(lastSuccessAt: now.addingTimeInterval(-86_399), now: now))
        XCTAssertTrue(RefreshInterval.daily.isDue(lastSuccessAt: now.addingTimeInterval(-86_400), now: now))
    }

    func testResourceRefreshStatusCodableRoundTripAndLegacyDefaults() throws {
        let attemptID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let original = ResourceRefreshStatus(
            lastAttemptAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastSuccessAt: Date(timeIntervalSince1970: 1_699_990_000),
            state: .failed,
            errorSummary: "连接超时",
            attemptID: attemptID,
            consecutiveFailureCount: 3
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ResourceRefreshStatus.self, from: encoded)
        XCTAssertEqual(decoded, original)

        let legacyJSON = Data(#"{"state":"succeeded"}"#.utf8)
        let legacy = try JSONDecoder().decode(ResourceRefreshStatus.self, from: legacyJSON)
        XCTAssertEqual(legacy.state, .succeeded)
        XCTAssertNil(legacy.lastAttemptAt)
        XCTAssertNil(legacy.lastSuccessAt)
        XCTAssertNil(legacy.errorSummary)
        XCTAssertNil(legacy.attemptID)
        XCTAssertEqual(legacy.consecutiveFailureCount, 0)
    }

    func testChannelIdentityNormalizesSchemeHostDefaultPortsFragmentsAndIsolatesProfiles() {
        let profileA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let profileB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

        let httpDefault = ChannelIdentity.make(
            profileID: profileA,
            streamURL: URL(string: "HTTP://Example.COM:80/live?a=1#section")!
        )
        let httpNormalized = ChannelIdentity.make(
            profileID: profileA,
            streamURL: URL(string: "http://example.com/live?a=1")!
        )
        XCTAssertEqual(httpDefault, httpNormalized)
        XCTAssertEqual(httpDefault.count, 64)
        XCTAssertTrue(httpDefault.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })

        let httpsDefault = ChannelIdentity.make(
            profileID: profileA,
            streamURL: URL(string: "HTTPS://Example.COM:443/live?a=1#frag")!
        )
        let httpsNormalized = ChannelIdentity.make(
            profileID: profileA,
            streamURL: URL(string: "https://example.com/live?a=1")!
        )
        XCTAssertEqual(httpsDefault, httpsNormalized)
        XCTAssertNotEqual(httpsDefault, httpNormalized)

        XCTAssertNotEqual(httpsNormalized, ChannelIdentity.make(
            profileID: profileA,
            streamURL: URL(string: "https://example.com:8443/live?a=1")!
        ))
        XCTAssertNotEqual(httpNormalized, ChannelIdentity.make(
            profileID: profileA,
            streamURL: URL(string: "http://example.com:443/live?a=1")!
        ))
        XCTAssertNotEqual(httpNormalized, ChannelIdentity.make(
            profileID: profileA,
            streamURL: URL(string: "http://example.com/live?a=2")!
        ))
        XCTAssertNotEqual(httpsNormalized, ChannelIdentity.make(
            profileID: profileB,
            streamURL: URL(string: "https://example.com/live?a=1")!
        ))
    }

    func testChannelPrecomputedIDInitializerPreservesProvidedID() {
        let profileID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let url = URL(string: "https://example.test/live.m3u8")!
        let computed = Channel(
            sourceProfileID: profileID,
            displayName: "Live",
            streamURL: url,
            tvgID: "live",
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 0
        )
        let precomputed = Channel(
            id: computed.id,
            sourceProfileID: profileID,
            displayName: "Live",
            streamURL: url,
            tvgID: "live",
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 0
        )
        XCTAssertEqual(precomputed, computed)
    }

    func testStreamPolicyEvaluatesAllowedMulticastUnsupportedAndMissingSchemes() {
        for allowed in [
            "http://iptv.router/rtp/233.18.204.58:5140",
            "https://cdn.example.test/live.m3u8",
            "HTTP://IPTV.ROUTER/live.ts",
            "HTTPS://CDN.EXAMPLE.TEST/live.m3u8",
        ] {
            XCTAssertEqual(StreamProtocolPolicy.evaluate(URL(string: allowed)!), .allowed, allowed)
        }

        for multicast in [
            "udp://233.18.204.58:5140",
            "rtp://233.18.204.58:5140",
            "UDP://233.18.204.58:5140",
            "RTP://233.18.204.58:5140",
        ] {
            XCTAssertEqual(
                StreamProtocolPolicy.evaluate(URL(string: multicast)!),
                .rejected(.multicastUnsupported),
                multicast
            )
        }
        XCTAssertEqual(ProtocolRejection.multicastUnsupported.userMessage, "首版暂不支持组播地址")

        let unsupportedCases: [(String, String)] = [
            ("rtmp://live.example.test/app/stream", "rtmp"),
            ("rtsp://camera.example.test/live", "rtsp"),
            ("RTSP://camera.example.test/live", "rtsp"),
            ("file:///tmp/channel.ts", "file"),
        ]
        for (rawURL, expectedScheme) in unsupportedCases {
            XCTAssertEqual(
                StreamProtocolPolicy.evaluate(URL(string: rawURL)!),
                .rejected(.unsupportedScheme(expectedScheme)),
                rawURL
            )
            XCTAssertEqual(
                ProtocolRejection.unsupportedScheme(expectedScheme).userMessage,
                "首版暂不支持 \(expectedScheme) 协议"
            )
        }

        let missingSchemeURL = URL(string: "relative/live.ts")!
        XCTAssertEqual(
            StreamProtocolPolicy.evaluate(missingSchemeURL),
            .rejected(.invalidAddress)
        )
        XCTAssertEqual(ProtocolRejection.invalidAddress.userMessage, "播放地址无效")
    }
}
