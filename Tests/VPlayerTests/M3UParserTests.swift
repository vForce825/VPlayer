// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

final class M3UParserTests: XCTestCase {
    private let profileID = UUID(uuidString: "00000000-0000-0000-0000-000000000100")!
    private let sourceURL = URL(string: "https://example.test/lists/custom.m3u")!

    func testAttributesUnknownKeysRelativeURLAndOrder() throws {
        let channels = try M3UParser().parse(
            data: FixtureLoader.data("playlists/attributes.m3u"),
            sourceURL: sourceURL,
            profileID: profileID
        )
        XCTAssertEqual(channels.map(\.displayName), ["五星体育 HD", "东方卫视 4K"])
        XCTAssertEqual(channels[0].tvgID, "五星体育频道")
        XCTAssertEqual(channels[0].attributes["catchup"], "default")
        XCTAssertEqual(channels[1].streamURL.absoluteString, "https://example.test/lists/relative/dongfang4k.ts")
        XCTAssertEqual(channels.map(\.order), [0, 1])
    }

    func testLogoURLsResolveAgainstPlaylistLocation() throws {
        let cases: [(String, String?)] = [
            ("logos/news.png", "https://example.test/lists/logos/news.png"),
            ("../logos/news.png", "https://example.test/logos/news.png"),
            ("/logos/news.png", "https://example.test/logos/news.png"),
            ("//cdn.example.test/news.png", "https://cdn.example.test/news.png"),
            ("https://images.example.test/news.png", "https://images.example.test/news.png"),
            ("", nil)
        ]
        for (value, expected) in cases {
            let playlist = "#EXTM3U\n#EXTINF:-1 tvg-logo=\"\(value)\",新闻\nlive.ts\n"
            let channels = try M3UParser().parse(
                data: Data(playlist.utf8), sourceURL: sourceURL, profileID: profileID
            )
            XCTAssertEqual(channels.first?.logoURL?.absoluteString, expected, value)
        }
    }

    func testLocalPlaylistResolvesRelativeLogoAsFileURL() throws {
        let playlist = "#EXTM3U\n#EXTINF:-1 tvg-logo=\"logos/news.png\",新闻\nhttps://example.test/live\n"
        let channels = try M3UParser().parse(
            data: Data(playlist.utf8),
            sourceURL: URL(fileURLWithPath: "/tmp/list/channels.m3u"), profileID: profileID
        )
        XCTAssertEqual(channels.first?.logoURL, URL(fileURLWithPath: "/tmp/list/logos/news.png"))
    }

    func testDuplicateNormalizedURLKeepsFirstAndUnsupportedSchemesStayVisible() throws {
        let channels = try M3UParser().parse(
            data: FixtureLoader.data("playlists/duplicates-and-schemes.m3u"),
            sourceURL: sourceURL,
            profileID: profileID
        )
        XCTAssertEqual(channels.map(\.displayName), ["First spelling", "UDP visible", "RTP visible"])
        XCTAssertEqual(channels.map { $0.streamURL.scheme!.lowercased() }, ["http", "udp", "rtp"])
        XCTAssertEqual(StreamProtocolPolicy.evaluate(channels[0].streamURL), .allowed)
        XCTAssertEqual(StreamProtocolPolicy.evaluate(channels[1].streamURL), .rejected(.multicastUnsupported))
        XCTAssertEqual(StreamProtocolPolicy.evaluate(channels[2].streamURL), .rejected(.multicastUnsupported))
    }

    func testUTF16BOMAndInvalidDocument() throws {
        var data = Data([0xFF, 0xFE])
        data.append("#EXTM3U\n#EXTINF:-1,测试\nhttps://example.test/live\n".data(using: .utf16LittleEndian)!)
        XCTAssertEqual(try M3UParser().parse(data: data, sourceURL: sourceURL, profileID: profileID).first?.displayName, "测试")
        XCTAssertThrowsError(try M3UParser().parse(
            data: Data("<html>error</html>".utf8), sourceURL: sourceURL, profileID: profileID
        )) { XCTAssertEqual($0 as? M3UParserError, .missingHeader) }
    }

    func testEmptyAndWhitespaceOnlyDocumentsThrowMissingHeader() {
        for payload in [Data(), Data("   \n\t\r\n  ".utf8)] {
            XCTAssertThrowsError(try M3UParser().parse(
                data: payload, sourceURL: sourceURL, profileID: profileID
            )) {
                XCTAssertEqual($0 as? M3UParserError, .missingHeader)
            }
        }
    }

    func testHeaderAttributesSuchAsXTVGURLAreToleratedWithoutFailingParse() throws {
        let playlist = """
            #EXTM3U x-tvg-url="https://epg.example.test/guide.xml" url-tvg="https://backup.example.test/guide.xml" tvg-shift="0"
            #EXTINF:-1 tvg-id="cctv1" tvg-name="" tvg-logo="" group-title="",CCTV-1
            https://example.test/cctv1.m3u8
            """

        let channels = try M3UParser().parse(
            data: Data(playlist.utf8),
            sourceURL: sourceURL,
            profileID: profileID
        )

        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].displayName, "CCTV-1")
        XCTAssertEqual(channels[0].tvgID, "cctv1")
        XCTAssertNil(channels[0].tvgName)
        XCTAssertNil(channels[0].logoURL)
        XCTAssertNil(channels[0].groupTitle)
    }

    func testDuplicateURLDeduplicationPreservesOrderAndAllowsDuplicateDisplayNamesOnDistinctURLs() throws {
        let playlist = """
            #EXTM3U
            #EXTINF:-1,CCTV-1
            HTTPS://Example.Test:443/live/1#primary
            #EXTINF:-1,CCTV-1 Duplicate Default Port
            https://example.test/live/1
            #EXTINF:-1,CCTV-1
            https://example.test/live/backup-1
            """

        let channels = try M3UParser().parse(
            data: Data(playlist.utf8),
            sourceURL: sourceURL,
            profileID: profileID
        )

        XCTAssertEqual(channels.map(\.displayName), ["CCTV-1", "CCTV-1"])
        XCTAssertEqual(channels.map(\.streamURL.absoluteString), [
            "HTTPS://Example.Test:443/live/1#primary",
            "https://example.test/live/backup-1",
        ])
        XCTAssertEqual(channels.map(\.order), [0, 1])
    }

    func testWhitespaceQuotedCommaAndMalformedMetadata() throws {
        let playlist = """

              #EXTM3U
            #EXTINF:-1 TVG-ID = "quoted id" group-title="News, Local" catchup-source=http://catchup.test,  Channel, One
              https://example.test/one
            #EXTINF:-1 malformed-token,
            https://example.test/two
            #EXTINF:-1
            https://example.test/three
            """

        let channels = try M3UParser().parse(
            data: Data(playlist.utf8), sourceURL: sourceURL, profileID: profileID
        )

        XCTAssertEqual(channels.map(\.displayName), ["Channel, One", "Unnamed channel", "Unnamed channel"])
        XCTAssertEqual(channels[0].tvgID, "quoted id")
        XCTAssertEqual(channels[0].groupTitle, "News, Local")
        XCTAssertEqual(channels[0].attributes["catchup-source"], "http://catchup.test")
        XCTAssertTrue(channels[1].attributes.isEmpty)
        XCTAssertTrue(channels[2].attributes.isEmpty)
    }

    func testHeaderWithoutValidEntriesThrowsNoChannels() {
        let playlist = """
            #EXTM3U
            #EXTINF:-1,Missing URL
            # comment instead of a URL
            """

        XCTAssertThrowsError(try M3UParser().parse(
            data: Data(playlist.utf8), sourceURL: sourceURL, profileID: profileID
        )) { XCTAssertEqual($0 as? M3UParserError, .noChannels) }
    }

    func testPlaylistTextDecoderRecognizesSupportedEncodings() throws {
        let decoder = PlaylistTextDecoder()
        XCTAssertEqual(try decoder.decode(Data([0xEF, 0xBB, 0xBF]) + Data("UTF-8".utf8)), "UTF-8")

        var utf16BigEndian = Data([0xFE, 0xFF])
        utf16BigEndian.append("测试".data(using: .utf16BigEndian)!)
        XCTAssertEqual(try decoder.decode(utf16BigEndian), "测试")

        XCTAssertEqual(try decoder.decode(Data([0xD6, 0xD0, 0xCE, 0xC4])), "中文")
        XCTAssertEqual(try decoder.decode(Data([0x63, 0x61, 0x66, 0xE9])), "café")
    }

    func testInvalidStreamURLClearsPendingMetadataWithoutLeakingToBareURL() throws {
        let playlist = """
            #EXTM3U
            #EXTINF:-1 tvg-id="bad",Bad Entry
            http://[invalid
            https://example.test/orphan-bare.ts
            #EXTINF:-1 tvg-id="good",Good Entry
            #EXTVLCOPT:http-user-agent=VPlayerTest
            https://example.test/good.ts
            """

        let channels = try M3UParser().parse(
            data: Data(playlist.utf8),
            sourceURL: sourceURL,
            profileID: profileID
        )

        XCTAssertEqual(channels.map(\.displayName), ["Good Entry"])
        XCTAssertEqual(channels.map(\.tvgID), ["good"])
        XCTAssertEqual(channels.map(\.streamURL.absoluteString), ["https://example.test/good.ts"])
    }

    func testScanAttributesSkipsStrayEqualsAndPreservesAttributesAfterValuelessToken() throws {
        let playlist = """
            #EXTM3U
            #EXTINF:-1 = tvg-id="id-1" group-title="Group One",Channel One
            https://example.test/one
            #EXTINF:-1 =stray valueless-flag tvg-id="id-2" group-title="Group Two",Channel Two
            https://example.test/two
            #EXTINF:-1 malformed-token tvg-id="id-3",Channel Three
            https://example.test/three
            """

        let channels = try M3UParser().parse(
            data: Data(playlist.utf8),
            sourceURL: sourceURL,
            profileID: profileID
        )

        XCTAssertEqual(channels.map(\.tvgID), ["id-1", "id-2", "id-3"])
        XCTAssertEqual(channels.map(\.groupTitle), ["Group One", "Group Two", nil])
    }
}
