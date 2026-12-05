// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore
@testable import VPlayerPlayback

final class PlaybackMediaInformationPresentationTests: XCTestCase {
    func testProbedSourceShowsKnownFactsWithoutClaimingTransformedOutput() {
        let subject = PlaybackMediaInformationPresentation(information: .init(
            sourceWidth: 1_920, sourceHeight: 1_080, scanMode: .interlaced,
            sourceFrameRate: MediaRational(num: 25, den: 1)))
        XCTAssertEqual(subject.visualText, "源视频 1920×1080i · 25 fps")
        XCTAssertEqual(subject.accessibilityText, "源视频，1920 乘 1080 隔行扫描，每秒 25 帧")
        XCTAssertFalse(subject.showsEnhancedFrameRateHighlight)
    }

    func testProbedSourceKeepsUnknownFieldsDetectingWithoutGuessingScanOrRate() {
        let subject = PlaybackMediaInformationPresentation(information: .init(
            sourceWidth: 1_920, sourceHeight: 1_080, scanMode: nil, sourceFrameRate: nil))
        XCTAssertEqual(subject.visualText, "源视频 1920×1080 · 帧率检测中…")
        XCTAssertEqual(subject.accessibilityText, "源视频，1920 乘 1080 扫描方式检测中，帧率检测中")
        XCTAssertFalse(subject.showsEnhancedFrameRateHighlight)
        let unknownSize = PlaybackMediaInformationPresentation(information: .init(
            sourceWidth: 0, sourceHeight: 0, scanMode: nil,
            sourceFrameRate: MediaRational(num: 30_000, den: 1_001)))
        XCTAssertEqual(unknownSize.visualText, "源视频分辨率检测中… · 29.97 fps")
    }

    func testAirPlayOutputUsesOnlyTheFiveConfirmedUserLabels() {
        let modes: [(PlaybackAirPlayOutputMode, String)] = [
            (.passthrough, "直通"), (.remux, "重封装"), (.audioTranscode, "音频转码"),
            (.videoTranscode, "视频转码"), (.mixedTranscode, "混合转码")]
        for (mode, label) in modes {
            let subject = PlaybackMediaInformationPresentation(information:
                mediaInformationForRouteTest().withAirPlayOutputMode(mode))
            XCTAssertEqual(subject.airPlayOutputText, "AirPlay输出方式：\(label)")
            XCTAssertEqual(subject.visualResolutionText, "1920×1080i")
            XCTAssertEqual(subject.visualFrameRateText, "25 → 50 fps")
            XCTAssertTrue(subject.showsEnhancedFrameRateHighlight)
        }
    }

    func testPlannedAirPlayPathRemainsPreparingUntilActualOutputIsConfirmed() {
        let probed = PlaybackMediaInformation(sourceWidth: 1_920, sourceHeight: 1_080,
            scanMode: .interlaced, sourceFrameRate: MediaRational(num: 25, den: 1))
        for transport: HLSPlaybackPlan.Transport? in [nil, .native, .proxy, .generated] {
            let subject = PlaybackMediaInformationPresentation(information: probed.withSourceRouting(
                category: .hlsMedia, transport: transport))
            XCTAssertEqual(subject.airPlayOutputText, "AirPlay输出方式：准备中")
            XCTAssertEqual(subject.visualFrameRateText, "25 fps")
            XCTAssertFalse(subject.showsEnhancedFrameRateHighlight)
        }
    }

    func testLocalVideoAndUnscopedUnknownMetadataDoNotShowAnAirPlayField() {
        for information in [nil, mediaInformationForRouteTest()] {
            XCTAssertNil(PlaybackMediaInformationPresentation(information: information).airPlayOutputText)
        }
    }

    func testAudioOnlyOutputHasNoInventedVideoOrAccessibilityFacts() {
        let information = PlaybackMediaInformation(audioOnlyAirPlayOutputMode: .audioTranscode)
        let subject = PlaybackMediaInformationPresentation(information: information)
        XCTAssertTrue(information.isAudioOnly)
        XCTAssertFalse(information.isSourceProbe)
        XCTAssertEqual(subject.airPlayOutputText, "AirPlay输出方式：音频转码")
        XCTAssertNil(subject.visualResolutionText)
        XCTAssertNil(subject.visualFrameRateText)
        XCTAssertEqual(subject.visualText, "")
        XCTAssertEqual(subject.accessibilityText, "")
        XCTAssertFalse(subject.showsEnhancedFrameRateHighlight)
    }

    func testGeneratedOutputRequiresActualKnownBranchesAndClassifiesEachCombination() {
        let expected: [(PlaybackOutputTrackProcessing, PlaybackOutputTrackProcessing, PlaybackAirPlayOutputMode)] = [
            (.copied, .copied, .remux), (.copied, .transcoded, .audioTranscode),
            (.transcoded, .copied, .videoTranscode), (.transcoded, .transcoded, .mixedTranscode),
            (.absent, .copied, .remux), (.absent, .transcoded, .audioTranscode),
            (.copied, .absent, .remux), (.transcoded, .absent, .videoTranscode)]
        for (video, audio, result) in expected {
            XCTAssertEqual(PlaybackAirPlayOutputMode.generated(video: video, audio: audio), result)
        }
        XCTAssertNil(PlaybackAirPlayOutputMode.generated(video: nil, audio: .copied))
        XCTAssertNil(PlaybackAirPlayOutputMode.generated(video: .copied, audio: nil))
        XCTAssertNil(PlaybackAirPlayOutputMode.generated(video: .absent, audio: .absent))
    }

    private func mediaInformationForRouteTest() -> PlaybackMediaInformation {
        .init(width: 1_920, height: 1_080, scanMode: .interlaced,
            sourceFrameRate: MediaRational(num: 25, den: 1), outputFrameRate: 50, isSmoothMotionEnhanced: true)
    }

    func testFormatsInterlacedDoubleRateWithCompactVisualHighlight() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 25, den: 1),
                outputFrameRate: 50,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualResolutionText, "1920×1080i")
        XCTAssertEqual(subject.visualFrameRateText, "25 → 50 fps")
        XCTAssertEqual(subject.visualText, "1920×1080i · 25 → 50 fps")
        XCTAssertTrue(subject.showsEnhancedFrameRateHighlight)
        XCTAssertEqual(
            subject.accessibilityText,
            "1920 乘 1080 隔行扫描，从每秒 25 帧增强到每秒 50 帧"
        )
        XCTAssertFalse(subject.accessibilityText.contains("→"))
        XCTAssertFalse(subject.visualText.contains("流畅增强"))
    }

    func testFormatsProgressiveOutputAsOneFrameRateWithoutEnhancementBadge() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 50, den: 1),
                outputFrameRate: 50,
                isSmoothMotionEnhanced: false
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080p · 50 fps")
        XCTAssertEqual(subject.visualResolutionText, "1920×1080p")
        XCTAssertEqual(subject.visualFrameRateText, "50 fps")
        XCTAssertFalse(subject.showsEnhancedFrameRateHighlight)
        XCTAssertEqual(
            subject.accessibilityText,
            "1920 乘 1080 逐行扫描，每秒 50 帧"
        )
        XCTAssertFalse(subject.visualText.contains("→"))
    }

    func testProgressiveEnhancementFlagDoesNotShowSmoothMotionBadgeOrArrow() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 25, den: 1),
                outputFrameRate: 50,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080p · 50 fps")
        XCTAssertEqual(subject.accessibilityText, "1920 乘 1080 逐行扫描，每秒 50 帧")
        XCTAssertFalse(subject.visualText.contains("→"))
    }

    func testProgressiveRatesKeepRealValuesAwayFromStandardFrameRateCenters() {
        let thirtyPointFour = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 304, den: 10),
                outputFrameRate: 30.4,
                isSmoothMotionEnhanced: false
            )
        )
        let sixtyPointFour = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 604, den: 10),
                outputFrameRate: 60.4,
                isSmoothMotionEnhanced: false
            )
        )

        XCTAssertEqual(thirtyPointFour.visualText, "1920×1080p · 30.4 fps")
        XCTAssertEqual(sixtyPointFour.visualText, "1920×1080p · 60.4 fps")
    }

    func testFormatsStandardNtscRatesWithoutRuntimeJitter() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_280,
                height: 720,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 30_000, den: 1_001),
                outputFrameRate: 59.932,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1280×720i · 29.97 → 59.94 fps")
        XCTAssertEqual(
            subject.accessibilityText,
            "1280 乘 720 隔行扫描，从每秒 29.97 帧增强到每秒 59.94 帧"
        )
    }

    func testEnhancedOutputWithinTwoPercentOfDoubleSourceRateUsesStableDoubleRate() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 25, den: 1),
                outputFrameRate: 49.2,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080i · 25 → 50 fps")
        XCTAssertEqual(
            subject.accessibilityText,
            "1920 乘 1080 隔行扫描，从每秒 25 帧增强到每秒 50 帧"
        )
    }

    func testEnhancedNtscOutputWithinTwoPercentOfDoubleSourceRateUsesStableDoubleRate() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_280,
                height: 720,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 30_000, den: 1_001),
                outputFrameRate: 58.9,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1280×720i · 29.97 → 59.94 fps")
        XCTAssertEqual(
            subject.accessibilityText,
            "1280 乘 720 隔行扫描，从每秒 29.97 帧增强到每秒 59.94 帧"
        )
    }

    func testEnhancedOutputOutsideDoubleSourceToleranceKeepsMeasuredRate() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 25, den: 1),
                outputFrameRate: 52,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080i · 25 → 52 fps")
        XCTAssertEqual(
            subject.accessibilityText,
            "1920 乘 1080 隔行扫描，从每秒 25 帧增强到每秒 52 帧"
        )
    }

    func testEnhancedOutputAtLowerTwoPercentBoundaryUsesStableDoubleRate() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 30, den: 1),
                outputFrameRate: 58.8,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080i · 30 → 60 fps")
        XCTAssertEqual(
            subject.accessibilityText,
            "1920 乘 1080 隔行扫描，从每秒 30 帧增强到每秒 60 帧"
        )
    }

    func testEnhancedOutputAtUpperTwoPercentBoundaryUsesStableDoubleRate() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 30, den: 1),
                outputFrameRate: 61.2,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080i · 30 → 60 fps")
        XCTAssertEqual(
            subject.accessibilityText,
            "1920 乘 1080 隔行扫描，从每秒 30 帧增强到每秒 60 帧"
        )
    }

    func testEnhancedOutputJustOutsideTwoPercentBoundaryKeepsMeasuredRate() {
        let lower = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 30, den: 1),
                outputFrameRate: 58.79,
                isSmoothMotionEnhanced: true
            )
        )
        let upper = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 30, den: 1),
                outputFrameRate: 61.21,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(lower.visualText, "1920×1080i · 30 → 58.79 fps")
        XCTAssertEqual(upper.visualText, "1920×1080i · 30 → 61.21 fps")
    }

    func testFormatsFilmRateWithAtMostThreeDecimalPlaces() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 3_840,
                height: 2_160,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 24_000, den: 1_001),
                outputFrameRate: 23.9764,
                isSmoothMotionEnhanced: false
            )
        )

        XCTAssertEqual(subject.visualText, "3840×2160p · 23.976 fps")
        XCTAssertEqual(subject.accessibilityText, "3840 乘 2160 逐行扫描，每秒 23.976 帧")
    }

    func testUsesAvailableFrameRateWhenSourceFrameRateIsMissing() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: nil,
                outputFrameRate: 50,
                isSmoothMotionEnhanced: false
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080p · 50 fps")
        XCTAssertEqual(subject.accessibilityText, "1920 乘 1080 逐行扫描，每秒 50 帧")
    }

    func testOmitsArrowWhenEnhancedInterlacedRateIsIncomplete() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .interlaced,
                sourceFrameRate: MediaRational(num: 25, den: 1),
                outputFrameRate: nil,
                isSmoothMotionEnhanced: true
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080i · 25 fps")
        XCTAssertEqual(subject.visualFrameRateText, "25 fps")
        XCTAssertEqual(subject.accessibilityText, "1920 乘 1080 隔行扫描，每秒 25 帧")
        XCTAssertFalse(subject.showsEnhancedFrameRateHighlight)
        XCTAssertFalse(subject.visualText.contains("→"))
    }

    func testFallsBackToValidOutputWhenSourceRateExceedsSupportedLimit() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 121, den: 1),
                outputFrameRate: 60,
                isSmoothMotionEnhanced: false
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080p · 60 fps")
        XCTAssertEqual(subject.accessibilityText, "1920 乘 1080 逐行扫描，每秒 60 帧")
    }

    func testOmitsInvalidAndOutOfRangeFrameRatesInsteadOfShowingPseudoValues() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: nil,
                outputFrameRate: .infinity,
                isSmoothMotionEnhanced: false
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080p")
        XCTAssertEqual(subject.accessibilityText, "1920 乘 1080 逐行扫描")
        XCTAssertFalse(subject.visualText.contains("inf"))
    }

    func testFallsBackToValidSourceWhenOutputRateIsInvalid() {
        let subject = PlaybackMediaInformationPresentation(
            information: PlaybackMediaInformation(
                width: 1_920,
                height: 1_080,
                scanMode: .progressive,
                sourceFrameRate: MediaRational(num: 25, den: 1),
                outputFrameRate: -1,
                isSmoothMotionEnhanced: false
            )
        )

        XCTAssertEqual(subject.visualText, "1920×1080p · 25 fps")
        XCTAssertEqual(subject.accessibilityText, "1920 乘 1080 逐行扫描，每秒 25 帧")
    }

    func testShowsDetectionCopyBeforeMediaInformationArrives() {
        let subject = PlaybackMediaInformationPresentation(information: nil)

        XCTAssertEqual(subject.visualText, "正在检测画面规格…")
        XCTAssertEqual(subject.accessibilityText, "正在检测画面规格…")
    }

    #if os(tvOS)
    func testPlayerChannelInfoAccessibilityUsesChineseSemantics() {
        let current = programme(title: "新闻", start: 0, stop: 1_800)
        let next = programme(title: "天气", start: 1_800, stop: 3_600)
        let enhanced = PlaybackMediaInformation(
            width: 1_920,
            height: 1_080,
            scanMode: .interlaced,
            sourceFrameRate: MediaRational(num: 25, den: 1),
            outputFrameRate: 50,
            isSmoothMotionEnhanced: true
        )

        let subject = PlayerChannelInfoAccessibilityPresentation(
            information: enhanced,
            current: current,
            next: next
        )

        XCTAssertEqual(
            subject.technicalText,
            "1920 乘 1080 隔行扫描，从每秒 25 帧增强到每秒 50 帧"
        )
        XCTAssertEqual(subject.currentProgrammeText, "当前节目：新闻")
        XCTAssertEqual(subject.nextProgrammeText, "下一节目：天气")
    }

    func testNextProgrammeAccessibilityUsesCompactTimeRange() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let currentStart = calendar.date(
            from: DateComponents(year: 2026, month: 8, day: 18, hour: 23, minute: 0)
        )!
        let nextStart = calendar.date(
            from: DateComponents(year: 2026, month: 8, day: 19, hour: 0, minute: 29)
        )!
        let current = programme(
            title: "新闻",
            start: currentStart.timeIntervalSince1970,
            stop: nextStart.timeIntervalSince1970
        )
        let nextStop = calendar.date(byAdding: .minute, value: 30, to: nextStart)!
        let next = programme(
            title: "天气",
            start: nextStart.timeIntervalSince1970,
            stop: nextStop.timeIntervalSince1970
        )

        let subject = PlayerChannelInfoAccessibilityPresentation(
            information: nil,
            current: current,
            next: next
        )

        XCTAssertEqual(
            subject.nextProgrammeAccessibilityText,
            "下一节目：天气，时间 0:29 – 0:59"
        )
    }

    func testCurrentProgrammeTimeUsesCompactTwentyFourHourRangeAcrossLocalMidnight() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = calendar.date(
            from: DateComponents(year: 2026, month: 8, day: 18, hour: 23, minute: 59)
        )!
        let stop = calendar.date(byAdding: .minute, value: 30, to: start)!
        let current = programme(
            title: "跨日节目",
            start: start.timeIntervalSince1970,
            stop: stop.timeIntervalSince1970
        )

        XCTAssertEqual(
            PlayerChannelInfoAccessibilityPresentation.programmeTimeText(
                label: "当前节目",
                programme: current
            ),
            "23:59 – 0:29"
        )
    }

    #endif

    private func programme(title: String, start: TimeInterval, stop: TimeInterval) -> Programme {
        Programme(
            id: title,
            xmltvChannelID: "channel",
            start: Date(timeIntervalSince1970: start),
            stop: Date(timeIntervalSince1970: stop),
            title: title,
            subtitle: nil,
            summary: nil,
            categories: []
        )
    }
}
