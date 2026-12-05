// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

final class XMLTVParserTests: XCTestCase {
    func testStreamsTimezoneAndCrossDayProgramme() throws {
        let sink = CollectingXMLTVSink()
        let summary = try XMLTVParser().parse(fileURL: fixtureURL("epg/timezones.xml"), into: sink)

        XCTAssertEqual(summary, XMLTVParseSummary(channelCount: 1, programmeCount: 1))
        XCTAssertEqual(sink.channels[0].displayNames, ["五星体育频道"])
        XCTAssertEqual(sink.channels[0].iconURL?.absoluteString, "https://img.example/1287.png")
        XCTAssertEqual(sink.programmes[0].stop.timeIntervalSince(sink.programmes[0].start), 5_400)
        XCTAssertEqual(
            sink.programmes[0].id,
            "c1d86e3a130aaca42c323a5121442ba3b69deebdd4f2a35496427435f8830e5d"
        )
        XCTAssertEqual(sink.programmes[0].subtitle, "直播")
        XCTAssertEqual(sink.programmes[0].summary, "跨日节目")
        XCTAssertEqual(sink.programmes[0].categories, ["体育"])
    }

    func testLegalLongDisplayNameParsesAndMatchesWithoutFuzzySignatureExpansion() throws {
        let name = String(repeating: "a", count: 32_768)
        guard !EPGNameNormalizer.isFuzzyMatchEligible(name) else {
            return XCTFail("Do not allocate the old quadratic signature index on the test host")
        }
        let sink = CollectingXMLTVSink()
        let xml = "<tv><channel id=\"long\"><display-name>\(name)</display-name></channel></tv>"
        try withTemporaryXML(xml) {
            XCTAssertEqual(try XMLTVParser().parse(fileURL: $0, into: sink).channelCount, 1)
        }
        XCTAssertEqual(sink.channels.first?.displayNames, [name])
        let channel = Channel(
            sourceProfileID: UUID(), displayName: name,
            streamURL: URL(string: "https://stream.example/live")!,
            tvgID: nil, tvgName: nil, logoURL: nil, groupTitle: nil, attributes: [:], order: 0
        )
        XCTAssertEqual(EPGMatcher.match(channel: channel, epgChannels: sink.channels, manualMapping: nil),
                       .matched(xmltvChannelID: "long", method: .exactName))
    }

    func testMalformedXMLDoesNotEmitACompletedProgramme() throws {
        let sink = CollectingXMLTVSink()

        XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fixtureURL("epg/malformed.xml"), into: sink))
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testMalformedXMLPreservesSystemErrorCodeAndSourcePosition() throws {
        let xml = "<tv>\n<channel id=\"one\"><display-name>News</channel>\n</tv>"
        let systemParser = XMLParser(data: Data(xml.utf8))
        XCTAssertFalse(systemParser.parse())
        let systemError = try XCTUnwrap(systemParser.parserError as NSError?)
        let sink = CollectingXMLTVSink()

        try withTemporaryXML(xml) { fileURL in
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fileURL, into: sink)) { error in
                let shown = String(reflecting: error)
                XCTAssertTrue(shown.contains("NSXMLParserErrorDomain(\(systemError.code))"), shown)
                XCTAssertTrue(shown.contains("line: \(systemParser.lineNumber)"), shown)
                XCTAssertTrue(shown.contains("column: \(systemParser.columnNumber)"), shown)
                XCTAssertTrue(
                    (error as? XMLTVParserError)?.errorDescription?.contains("解析失败") == true
                )
            }
        }
    }

    func testPreservesCDATAInTitleAndDescription() throws {
        let sink = CollectingXMLTVSink()

        XCTAssertEqual(
            try XMLTVParser().parse(fileURL: fixtureURL("epg/cdata.xml"), into: sink),
            XMLTVParseSummary(channelCount: 0, programmeCount: 1)
        )
        XCTAssertEqual(sink.programmes[0].title, "News & Weather")
        XCTAssertEqual(sink.programmes[0].summary, "Clouds < rain & wind")
    }

    func testRejectsEntityDeclarationBeforeAcceptingEvents() throws {
        let sink = CollectingXMLTVSink()

        XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fixtureURL("epg/entity.xml"), into: sink)) {
            XCTAssertEqual($0 as? XMLTVParserError, .entityDeclarationForbidden)
        }
        XCTAssertTrue(sink.channels.isEmpty)
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testRejectsNestingDeeperThanThirtyTwoElements() throws {
        let nestedElements = String(repeating: "<node>", count: 32)
            + String(repeating: "</node>", count: 32)
        let sink = CollectingXMLTVSink()

        try withTemporaryXML("<tv>\(nestedElements)</tv>") { fileURL in
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fileURL, into: sink)) {
                XCTAssertEqual($0 as? XMLTVParserError, .excessiveDepth)
            }
        }
        XCTAssertTrue(sink.channels.isEmpty)
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testRejectsSupportedTextLargerThanOneMiB() throws {
        let oversizedName = String(repeating: "a", count: 1_048_577)
        let sink = CollectingXMLTVSink()

        try withTemporaryXML("<tv><channel id=\"large\"><display-name>\(oversizedName)</display-name></channel></tv>") {
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: $0, into: sink)) {
                XCTAssertEqual($0 as? XMLTVParserError, .excessiveText)
            }
        }
        XCTAssertTrue(sink.channels.isEmpty)
    }

    func testSkipsProgrammeWhoseStopDoesNotFollowStart() throws {
        let xml = """
            <tv><programme channel="one" start="20260718150000 Z" stop="20260718150000 Z">
              <title>Zero duration</title>
            </programme></tv>
            """
        let sink = CollectingXMLTVSink()

        try withTemporaryXML(xml) {
            XCTAssertEqual(
                try XMLTVParser().parse(fileURL: $0, into: sink),
                XMLTVParseSummary(channelCount: 0, programmeCount: 0)
            )
        }
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testInvalidProgrammeDoesNotDiscardFollowingValidProgramme() throws {
        let xml = """
            <tv>
              <programme channel="one" start="20260718150000 +0800" stop="20260718150000 +0800">
                <title>结束</title>
              </programme>
              <programme channel="one" start="20260718150000 +0800" stop="20260718160000 +0800">
                <title>Valid programme</title>
              </programme>
            </tv>
            """
        let sink = CollectingXMLTVSink()

        try withTemporaryXML(xml) {
            XCTAssertEqual(
                try XMLTVParser().parse(fileURL: $0, into: sink),
                XMLTVParseSummary(channelCount: 0, programmeCount: 1)
            )
        }
        XCTAssertEqual(sink.programmes.map(\.title), ["Valid programme"])
    }

    func testInvalidDateProgrammeDoesNotDiscardFollowingValidProgramme() throws {
        let xml = """
            <tv>
              <programme channel="one" start="20260229000000 +0000" stop="20260229010000 +0000">
                <title>Invalid date</title>
              </programme>
              <programme channel="one" start="20260301000000 +0000" stop="20260301010000 +0000">
                <title>Following valid programme</title>
              </programme>
            </tv>
            """
        let sink = CollectingXMLTVSink()

        try withTemporaryXML(xml) {
            XCTAssertEqual(
                try XMLTVParser().parse(fileURL: $0, into: sink),
                XMLTVParseSummary(channelCount: 0, programmeCount: 1)
            )
        }
        XCTAssertEqual(sink.programmes.map(\.title), ["Following valid programme"])
    }

    func testPreservesProgrammeSinkError() throws {
        let xml = """
            <tv><programme channel="one" start="20260718150000 Z" stop="20260718160000 Z">
              <title>Sink failure</title>
            </programme></tv>
            """
        let sink = ProgrammeFailingXMLTVSink()

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: $0, into: sink)) {
                XCTAssertEqual($0 as? XMLTVTimeError, .invalid("programme sink failure"))
            }
        }
    }

    func testPreservesBuiltInEntityTextWithoutTreatingItAsADeclaration() throws {
        let xml = """
            <tv><programme channel="one" start="20260718150000 Z" stop="20260718160000 Z">
              <title>News &amp; Weather</title>
            </programme></tv>
            """
        let sink = CollectingXMLTVSink()

        try withTemporaryXML(xml) {
            XCTAssertNoThrow(try XMLTVParser().parse(fileURL: $0, into: sink))
        }
        XCTAssertEqual(sink.programmes.map(\.title), ["News & Weather"])
    }

    func testAllowsRawEventCountsAtExactLimits() throws {
        let xml = """
            <tv>
              <channel id="one"><display-name>One</display-name></channel>
              <channel id="two"><display-name>Two</display-name></channel>
              <programme channel="one" start="20260718150000 Z" stop="20260718160000 Z"><title>First</title></programme>
              <programme channel="one" start="20260718160000 Z" stop="20260718170000 Z"><title>Second</title></programme>
              <programme channel="two" start="20260718170000 Z" stop="20260718180000 Z"><title>Third</title></programme>
            </tv>
            """
        let sink = CollectingXMLTVSink()
        let limits = XMLTVParseLimits(
            maximumChannels: 2,
            maximumProgrammes: 3,
            maximumEvents: 5,
            maximumDepth: 32,
            maximumTextBytes: 1_048_576
        )

        try withTemporaryXML(xml) {
            XCTAssertEqual(
                try XMLTVParser().parse(fileURL: $0, into: sink, limits: limits),
                XMLTVParseSummary(channelCount: 2, programmeCount: 3)
            )
        }
        XCTAssertEqual(sink.channels.map(\.id), ["one", "two"])
        XCTAssertEqual(sink.programmes.map(\.title), ["First", "Second", "Third"])
    }

    func testRejectsThirdRawChannelWithoutHittingCombinedLimit() throws {
        let xml = """
            <tv>
              <channel id="one"><display-name>One</display-name></channel>
              <channel id="two"><display-name>Two</display-name></channel>
              <channel id="three"><display-name>Three</display-name></channel>
            </tv>
            """
        let sink = CollectingXMLTVSink()
        let limits = XMLTVParseLimits(
            maximumChannels: 2,
            maximumProgrammes: 5,
            maximumEvents: 10,
            maximumDepth: 32,
            maximumTextBytes: 1_048_576
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: $0, into: sink, limits: limits)) {
                XCTAssertEqual($0 as? XMLTVParserError, .excessiveChannels)
            }
        }
        XCTAssertEqual(sink.channels.map(\.id), ["one", "two"])
    }

    func testRejectsFourthRawProgrammeWithoutHittingCombinedLimit() throws {
        let xml = """
            <tv>
              <programme channel="one" start="20260718150000 Z" stop="20260718160000 Z"><title>First</title></programme>
              <programme channel="one" start="20260718160000 Z" stop="20260718170000 Z"><title>Second</title></programme>
              <programme channel="one" start="20260718170000 Z" stop="20260718180000 Z"><title>Third</title></programme>
              <programme channel="one" start="20260718180000 Z" stop="20260718190000 Z"><title>Fourth</title></programme>
            </tv>
            """
        let sink = CollectingXMLTVSink()
        let limits = XMLTVParseLimits(
            maximumChannels: 5,
            maximumProgrammes: 3,
            maximumEvents: 10,
            maximumDepth: 32,
            maximumTextBytes: 1_048_576
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: $0, into: sink, limits: limits)) {
                XCTAssertEqual($0 as? XMLTVParserError, .excessiveProgrammes)
            }
        }
        XCTAssertEqual(sink.programmes.map(\.title), ["First", "Second", "Third"])
    }

    func testRejectsSixthMixedRawEventWithoutHittingPerTypeLimits() throws {
        let xml = """
            <tv>
              <channel id="one"><display-name>One</display-name></channel>
              <channel id="two"><display-name>Two</display-name></channel>
              <channel id="three"><display-name>Three</display-name></channel>
              <programme channel="one" start="20260718150000 Z" stop="20260718160000 Z"><title>First</title></programme>
              <programme channel="two" start="20260718160000 Z" stop="20260718170000 Z"><title>Second</title></programme>
              <programme channel="three" start="20260718170000 Z" stop="20260718180000 Z"><title>Third</title></programme>
            </tv>
            """
        let sink = CollectingXMLTVSink()
        let limits = XMLTVParseLimits(
            maximumChannels: 5,
            maximumProgrammes: 5,
            maximumEvents: 5,
            maximumDepth: 32,
            maximumTextBytes: 1_048_576
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: $0, into: sink, limits: limits)) {
                XCTAssertEqual($0 as? XMLTVParserError, .excessiveEvents)
            }
        }
        XCTAssertEqual(sink.channels.map(\.id), ["one", "two", "three"])
        XCTAssertEqual(sink.programmes.map(\.title), ["First", "Second"])
    }

    func testInvalidProgrammesStillConsumeRawProgrammeQuota() throws {
        let xml = """
            <tv>
              <programme channel="one" start="invalid" stop="invalid"><title>Invalid one</title></programme>
              <programme channel="one" start="invalid" stop="invalid"><title>Invalid two</title></programme>
              <programme channel="one" start="invalid" stop="invalid"><title>Invalid three</title></programme>
              <programme channel="one" start="invalid" stop="invalid"><title>Invalid four</title></programme>
            </tv>
            """
        let sink = CollectingXMLTVSink()
        let limits = XMLTVParseLimits(
            maximumChannels: 5,
            maximumProgrammes: 3,
            maximumEvents: 10,
            maximumDepth: 32,
            maximumTextBytes: 1_048_576
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: $0, into: sink, limits: limits)) {
                XCTAssertEqual($0 as? XMLTVParserError, .excessiveProgrammes)
            }
        }
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testChecksCancellationAtUnknownEmptyElementStart() throws {
        let xml = "<tv><x/></tv>"
        let sink = CollectingXMLTVSink()
        let cancellationProbe = CancellationProbe(cancellationCall: 2)

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(
                try XMLTVParser().parse(
                    fileURL: $0,
                    into: sink,
                    cancellationCheck: { try cancellationProbe.check() }
                )
            ) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        XCTAssertEqual(cancellationProbe.callCount, 2)
        XCTAssertTrue(sink.channels.isEmpty)
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testChecksCancellationAtChannelStartBeforeParserStateMutation() throws {
        let xml = "<tv><channel id=\"sentinel\"><display-name><![CDATA[Sentinel]]></display-name></channel><channel id=\"target\"/></tv>"
        let cancellationProbe = ArmedCancellationProbe()
        let sink = ArmingXMLTVSink(
            cancellationProbe: cancellationProbe,
            ignoringNextChecksAfterSentinel: 0
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(
                try XMLTVParser().parse(
                    fileURL: $0,
                    into: sink,
                    cancellationCheck: { try cancellationProbe.check() }
                )
            ) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        XCTAssertEqual(cancellationProbe.checksAfterArming, 1)
        XCTAssertTrue(cancellationProbe.didThrow)
        XCTAssertEqual(sink.channelIDs, ["sentinel"])
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testChecksCancellationAtProgrammeStartBeforeParserStateMutation() throws {
        let xml = "<tv><channel id=\"sentinel\"><display-name><![CDATA[Sentinel]]></display-name></channel><programme/></tv>"
        let cancellationProbe = ArmedCancellationProbe()
        let sink = ArmingXMLTVSink(
            cancellationProbe: cancellationProbe,
            ignoringNextChecksAfterSentinel: 0
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(
                try XMLTVParser().parse(
                    fileURL: $0,
                    into: sink,
                    cancellationCheck: { try cancellationProbe.check() }
                )
            ) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        XCTAssertEqual(cancellationProbe.checksAfterArming, 1)
        XCTAssertTrue(cancellationProbe.didThrow)
        XCTAssertEqual(sink.channelIDs, ["sentinel"])
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testChecksCancellationImmediatelyBeforeChannelSinkAccept() throws {
        let xml = "<tv><channel id=\"sentinel\"><display-name><![CDATA[Sentinel]]></display-name></channel><channel id=\"target\"><display-name><![CDATA[Target]]></display-name></channel></tv>"
        let cancellationProbe = ArmedCancellationProbe()
        let sink = ArmingXMLTVSink(
            cancellationProbe: cancellationProbe,
            ignoringNextChecksAfterSentinel: 3
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(
                try XMLTVParser().parse(
                    fileURL: $0,
                    into: sink,
                    cancellationCheck: { try cancellationProbe.check() }
                )
            ) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        XCTAssertEqual(cancellationProbe.checksAfterArming, 4)
        XCTAssertTrue(cancellationProbe.didThrow)
        XCTAssertEqual(sink.channelIDs, ["sentinel"])
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testChecksCancellationImmediatelyBeforeProgrammeSinkAccept() throws {
        let xml = "<tv><channel id=\"sentinel\"><display-name><![CDATA[Sentinel]]></display-name></channel><programme channel=\"sentinel\" start=\"20260718150000 Z\" stop=\"20260718160000 Z\"><title><![CDATA[Target]]></title></programme></tv>"
        let cancellationProbe = ArmedCancellationProbe()
        let sink = ArmingXMLTVSink(
            cancellationProbe: cancellationProbe,
            ignoringNextChecksAfterSentinel: 3
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(
                try XMLTVParser().parse(
                    fileURL: $0,
                    into: sink,
                    cancellationCheck: { try cancellationProbe.check() }
                )
            ) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        XCTAssertEqual(cancellationProbe.checksAfterArming, 4)
        XCTAssertTrue(cancellationProbe.didThrow)
        XCTAssertEqual(sink.channelIDs, ["sentinel"])
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testChecksCancellationDuringPlainTextWithoutDependingOnCallbackPartition() throws {
        let xml = "<tv><channel id=\"one\"><display-name>One</display-name></channel><channel id=\"\"><display-name>Two</display-name></channel><channel id=\"three\"><display-name>Three</display-name></channel></tv>"
        let cancellationProbe = ArmedCancellationProbe()
        let sink = ArmingXMLTVSink(
            cancellationProbe: cancellationProbe,
            ignoringNextChecksAfterSentinel: 2
        )

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(
                try XMLTVParser().parse(
                    fileURL: $0,
                    into: sink,
                    cancellationCheck: { try cancellationProbe.check() }
                )
            ) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        XCTAssertEqual(sink.channelIDs, ["one"])
        XCTAssertLessThan(sink.channelIDs.count, 3)
    }

    func testChecksCancellationAtStartOfCDATAAndStopsBeforeLaterEvents() throws {
        let xml = "<tv><channel id=\"one\"><display-name><![CDATA[One]]></display-name></channel><channel id=\"two\"><display-name><![CDATA[Two]]></display-name></channel><channel id=\"three\"><display-name><![CDATA[Three]]></display-name></channel></tv>"
        let sink = CollectingXMLTVSink()
        let cancellationProbe = CancellationProbe(cancellationCall: 8)

        try withTemporaryXML(xml) {
            XCTAssertThrowsError(
                try XMLTVParser().parse(
                    fileURL: $0,
                    into: sink,
                    cancellationCheck: { try cancellationProbe.check() }
                )
            ) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        XCTAssertEqual(cancellationProbe.callCount, 8)
        XCTAssertEqual(sink.channels.map(\.id), ["one"])
        XCTAssertLessThan(sink.channels.count, 3)
    }

    func testRejectsNonFileURLWithoutPerformingNetworkIO() {
        let sink = CollectingXMLTVSink()
        let remoteURL = URL(string: "https://example.test/epg.xml")!

        XCTAssertThrowsError(try XMLTVParser().parse(fileURL: remoteURL, into: sink)) { error in
            XCTAssertEqual(error as? XMLTVParserError, .malformed)
        }
        XCTAssertTrue(sink.channels.isEmpty)
        XCTAssertTrue(sink.programmes.isEmpty)
    }

    func testRejectsMissingFileURLAsMalformed() {
        let sink = CollectingXMLTVSink()
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("XMLTVParserTests-missing-\(UUID().uuidString).xml")

        XCTAssertThrowsError(try XMLTVParser().parse(fileURL: missingURL, into: sink)) { error in
            XCTAssertEqual(error as? XMLTVParserError, .malformed)
        }
        XCTAssertNil(XMLTVParserError.malformed.errorDescription)
    }

    func testUTF8ScannerPrunesHistoricalBackfillWhilePreservingSummaryCoverageAndActiveMetadata() throws {
        let cutoff = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-18T10:00:00Z"))
        var batches: [EPGPersistenceBatch] = []
        let sink = EPGPersistenceSink(
            batchSize: 2,
            minimumRetainedProgrammeStop: cutoff,
            cancellationCheck: {},
            persistBatch: { batches.append($0) }
        )

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!-- comment before root -->
        <tv>
          <channel id="ch-1">
            <display-name lang="zh">综合 &amp; 高清</display-name>
            <icon src="https://images.example/ch1.png"/>
          </channel>
          <programme start="20260715080000 +0000" stop="20260715090000 +0000" channel="ch-1">
            <title>三天前节目</title>
            <sub-title>不应入库</sub-title>
            <desc><![CDATA[历史回看简介 & 详情]]></desc>
            <category>历史</category>
          </programme>
          <programme start="20260715080000 +0000" stop="20260715090000 +0000" channel="ch-1">
            <title>三天前节目</title>
            <desc>重复的历史条目也只计数一次</desc>
          </programme>
          <programme start="20260718093000 +0000" stop="20260718103000 +0000" channel="ch-1">
            <title>&#x4ECA;&#x65E5;直播 &amp; 访谈</title>
            <sub-title>第一集</sub-title>
            <desc><![CDATA[正在播出内容]]></desc>
            <category>新闻</category>
          </programme>
        </tv>
        """

        try withTemporaryXML(xml) { fileURL in
            let parseSummary = try XMLTVParser().parse(fileURL: fileURL, into: sink)
            try sink.finish()
            XCTAssertEqual(parseSummary.channelCount, 1)
            XCTAssertEqual(parseSummary.programmeCount, 3)
        }

        let summary = sink.acceptedSummary
        XCTAssertEqual(summary.channelCount, 1)
        XCTAssertEqual(summary.programmeCount, 2)
        XCTAssertEqual(summary.coverageEnd, ISO8601DateFormatter().date(from: "2026-07-18T10:30:00Z"))

        let persistedChannels = batches.flatMap(\.channels)
        let persistedProgrammes = batches.flatMap(\.programmes)
        XCTAssertEqual(persistedChannels.map(\.displayNames), [["综合 & 高清"]])
        XCTAssertEqual(persistedProgrammes.count, 1)
        XCTAssertEqual(persistedProgrammes.first?.title, "今日直播 & 访谈")
        XCTAssertEqual(persistedProgrammes.first?.subtitle, "第一集")
        XCTAssertEqual(persistedProgrammes.first?.summary, "正在播出内容")
        XCTAssertEqual(persistedProgrammes.first?.categories, ["新闻"])
    }

    func testUTF8ScannerHandlesSingleQuoteDeclarationBOMEntitiesLineEndingsAndTrailingMisc() throws {
        let xml = "<?xml version='1.0' encoding='utf-8'?>\r\n"
            + "<?xml-stylesheet type='text/xsl' href='epg.xsl'?>\r\n"
            + "<tv>\r\n"
            + "  <channel id='频道&amp;1\t'>\r\n"
            + "    <display-name>\u{3000}综合 &lt;HD&gt; &quot;1&quot; &apos;台&apos;&#33;\u{3000}</display-name>\r\n"
            + "    <icon src='https://img.example/a.png?x=1&amp;y=2'/>\r\n"
            + "  </channel>\r\n"
            + "  <programme channel='频道&amp;1\n' start='20260718150000&#32;Z' stop='20260718160000 Z'>\r\n"
            + "    <icon src='https://img.example/show.png'/>\r\n"
            + "    <title>\u{3000}&#20013;&#x6587;&#x1F4FA;\r\n第二行\r第三行\u{3000}</title>\r\n"
            + "    <sub-title>  </sub-title>\r\n"
            + "    <desc>Line1\r\nLine2\rLine3</desc>\r\n"
            + "    <category>综合</category>\r\n"
            + "    <category>  </category>\r\n"
            + "    <credits><actor>Ignored &amp; Text</actor></credits>\r\n"
            + "    <?pi inside?>\r\n"
            + "    <!-- inline comment -->\r\n"
            + "  </programme>\r\n"
            + "</tv>\r\n"
            + "<!-- trailing comment -->\r\n"
            + "<?trailing-pi ok?>\r\n"

        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(xml.utf8))
        let sink = CollectingXMLTVSink()

        try withTemporaryData(data) { fileURL in
            let summary = try XMLTVParser().parse(fileURL: fileURL, into: sink)
            XCTAssertEqual(summary, XMLTVParseSummary(channelCount: 1, programmeCount: 1))
        }

        XCTAssertEqual(sink.channels.count, 1)
        XCTAssertEqual(sink.channels[0].id, "频道&1")
        XCTAssertEqual(sink.channels[0].displayNames, ["综合 <HD> \"1\" '台'!"])
        XCTAssertEqual(sink.channels[0].iconURL?.absoluteString, "https://img.example/a.png?x=1&y=2")
        XCTAssertEqual(sink.programmes.count, 1)
        XCTAssertEqual(sink.programmes[0].xmltvChannelID, "频道&1")
        XCTAssertEqual(sink.programmes[0].title, "中文📺\n第二行\n第三行")
        XCTAssertNil(sink.programmes[0].subtitle)
        XCTAssertEqual(sink.programmes[0].summary, "Line1\nLine2\nLine3")
        XCTAssertEqual(sink.programmes[0].categories, ["综合"])
    }

    func testUTF8ScannerRejectsEmptyChannelAndSyntaxViolationsViaDiagnosticFallback() throws {
        let malformedDocuments = [
            "<tv><channel id=\"\"><display-name>Missing ID</display-name></channel></tv>",
            "<tv><channel id=\"no-name\"></channel></tv>",
        ]
        for xml in malformedDocuments {
            let sink = CollectingXMLTVSink()
            try withTemporaryXML(xml) { fileURL in
                XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fileURL, into: sink), xml) {
                    XCTAssertEqual($0 as? XMLTVParserError, .malformed)
                }
            }
        }

        let unknownEntityXML = "<tv><channel id=\"a\"><display-name>&unknown;</display-name></channel></tv>"
        try withTemporaryXML(unknownEntityXML) { fileURL in
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fileURL, into: CollectingXMLTVSink())) {
                XCTAssertEqual($0 as? XMLTVParserError, .entityDeclarationForbidden)
            }
        }

        let syntaxErrors = [
            "",
            "<tv><channel id=\"a\" id=\"b\"><display-name>Dup</display-name></channel></tv>",
            "<tv><!-- bad -- comment --></tv>",
            "<tv><channel id=\"a\"><display-name>bad]]>text</display-name></channel></tv>",
            "<tv><channel id=\"a\"><display-name>&#x110000;</display-name></channel></tv>",
            "<tv><channel id=\"a\"><display-name>&#0;</display-name></channel></tv>",
            "<tv><channel id=\"a\"><display-name>a</display-name></channel></tv><extra/>",
        ]
        for xml in syntaxErrors {
            let sink = CollectingXMLTVSink()
            try withTemporaryXML(xml) { fileURL in
                XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fileURL, into: sink), xml) { error in
                    guard case XMLTVParserError.parserFailure = error else {
                        return XCTFail("Expected parserFailure for \(xml), got \(error)")
                    }
                }
            }
        }
    }

    func testUTF8ScannerEnforcesTextLimitOnSkippedHistoricalMetadata() throws {
        let cutoff = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-18T10:00:00Z"))
        let sink = EPGPersistenceSink(
            minimumRetainedProgrammeStop: cutoff,
            cancellationCheck: {},
            persistBatch: { _ in }
        )
        let limits = XMLTVParseLimits(
            maximumChannels: 10,
            maximumProgrammes: 10,
            maximumEvents: 20,
            maximumDepth: 32,
            maximumTextBytes: 16
        )
        let xml = """
            <tv>
              <programme channel="ch-1" start="20260715080000 Z" stop="20260715090000 Z">
                <title>Old</title>
                <desc>1234567890&amp;1234567890</desc>
              </programme>
            </tv>
            """

        try withTemporaryXML(xml) { fileURL in
            XCTAssertThrowsError(try XMLTVParser().parse(fileURL: fileURL, into: sink, limits: limits)) {
                XCTAssertEqual($0 as? XMLTVParserError, .excessiveText)
            }
        }
    }

    func testFoundationFallbackParsesUTF16AndNonUTF8DeclaredDocumentsWithPruningAndLimits() throws {
        let cutoff = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-18T10:00:00Z"))
        var batches: [EPGPersistenceBatch] = []
        let sink = EPGPersistenceSink(
            batchSize: 2,
            minimumRetainedProgrammeStop: cutoff,
            cancellationCheck: {},
            persistBatch: { batches.append($0) }
        )
        let xml = """
        <?xml version="1.0" encoding="UTF-16"?>
        <tv>
          <channel id="utf16-ch">
            <display-name>  UTF16 综合  </display-name>
            <icon src="https://images.example/utf16.png"/>
          </channel>
          <programme channel="utf16-ch" start="20260715080000 Z" stop="20260715090000 Z">
            <title>历史归档节目</title>
            <sub-title>旧副标题</sub-title>
            <desc><![CDATA[历史详情]]></desc>
            <category>历史</category>
          </programme>
          <programme channel="utf16-ch" start="20260718093000 Z" stop="20260718093000 Z">
            <title>无效零时长节目</title>
          </programme>
          <programme channel="utf16-ch" start="20260718093000 Z" stop="20260718103000 Z">
            <icon src="https://images.example/live.png"/>
            <title>UTF16 直播</title>
            <sub-title>第一期</sub-title>
            <desc><![CDATA[正在播出 & 详情]]></desc>
            <category>新闻</category>
            <category>  </category>
          </programme>
        </tv>
        """
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(try XCTUnwrap(xml.data(using: .utf16LittleEndian)))

        try withTemporaryData(utf16Data) { fileURL in
            let parseSummary = try XMLTVParser().parse(fileURL: fileURL, into: sink)
            try sink.finish()
            XCTAssertEqual(parseSummary, XMLTVParseSummary(channelCount: 1, programmeCount: 2))
        }

        XCTAssertEqual(sink.acceptedSummary.channelCount, 1)
        XCTAssertEqual(sink.acceptedSummary.programmeCount, 2)
        let persistedChannels = batches.flatMap(\.channels)
        let persistedProgrammes = batches.flatMap(\.programmes)
        XCTAssertEqual(persistedChannels.map(\.id), ["utf16-ch"])
        XCTAssertEqual(persistedChannels.first?.displayNames, ["UTF16 综合"])
        XCTAssertEqual(persistedChannels.first?.iconURL?.absoluteString, "https://images.example/utf16.png")
        XCTAssertEqual(persistedProgrammes.map(\.title), ["UTF16 直播"])
        XCTAssertEqual(persistedProgrammes.first?.subtitle, "第一期")
        XCTAssertEqual(persistedProgrammes.first?.summary, "正在播出 & 详情")
        XCTAssertEqual(persistedProgrammes.first?.categories, ["新闻"])
    }

    func testFoundationFallbackEnforcesLimitsMalformedChannelsCancellationAndSinkErrors() throws {
        let latin1Header = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>\n"

        // Excessive depth
        try withTemporaryXML(latin1Header + "<tv><a><b><c/></b></a></tv>") { fileURL in
            let limits = XMLTVParseLimits(
                maximumChannels: 5, maximumProgrammes: 5, maximumEvents: 10,
                maximumDepth: 3, maximumTextBytes: 128
            )
            XCTAssertThrowsError(try XMLTVParser().parse(
                fileURL: fileURL, into: CollectingXMLTVSink(), limits: limits
            )) { XCTAssertEqual($0 as? XMLTVParserError, .excessiveDepth) }
        }

        // Excessive channels, programmes, combined events, and text bytes
        let limitCases: [(String, XMLTVParseLimits, XMLTVParserError)] = [
            (
                latin1Header + "<tv><channel id=\"1\"><display-name>A</display-name></channel><channel id=\"2\"><display-name>B</display-name></channel></tv>",
                XMLTVParseLimits(maximumChannels: 1, maximumProgrammes: 5, maximumEvents: 5, maximumDepth: 16, maximumTextBytes: 128),
                .excessiveChannels
            ),
            (
                latin1Header + "<tv><programme channel=\"1\" start=\"20260718150000 Z\" stop=\"20260718160000 Z\"><title>A</title></programme><programme channel=\"1\" start=\"20260718160000 Z\" stop=\"20260718170000 Z\"><title>B</title></programme></tv>",
                XMLTVParseLimits(maximumChannels: 5, maximumProgrammes: 1, maximumEvents: 5, maximumDepth: 16, maximumTextBytes: 128),
                .excessiveProgrammes
            ),
            (
                latin1Header + "<tv><channel id=\"1\"><display-name>A</display-name></channel><programme channel=\"1\" start=\"20260718150000 Z\" stop=\"20260718160000 Z\"><title>B</title></programme></tv>",
                XMLTVParseLimits(maximumChannels: 5, maximumProgrammes: 5, maximumEvents: 1, maximumDepth: 16, maximumTextBytes: 128),
                .excessiveEvents
            ),
            (
                latin1Header + "<tv><channel id=\"1\"><display-name>123456789</display-name></channel></tv>",
                XMLTVParseLimits(maximumChannels: 5, maximumProgrammes: 5, maximumEvents: 5, maximumDepth: 16, maximumTextBytes: 4),
                .excessiveText
            ),
            (
                latin1Header + "<tv><channel id=\"\"><display-name>NoID</display-name></channel></tv>",
                .production,
                .malformed
            ),
        ]
        for (xml, limits, expected) in limitCases {
            try withTemporaryXML(xml) { fileURL in
                XCTAssertThrowsError(try XMLTVParser().parse(
                    fileURL: fileURL, into: CollectingXMLTVSink(), limits: limits
                ), xml) {
                    XCTAssertEqual($0 as? XMLTVParserError, expected)
                }
            }
        }

        // Cancellation and sink failure in Foundation fallback
        let validLatin1 = latin1Header + "<tv><channel id=\"1\"><display-name>One</display-name></channel><programme channel=\"1\" start=\"20260718150000 Z\" stop=\"20260718160000 Z\"><title>Show</title></programme></tv>"
        try withTemporaryXML(validLatin1) { fileURL in
            let probe = CancellationProbe(cancellationCall: 2)
            XCTAssertThrowsError(try XMLTVParser().parse(
                fileURL: fileURL,
                into: CollectingXMLTVSink(),
                cancellationCheck: { try probe.check() }
            )) { XCTAssertTrue($0 is CancellationError) }

            XCTAssertThrowsError(try XMLTVParser().parse(
                fileURL: fileURL,
                into: ProgrammeFailingXMLTVSink()
            )) { XCTAssertEqual($0 as? XMLTVTimeError, .invalid("programme sink failure")) }
        }
    }

    private func fixtureURL(_ relativePath: String) -> URL {
        let parts = relativePath.split(separator: "/").map(String.init)
        let filename = parts.last!
        let directory = parts.dropLast().joined(separator: "/")
        return Bundle(for: Self.self).url(
            forResource: filename,
            withExtension: nil,
            subdirectory: directory
        )!
    }

    private func withTemporaryXML(_ xml: String, perform: (URL) throws -> Void) throws {
        try withTemporaryData(Data(xml.utf8), perform: perform)
    }

    private func withTemporaryData(_ data: Data, perform: (URL) throws -> Void) throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("XMLTVParserTests-\(UUID().uuidString).xml")
        try data.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try perform(fileURL)
    }
}

private final class ArmedCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var checksToIgnoreAfterArming: Int?
    private var storedChecksAfterArming = 0
    private var storedDidThrow = false

    var checksAfterArming: Int {
        lock.withLock { storedChecksAfterArming }
    }

    var didThrow: Bool {
        lock.withLock { storedDidThrow }
    }

    func arm(ignoringNextChecks count: Int) {
        precondition(count >= 0)
        lock.withLock {
            guard checksToIgnoreAfterArming == nil else { return }
            checksToIgnoreAfterArming = count
        }
    }

    func check() throws {
        let shouldCancel = lock.withLock {
            guard let remainingChecks = checksToIgnoreAfterArming else {
                return false
            }
            storedChecksAfterArming += 1
            guard remainingChecks == 0 else {
                checksToIgnoreAfterArming = remainingChecks - 1
                return false
            }
            storedDidThrow = true
            return true
        }
        if shouldCancel {
            throw CancellationError()
        }
    }
}

private final class ArmingXMLTVSink: XMLTVEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private let cancellationProbe: ArmedCancellationProbe
    private let checksToIgnoreAfterSentinel: Int
    private var storedChannelIDs: [String] = []
    private var storedProgrammes: [Programme] = []

    init(
        cancellationProbe: ArmedCancellationProbe,
        ignoringNextChecksAfterSentinel: Int = 1
    ) {
        self.cancellationProbe = cancellationProbe
        checksToIgnoreAfterSentinel = ignoringNextChecksAfterSentinel
    }

    var channelIDs: [String] {
        lock.withLock { storedChannelIDs }
    }

    var programmes: [Programme] {
        lock.withLock { storedProgrammes }
    }

    func accept(channel: EPGChannel) throws {
        let shouldArm = lock.withLock {
            storedChannelIDs.append(channel.id)
            return storedChannelIDs.count == 1
        }
        if shouldArm {
            cancellationProbe.arm(ignoringNextChecks: checksToIgnoreAfterSentinel)
        }
    }

    func accept(programme: Programme) throws {
        lock.withLock {
            storedProgrammes.append(programme)
        }
    }
}

private final class CancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let cancellationCall: Int
    private var storedCallCount = 0

    init(cancellationCall: Int) {
        precondition(cancellationCall > 0)
        self.cancellationCall = cancellationCall
    }

    var callCount: Int {
        lock.withLock { storedCallCount }
    }

    func check() throws {
        let currentCallCount = lock.withLock {
            storedCallCount += 1
            return storedCallCount
        }
        if currentCallCount == cancellationCall {
            throw CancellationError()
        }
    }
}

private final class CollectingXMLTVSink: XMLTVEventSink {
    private(set) var channels: [EPGChannel] = []
    private(set) var programmes: [Programme] = []

    func accept(channel: EPGChannel) throws {
        channels.append(channel)
    }

    func accept(programme: Programme) throws {
        programmes.append(programme)
    }
}

private final class ProgrammeFailingXMLTVSink: XMLTVEventSink {
    func accept(channel: EPGChannel) throws {}

    func accept(programme: Programme) throws {
        throw XMLTVTimeError.invalid("programme sink failure")
    }
}
