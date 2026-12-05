// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
@testable import VPlayerPlayback

@MainActor
final class IOSPlayerTransportAuthorityTests: XCTestCase {
    func testProductionDriverUsesTheControlledPlayerBoundary() throws {
        let driver = try SystemAVPlayerDriver.make()
        XCTAssertTrue(driver.player is IOSControlledAVPlayer)
    }
    func testPublicPiPTransportEntryPointsDoNotMutateBeforeAuthority() async {
        let player = IOSControlledAVPlayer()
        var requests: [Bool] = []
        player.setTransportIntentHandler { requests.append($0) }
        player.play()
        XCTAssertEqual(player.rate, 0)
        await flushMainDelivery()
        XCTAssertEqual(requests, [false])
        player.pause()
        await flushMainDelivery()
        XCTAssertEqual(requests, [false, true])
        player.rate = 1
        XCTAssertEqual(player.rate, 0)
        await flushMainDelivery()
        player.playImmediately(atRate: 1)
        XCTAssertEqual(player.rate, 0)
        await flushMainDelivery()
        player.setRate(1, time: .invalid, atHostTime: .invalid)
        XCTAssertEqual(player.rate, 0)
        await flushMainDelivery()
        XCTAssertEqual(requests, [false, true, false, false, false])
        player.performDriverMutation { player.pause() }
        await flushMainDelivery()
        XCTAssertEqual(requests.count, 5, "Authorized driver mutations cannot loop into UI intents")
    }
    private func flushMainDelivery() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
    func testBurstControlsCoalesceAndLateLayerDetachPreservesNewOwner() async {
        let player = IOSControlledAVPlayer()
        let context = AVPlayerPresentationContext(player: player)
        let oldLayer = AVPlayerLayer()
        let currentLayer = AVPlayerLayer()
        context.attach(to: oldLayer)
        var oldRequests = 0
        XCTAssertTrue(context.setPictureInPictureTransportHandler({ _ in oldRequests += 1 }, for: oldLayer))
        player.pause()
        context.attach(to: currentLayer)
        var latest: [Bool] = []
        XCTAssertTrue(context.setPictureInPictureTransportHandler({ latest.append($0) }, for: currentLayer))
        XCTAssertFalse(context.setPictureInPictureTransportHandler(nil, for: oldLayer))
        context.detach(from: oldLayer)
        player.play()
        player.pause()
        player.play()
        await flushMainDelivery()
        XCTAssertEqual(latest, [false])
        XCTAssertEqual(oldRequests, 0)
        XCTAssertTrue(currentLayer.player === player)
        XCTAssertNil(oldLayer.player)
        context.detach(from: currentLayer)
    }
    func testRetiringTransportOwnerDiscardsQueuedIntents() async {
        let player = IOSControlledAVPlayer()
        var old = 0
        player.setTransportIntentHandler { _ in old += 1 }
        player.play()
        player.setTransportIntentHandler(nil)
        await flushMainDelivery()
        XCTAssertEqual(old, 0)
        XCTAssertEqual(player.rate, 0)
    }
}
