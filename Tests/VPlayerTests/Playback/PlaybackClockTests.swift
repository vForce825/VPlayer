// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class PlaybackClockTests: XCTestCase {
    @MainActor
    func testConvenienceInitializerBindsSynchronizerAnchorRateAndPauseWithoutAdvancingBeforeHostTime() {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        let clock = RenderSynchronizerClock(synchronizer: synchronizer)
        let hostClock = CMClockGetHostTimeClock()
        let futureHostTime = CMTimeAdd(CMClockGetTime(hostClock), CMTime(value: 2, timescale: 1))
        let anchorMediaTime = CMTime(value: 10, timescale: 1)

        clock.anchor(mediaTime: anchorMediaTime, atHostTime: futureHostTime, rate: 0)
        XCTAssertEqual(synchronizer.rate, 0)
        XCTAssertEqual(clock.currentTime.seconds, anchorMediaTime.seconds, accuracy: 0.01)

        clock.setRate(1)
        defer { clock.pause() }
        XCTAssertEqual(synchronizer.rate, 1)
        XCTAssertTrue(clock.currentTime.isNumeric && clock.currentTime.seconds.isFinite)
        XCTAssertLessThanOrEqual(
            clock.currentTime.seconds,
            anchorMediaTime.seconds + 0.05,
            "Authorizing output must preserve future start host time rather than jumping ahead"
        )

        clock.pause()
        XCTAssertEqual(synchronizer.rate, 0)
    }

    func testOutputAuthorizationPreservesPendingAnchorMediaAndFutureHostTime() throws {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        var anchors: [(CMTime, CMTime, Float)] = []
        let clock = RenderSynchronizerClock(
            synchronizer: synchronizer,
            currentTime: { .zero },
            pause: {},
            anchor: { anchors.append(($0, $1, $2)) },
            hostTime: { .zero }
        )
        let mediaTime = CMTime(value: 10, timescale: 1)
        let futureHostTime = CMTime(value: 500, timescale: 1_000)
        clock.anchor(mediaTime: mediaTime, atHostTime: futureHostTime, rate: 0)
        clock.setRate(1)

        XCTAssertEqual(anchors.count, 2)
        let authorized = try XCTUnwrap(anchors.last)
        XCTAssertEqual(authorized.0, mediaTime)
        XCTAssertEqual(authorized.1, futureHostTime)
        XCTAssertEqual(authorized.2, 1)

        // 后续调速不能重新回到起播锚点。
        clock.setRate(2)
        XCTAssertEqual(anchors.count, 2)
    }

    func testPausingOutputCancelsPendingStartAnchorBeforeNextAuthorization() {
        for useZeroRate in [false, true] {
            let synchronizer = AVSampleBufferRenderSynchronizer()
            var anchors: [(CMTime, CMTime, Float)] = []
            let clock = RenderSynchronizerClock(
                synchronizer: synchronizer,
                currentTime: { .zero },
                pause: {},
                anchor: { anchors.append(($0, $1, $2)) }
            )
            clock.anchor(mediaTime: .zero, atHostTime: .zero, rate: 0)
            if useZeroRate {
                clock.setRate(0)
            } else {
                clock.pause()
            }
            clock.setRate(1)

            XCTAssertEqual(anchors.count, 1)
        }
    }

    func testDelayedOutputAuthorizationReschedulesExpiredStartWithOriginalLead() throws {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        var anchors: [(CMTime, CMTime, Float)] = []
        var hostTime = CMTime.zero
        let clock = RenderSynchronizerClock(
            synchronizer: synchronizer,
            currentTime: { .zero },
            pause: {},
            anchor: { anchors.append(($0, $1, $2)) },
            hostTime: { hostTime }
        )
        clock.anchor(
            mediaTime: CMTime(value: 10, timescale: 1),
            atHostTime: CMTime(value: 500, timescale: 1_000),
            rate: 0
        )
        hostTime = CMTime(value: 1, timescale: 1)
        clock.setRate(1)

        let authorized = try XCTUnwrap(anchors.last)
        XCTAssertEqual(authorized.0, CMTime(value: 10, timescale: 1))
        XCTAssertEqual(authorized.1, CMTime(value: 1_500, timescale: 1_000))
        XCTAssertEqual(authorized.2, 1)
    }

    func testSteadyStatePauseAndResumeNeverReanchorsTheSynchronizer() {
        // 补余量暂停只能是“非零→0→同一非零速率”；重新提交时间映射会移动 timebase，
        // 系统 audio renderer 可能因此自动清空队列。
        let synchronizer = AVSampleBufferRenderSynchronizer()
        var anchors: [(CMTime, CMTime, Float)] = []
        var pauses = 0
        let clock = RenderSynchronizerClock(
            synchronizer: synchronizer,
            currentTime: { .zero },
            pause: { pauses += 1 },
            anchor: { anchors.append(($0, $1, $2)) }
        )
        clock.anchor(mediaTime: .zero, atHostTime: .zero, rate: 0)
        clock.setRate(1)
        XCTAssertEqual(anchors.count, 2)

        clock.pause()
        clock.setRate(1)
        clock.setRate(1)

        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(anchors.count, 2, "稳态暂停后的恢复不能重新锚定同步器")
        synchronizer.rate = 0
    }

    func testRenderSynchronizerClockOwnsCallerSynchronizerAndUsesInjectedActions() {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        var pauses = 0
        var anchors: [(CMTime, CMTime, Float)] = []
        let subject = RenderSynchronizerClock(
            synchronizer: synchronizer,
            currentTime: { CMTime(value: 11, timescale: 2) },
            pause: { pauses += 1 },
            anchor: { anchors.append(($0, $1, $2)) }
        )

        XCTAssertTrue(subject.synchronizer === synchronizer)
        XCTAssertEqual(subject.currentTime, CMTime(value: 11, timescale: 2))
        subject.pause()
        subject.anchor(
            mediaTime: CMTime(value: 9, timescale: 1),
            atHostTime: CMTime(value: 101, timescale: 1),
            rate: 1
        )

        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(anchors.count, 1)
        XCTAssertEqual(anchors.first?.0, CMTime(value: 9, timescale: 1))
        XCTAssertEqual(anchors.first?.1, CMTime(value: 101, timescale: 1))
        XCTAssertEqual(anchors.first?.2, 1)
    }

    func testAnchorLeadTimePolicyComputesAccurateLatencyForHDMIAndBluetooth() {
        let hdmiLeadTime = PlaybackAnchorLeadTimePolicy.compute(
            outputLatency: 0.015,
            ioBufferDuration: 0.010
        )
        // 25ms + 100ms margin = 125ms
        XCTAssertEqual(hdmiLeadTime.seconds, 0.125, accuracy: 0.001)

        let bluetoothLeadTime = PlaybackAnchorLeadTimePolicy.compute(
            outputLatency: 0.200,
            ioBufferDuration: 0.020
        )
        // 220ms + 100ms margin = 320ms
        XCTAssertEqual(bluetoothLeadTime.seconds, 0.320, accuracy: 0.001)

        let airPlayLeadTime = PlaybackAnchorLeadTimePolicy.compute(
            outputLatency: 0.500,
            ioBufferDuration: 0.050
        )
        // 550ms + 100ms margin = 650ms
        XCTAssertEqual(airPlayLeadTime.seconds, 0.650, accuracy: 0.001)

        let zeroLeadTime = PlaybackAnchorLeadTimePolicy.compute(
            outputLatency: 0,
            ioBufferDuration: 0
        )
        XCTAssertEqual(zeroLeadTime.seconds, 0.100, accuracy: 0.001)
    }

    func testAudioSupplyHoldPolicyBoundsHealthyDeficitAndInvalidInputs() {
        let latency = CMTime(value: 50, timescale: 1_000)
        let anchorLead = CMTime(value: 150, timescale: 1_000)

        // Healthy lead (>= outputLatency + 40ms = 90ms) returns nil.
        XCTAssertNil(PlaybackAudioSupplyHoldPolicy.holdDuration(
            lead: CMTime(value: 90, timescale: 1_000),
            outputLatency: latency,
            anchorLeadTime: anchorLead
        ))
        // Non-numeric inputs return nil.
        XCTAssertNil(PlaybackAudioSupplyHoldPolicy.holdDuration(
            lead: .invalid,
            outputLatency: latency,
            anchorLeadTime: anchorLead
        ))
        // Low lead requests exact deficit up to target (anchorLead + 200ms = 350ms).
        XCTAssertEqual(
            PlaybackAudioSupplyHoldPolicy.holdDuration(
                lead: CMTime(value: 50, timescale: 1_000),
                outputLatency: latency,
                anchorLeadTime: anchorLead
            ),
            CMTime(value: 300, timescale: 1_000)
        )
        // Extreme deficit is clamped to maximumHold (1s).
        XCTAssertEqual(
            PlaybackAudioSupplyHoldPolicy.holdDuration(
                lead: CMTime(value: -2, timescale: 1),
                outputLatency: latency,
                anchorLeadTime: anchorLead
            ),
            PlaybackAudioSupplyHoldPolicy.maximumHold
        )
    }
}
