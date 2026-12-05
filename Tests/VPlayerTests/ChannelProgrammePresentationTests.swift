// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore

@MainActor
final class ChannelProgrammePresentationTests: XCTestCase {
    func testSelectsCurrentNextAndProgressAtProgrammeBoundary() {
        let first = programme(title: "新闻", start: 0, stop: 1_800)
        let second = programme(title: "天气", start: 1_800, stop: 3_600)

        let during = ChannelProgrammePresentation.resolve(
            programmes: [first, second],
            at: date(900)
        )
        XCTAssertEqual(during.current?.title, "新闻")
        XCTAssertEqual(during.next?.title, "天气")
        XCTAssertEqual(during.progress ?? -1, 0.5, accuracy: 0.0001)

        let boundary = ChannelProgrammePresentation.resolve(
            programmes: [first, second],
            at: date(1_800)
        )
        XCTAssertEqual(boundary.current?.title, "天气")
        XCTAssertNil(boundary.next)
        XCTAssertEqual(boundary.progress ?? -1, 0, accuracy: 0.0001)
    }

    func testEmptyAndAllExpiredProgrammesProduceNoCurrentNextOrProgress() {
        let empty = ChannelProgrammePresentation.resolve(programmes: [], at: date(500))
        XCTAssertNil(empty.current)
        XCTAssertNil(empty.next)
        XCTAssertNil(empty.progress)

        let expired = ChannelProgrammePresentation.resolve(
            programmes: [programme(title: "已结束", start: 0, stop: 300)],
            at: date(300)
        )
        XCTAssertNil(expired.current)
        XCTAssertNil(expired.next)
        XCTAssertNil(expired.progress)
    }

    func testGapBeforeUpcomingProgrammeLeavesCurrentNilAndSelectsNext() {
        let upcoming = programme(title: "稍后播出", start: 1_200, stop: 2_400)
        let resolved = ChannelProgrammePresentation.resolve(
            programmes: [upcoming],
            at: date(600)
        )
        XCTAssertNil(resolved.current)
        XCTAssertEqual(resolved.next?.title, "稍后播出")
        XCTAssertNil(resolved.progress)
    }

    func testZeroAndInvertedDurationProgrammesNeverBecomeCurrent() {
        let zeroDuration = programme(title: "零时长", start: 600, stop: 600)
        let inverted = programme(title: "倒挂", start: 900, stop: 300)
        let upcoming = programme(title: "正常后续", start: 1_200, stop: 1_800)

        let resolved = ChannelProgrammePresentation.resolve(
            programmes: [zeroDuration, inverted, upcoming],
            at: date(600)
        )
        XCTAssertNil(resolved.current)
        XCTAssertNil(resolved.progress)
        XCTAssertEqual(resolved.next?.title, "零时长")
    }

    func testProgrammeClockTickerNextTickDelayClampsIntervalFloorAndNegativeDates() {
        XCTAssertEqual(
            ProgrammeClockTicker.nextTickDelay(
                after: Date(timeIntervalSinceReferenceDate: 0),
                intervalSeconds: 0
            ),
            .milliseconds(1_000)
        )
        XCTAssertEqual(
            ProgrammeClockTicker.nextTickDelay(
                after: Date(timeIntervalSinceReferenceDate: 0),
                intervalSeconds: -10
            ),
            .milliseconds(1_000)
        )
        XCTAssertEqual(
            ProgrammeClockTicker.nextTickDelay(
                after: Date(timeIntervalSinceReferenceDate: 0.95),
                intervalSeconds: 1
            ),
            .milliseconds(250)
        )
        XCTAssertEqual(
            ProgrammeClockTicker.nextTickDelay(
                after: Date(timeIntervalSinceReferenceDate: 15),
                intervalSeconds: 60
            ),
            .milliseconds(45_000)
        )
        XCTAssertEqual(
            ProgrammeClockTicker.nextTickDelay(
                after: Date(timeIntervalSinceReferenceDate: -10.25),
                intervalSeconds: 10
            ),
            .milliseconds(250)
        )
    }

    func testProgrammeClockTickerRunIsIdleWhenInactiveAndCancelsCleanlyWhenActive() async {
        var inactiveTicks: [Date] = []
        await ProgrammeClockTicker.run(
            for: ProgrammeClockKey(active: false, intervalSeconds: 60)
        ) { inactiveTicks.append($0) }
        XCTAssertTrue(inactiveTicks.isEmpty)

        var activeTicks: [Date] = []
        let firstTick = expectation(description: "active ticker emits immediately")
        let task = Task { @MainActor in
            await ProgrammeClockTicker.run(
                for: ProgrammeClockKey(active: true, intervalSeconds: 60)
            ) { date in
                activeTicks.append(date)
                if activeTicks.count == 1 {
                    firstTick.fulfill()
                }
            }
        }
        await fulfillment(of: [firstTick], timeout: 2)
        task.cancel()
        await task.value
        XCTAssertEqual(activeTicks.count, 1)
    }

    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    private func programme(title: String, start: TimeInterval, stop: TimeInterval) -> Programme {
        Programme(
            id: title,
            xmltvChannelID: "channel",
            start: date(start),
            stop: date(stop),
            title: title,
            subtitle: nil,
            summary: nil,
            categories: []
        )
    }
}
