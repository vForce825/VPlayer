// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

final class XMLTVTimeAndIDTests: XCTestCase {
    func testFormerlyCollidingProgrammeFieldsProduceUniqueIDs() throws {
        let xml = """
            <tv>
              <programme channel="a|1784037600" start="20260714150000 Z" stop="20260714160000 Z">
                <title>x</title>
              </programme>
              <programme channel="a" start="20260714140000 Z" stop="20260714150000 Z">
                <title>1784044800|x</title>
              </programme>
            </tv>
            """
        let sink = CollectingTimeIDXMLTVSink()

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("XMLTVTimeAndIDTests-\(UUID().uuidString).xml")
        try Data(xml.utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        XCTAssertEqual(
            try XMLTVParser().parse(fileURL: fileURL, into: sink),
            XMLTVParseSummary(channelCount: 0, programmeCount: 2)
        )
        XCTAssertEqual(sink.programmes.count, 2)
        XCTAssertEqual(Set(sink.programmes.map(\.id)).count, 2)
    }

    func testProgrammeStableIDSeparatesDelimiterCollisionPair() {
        let first = ProgrammeStableID.make(
            channelID: "a|1784037600",
            startEpochSeconds: 1_784_041_200,
            stopEpochSeconds: 1_784_044_800,
            title: "x"
        )
        let second = ProgrammeStableID.make(
            channelID: "a",
            startEpochSeconds: 1_784_037_600,
            stopEpochSeconds: 1_784_041_200,
            title: "1784044800|x"
        )

        XCTAssertNotEqual(first, second)
    }

    func testProgrammeStableIDMatchesVersionOneGoldenVector() {
        XCTAssertEqual(
            ProgrammeStableID.make(
                channelID: "channel|one",
                startEpochSeconds: 1_784_037_600,
                stopEpochSeconds: 1_784_041_200,
                title: "News|Live"
            ),
            "bd5a2fbb334a7ac577e05802e0a12eefb40cc443cd25c57e9151648b8e277d3f"
        )
    }

    func testProgrammeDigestKeyMatchesRawDigestAndRejectsNonLowercaseHex() throws {
        let digest = ProgrammeStableID.makeDigest(
            channelID: "channel|one",
            startEpochSeconds: 1_784_037_600,
            stopEpochSeconds: 1_784_041_200,
            title: "News|Live"
        )
        let hex = ProgrammeStableID.hexString(for: digest)
        let fromDigest = ProgrammeDigestKey(digest: digest)
        let fromHex = try XCTUnwrap(ProgrammeDigestKey(hexString: hex))

        XCTAssertEqual(fromDigest, fromHex)
        XCTAssertEqual(MemoryLayout<ProgrammeDigestKey>.size, 32)
        XCTAssertNil(ProgrammeDigestKey(hexString: hex.uppercased()))
        XCTAssertNil(ProgrammeDigestKey(hexString: "short"))
        XCTAssertNil(ProgrammeDigestKey(hexString: String(repeating: "g", count: 64)))
    }

    func testParsesUTCAndPositiveOffsetAsTheSameInstant() throws {
        XCTAssertEqual(
            try XMLTVTimeParser().parse("20260718150000 Z"),
            try XMLTVTimeParser().parse("20260718230000 +0800")
        )
    }

    func testDefaultsMissingTimezoneToUTCAndRejectsInvalidZone() throws {
        let parser = XMLTVTimeParser()

        XCTAssertEqual(
            try parser.parse("20260718150000"),
            try parser.parse("20260718150000 Z")
        )
        XCTAssertThrowsError(try parser.parse("20260718150000 UTC")) {
            XCTAssertEqual($0 as? XMLTVTimeError, .invalid("20260718150000 UTC"))
        }
    }

    func testStrictTimeParserRejectsInvalidCalendarValuesZonesAndTrailingFields() {
        let parser = XMLTVTimeParser()
        let invalidValues = [
            "20260230000000 +0000",
            "20260229000000 +0000",
            "19000229000000 +0000",
            "20260431000000 +0000",
            "20261301000000 +0000",
            "20260101240000 +0000",
            "20260101235960 +0000",
            "20260101000000 +2460",
            "20260101000000 +0000 trailing",
            "00000101000000 +0000",
            "202601010000",
            "20260101000000 *0800",
            "20260101000000 +08ab",
            "15820229000000 Z",
            "",
        ]

        for raw in invalidValues {
            XCTAssertThrowsError(try parser.parse(raw), raw) {
                XCTAssertEqual($0 as? XMLTVTimeError, .invalid(raw))
            }
        }
    }

    func testStrictTimeParserAcceptsLeapDayOffsetsAndMissingZoneUTC() throws {
        let parser = XMLTVTimeParser()
        let leapDayUTC = try parser.parse("20240229010203 Z")

        XCTAssertEqual(leapDayUTC, try parser.parse("20240229090203 +0800"))
        XCTAssertEqual(leapDayUTC, try parser.parse("20240229010203"))
    }

    func testStrictTimeParserHandlesNegativeOffsetsAndFixedOffsetBoundaries() throws {
        let parser = XMLTVTimeParser()
        let leapDayUTC = try parser.parse("20240229010203 Z")

        XCTAssertEqual(leapDayUTC, try parser.parse("20240228170203 -0800"))
        XCTAssertEqual(leapDayUTC, try parser.parse("20240229010203 -0000"))
        XCTAssertEqual(leapDayUTC, try parser.parse("20240229190203 +1800"))
        XCTAssertEqual(leapDayUTC, try parser.parse("20240228070203 -1800"))
    }

    func testStrictTimeParserRejectsInvalidZoneMinutesAndOutOfRangeFixedOffsets() {
        let parser = XMLTVTimeParser()
        let invalidValues = [
            "20240229010203 +0060",
            "20240229010203 -0060",
            "20240229010203 +1801",
            "20240229010203 -1801",
        ]

        for raw in invalidValues {
            XCTAssertThrowsError(try parser.parse(raw), raw) {
                XCTAssertEqual($0 as? XMLTVTimeError, .invalid(raw))
            }
        }
    }

    func testStrictTimeParserRejectsNonASCIIDigits() {
        let raw = "２０２４０２２９０１０２０３ Z"

        XCTAssertThrowsError(try XMLTVTimeParser().parse(raw)) {
            XCTAssertEqual($0 as? XMLTVTimeError, .invalid(raw))
        }
    }

    func testFastTimeParserMatchesCalendarForModernLeapAndTimezoneBoundaries() throws {
        let parser = XMLTVTimeParser()
        var calendar = Calendar(identifier: .gregorian)
        let samples = [
            "20000229235959 +0000",
            "20240229000000 +0800",
            "20261116091013 +0800",
            "20261231235959 -0500",
            "20270101000000 +1800",
            "20270101000000 -1800",
            "15830101000000 Z",
            "15821015000000 Z",
        ]
        for raw in samples {
            let parsed = try parser.parse(raw)
            let parts = raw.split(separator: " ")
            let stamp = String(parts[0])
            let year = Int(stamp.prefix(4))!
            let month = Int(stamp.dropFirst(4).prefix(2))!
            let day = Int(stamp.dropFirst(6).prefix(2))!
            let hour = Int(stamp.dropFirst(8).prefix(2))!
            let minute = Int(stamp.dropFirst(10).prefix(2))!
            let second = Int(stamp.dropFirst(12).prefix(2))!
            let tzSeconds: Int
            if parts[1] == "Z" {
                tzSeconds = 0
            } else {
                let z = parts[1]
                let sign = z.first == "-" ? -1 : 1
                let zh = Int(z.dropFirst(1).prefix(2))!
                let zm = Int(z.dropFirst(3).prefix(2))!
                tzSeconds = sign * (zh * 3_600 + zm * 60)
            }
            let tz = TimeZone(secondsFromGMT: tzSeconds)!
            calendar.timeZone = tz
            let expected = calendar.date(from: DateComponents(
                timeZone: tz, year: year, month: month, day: day,
                hour: hour, minute: minute, second: second
            ))!
            XCTAssertEqual(parsed, expected, raw)
        }
    }

    func testFallbackParserHandlesNonASCIIWhitespaceAndHistoricalUTF8Buffer() throws {
        let parser = XMLTVTimeParser()
        let modern = try parser.parse("\u{3000}20260718150000 +0800\u{3000}")
        XCTAssertEqual(modern, try parser.parse("20260718070000 Z"))

        let preGregorian = Array("15821015000000 Z".utf8)
        let epochSeconds = try preGregorian.withUnsafeBufferPointer { buffer in
            try parser.parseEpochSeconds(utf8: buffer)
        }
        XCTAssertEqual(
            Date(timeIntervalSince1970: TimeInterval(epochSeconds)),
            try parser.parse("15821015000000 Z")
        )
    }
}

private final class CollectingTimeIDXMLTVSink: XMLTVEventSink {
    private(set) var channels: [EPGChannel] = []
    private(set) var programmes: [Programme] = []

    func accept(channel: EPGChannel) throws {
        channels.append(channel)
    }

    func accept(programme: Programme) throws {
        programmes.append(programme)
    }
}
