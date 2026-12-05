// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AVKit
import CoreMedia
import XCTest
@testable import VPlayerPlayback

@MainActor
final class AVPlayerPresentationContextTests: XCTestCase {
    #if os(macOS)
    private typealias HostController = AVPlayerView
    #else
    private typealias HostController = AVPlayerViewController
    #endif

    func testAttachingToSecondControllerUnbindsFirstAndDisablesBuiltInControls() {
        let player = AVPlayer()
        let context = AVPlayerPresentationContext(player: player)
        let first = HostController()
        let second = HostController()

        context.attach(to: first)
        XCTAssertTrue(first.player === player)
        #if os(macOS)
        XCTAssertEqual(first.controlsStyle, .none)
        #else
        XCTAssertFalse(first.showsPlaybackControls)
        #endif

        context.attach(to: second)
        XCTAssertNil(first.player, "Rebinding to a new host must detach the previous host")
        XCTAssertTrue(second.player === player)
        #if os(macOS)
        XCTAssertEqual(second.controlsStyle, .none)
        #else
        XCTAssertFalse(second.showsPlaybackControls)
        #endif
    }

    func testScopedControllerDetachIgnoresUnrelatedHostAndUnbindsMountedHost() {
        let player = AVPlayer()
        let context = AVPlayerPresentationContext(player: player)
        let mounted = HostController()
        let unrelated = HostController()

        context.attach(to: mounted)
        context.detach(from: unrelated)
        XCTAssertTrue(
            mounted.player === player,
            "Detaching an unrelated host must not unbind the currently mounted host"
        )

        context.detach(from: mounted)
        XCTAssertNil(mounted.player)

        context.attach(to: mounted)
        context.detach()
        XCTAssertNil(mounted.player)
    }

    #if os(iOS) || os(macOS)
    func testLayerAndControllerAttachmentAreMutuallyExclusiveAndScopedDetachIsSafe() {
        let player = IOSControlledAVPlayer()
        let context = AVPlayerPresentationContext(player: player)
        let controller = HostController()
        let firstLayer = AVPlayerLayer()
        let secondLayer = AVPlayerLayer()

        let receivedIntents = LockedIntentRecorder()

        context.attach(to: controller)
        XCTAssertTrue(controller.player === player)
        XCTAssertFalse(
            context.setPictureInPictureTransportHandler({ receivedIntents.append($0) }, for: firstLayer),
            "PiP transport handler cannot bind to an unmounted layer"
        )

        context.attach(to: firstLayer)
        XCTAssertNil(controller.player)
        XCTAssertTrue(firstLayer.player === player)
        XCTAssertTrue(
            context.setPictureInPictureTransportHandler({ receivedIntents.append($0) }, for: firstLayer)
        )

        // Detaching a different layer must leave the active layer and its handler intact.
        context.detach(from: secondLayer)
        XCTAssertTrue(firstLayer.player === player)

        // Switching to a second layer detaches the first layer and clears its transport handler.
        context.attach(to: secondLayer)
        XCTAssertNil(firstLayer.player)
        XCTAssertTrue(secondLayer.player === player)
        XCTAssertFalse(
            context.setPictureInPictureTransportHandler({ receivedIntents.append($0) }, for: firstLayer)
        )

        // Switching back to a controller detaches the mounted layer.
        context.attach(to: controller)
        XCTAssertNil(secondLayer.player)
        XCTAssertTrue(controller.player === player)

        // Plain AVPlayer cannot register a PiP transport handler even on the mounted layer.
        let plainContext = AVPlayerPresentationContext(player: AVPlayer())
        plainContext.attach(to: firstLayer)
        XCTAssertFalse(
            plainContext.setPictureInPictureTransportHandler({ _ in }, for: firstLayer)
        )
        plainContext.detach(from: firstLayer)
        XCTAssertNil(firstLayer.player)
    }

    func testControlledPlayerCoalescesExternalTransportIntentsWhileDriverMutationsBypassHandler() async {
        let player = IOSControlledAVPlayer()
        let context = AVPlayerPresentationContext(player: player)
        let layer = AVPlayerLayer()
        let recorder = LockedIntentRecorder()

        context.attach(to: layer)
        XCTAssertTrue(
            context.setPictureInPictureTransportHandler({ paused in
                recorder.append(paused)
            }, for: layer)
        )

        // Burst external mutations coalesce into a single main-queue intent representing
        // the latest requested state, without mutating player.rate directly.
        player.play()
        player.playImmediately(atRate: 1.0)
        player.setRate(1.0, time: .zero, atHostTime: .zero)
        player.pause()
        XCTAssertEqual(player.rate, 0)

        await drainMainQueue()
        XCTAssertEqual(recorder.values, [true])

        // Setting non-zero rate externally emits an unpaused intent (`false`).
        player.rate = 1.0
        await drainMainQueue()
        XCTAssertEqual(recorder.values, [true, false])

        // Driver-authorized mutations bypass the intent handler completely.
        player.performDriverMutation {
            player.pause()
            player.rate = 0
        }
        await drainMainQueue()
        XCTAssertEqual(recorder.values, [true, false])

        // Detaching the mounted layer clears the transport intent handler.
        context.detach(from: layer)
        XCTAssertNil(layer.player)
        player.play()
        await drainMainQueue()
        XCTAssertEqual(recorder.values, [true, false])
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }
    #endif
}

#if os(iOS) || os(macOS)
private final class LockedIntentRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Bool] = []

    var values: [Bool] { lock.withLock { storage } }

    func append(_ value: Bool) {
        lock.withLock { storage.append(value) }
    }
}
#endif
