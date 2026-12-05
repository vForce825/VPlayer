// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import UIKit
import XCTest
@testable import VPlayer
@testable import VPlayerPlayback

@MainActor
final class IOSPlaybackPresentationHostTests: XCTestCase {
    func testHostSetsBackgroundPolicyWiresAVPlayerLayerTransportAndCleansUpOnUnmount() async throws {
        let target = PiPTestTarget()
        var handles: [FakePiPControllerHandle] = []
        let pip = IOSPictureInPictureCoordinator(
            target: target,
            supportsPictureInPicture: { true },
            makeController: { source, _ in
                let handle = FakePiPControllerHandle(source: source)
                handles.append(handle)
                return handle
            }
        )
        defer { pip.close() }

        let host = IOSPlaybackHostController(pictureInPicture: pip)
        host.loadViewIfNeeded()

        let player = IOSControlledAVPlayer()
        let avContext = AVPlayerPresentationContext(player: player)
        let avIdentity = makeIdentity(1)
        host.replace(with: IdentifiedPlaybackPresentation(
            identity: avIdentity,
            presentation: .avPlayer(avContext)
        ))

        XCTAssertEqual(player.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
        XCTAssertEqual(handles.count, 1)
        let installedLayer = try XCTUnwrap(handles.first?.contentSource?.playerLayer)
        XCTAssertTrue(installedLayer.player === player)
        XCTAssertEqual(installedLayer.videoGravity, .resizeAspect)

        // Transport commands sent through IOSControlledAVPlayer forward via PiP coordinator to target.
        player.pause()
        await flushMainQueue()
        XCTAssertEqual(target.pauseRequests, [true])

        // Switching to sampleBuffer unmounts AVPlayer, clears transport handler, detaches layer, and installs sampleBuffer layer.
        let sampleContext = PlaybackPresentationContext()
        let sampleIdentity = makeIdentity(2)
        host.replace(with: IdentifiedPlaybackPresentation(
            identity: sampleIdentity,
            presentation: .sampleBuffer(sampleContext)
        ))

        XCTAssertNil(installedLayer.player, "Unmounting AVPlayer must detach playerLayer")
        XCTAssertEqual(handles.first?.detachCount, 1)
        XCTAssertEqual(handles.count, 2)
        XCTAssertNotNil(handles.last?.contentSource?.sampleBufferDisplayLayer)

        // Late commands on the retired player must no longer reach the target.
        player.play()
        await flushMainQueue()
        XCTAssertEqual(target.pauseRequests, [true])

        // Clearing presentation retires the sampleBuffer PiP controller cleanly.
        host.replace(with: nil)
        XCTAssertNil(host.mountedIdentity)
        XCTAssertEqual(handles.last?.detachCount, 1)
    }

    func testContainerSwitchesSessionsReattachesMissingSubviewAndTransfersCleanly() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let sessionA = makeSession(channelID: "host-a")
        let sessionB = makeSession(channelID: "host-b")
        defer {
            sessionA.close()
            sessionB.close()
        }

        let containerA = IOSPlaybackHostContainerController()
        root.addChild(containerA)
        containerA.view.frame = root.view.bounds
        root.view.addSubview(containerA.view)
        containerA.didMove(toParent: root)

        containerA.attach(session: sessionA)
        XCTAssertTrue(sessionA.isHostMounted)
        XCTAssertTrue(sessionA.host.parent === containerA)
        let generationAfterMount = sessionA.hostMountGeneration

        // Re-attaching the same session when host view lost its superview re-adds subview without remounting parent.
        sessionA.host.view.removeFromSuperview()
        containerA.attach(session: sessionA)
        XCTAssertTrue(sessionA.host.view.superview === containerA.view)
        XCTAssertEqual(sessionA.hostMountGeneration, generationAfterMount)

        // Switching the container to sessionB detaches sessionA cleanly and mounts sessionB.
        containerA.attach(session: sessionB)
        XCTAssertFalse(sessionA.isHostMounted)
        XCTAssertNil(sessionA.host.parent)
        XCTAssertTrue(sessionB.isHostMounted)
        XCTAssertTrue(sessionB.host.parent === containerA)

        // Transferring sessionB from containerA to containerB protects containerB from late dismantle of containerA.
        let containerB = IOSPlaybackHostContainerController()
        root.addChild(containerB)
        containerB.view.frame = root.view.bounds
        root.view.addSubview(containerB.view)
        containerB.didMove(toParent: root)
        containerB.attach(session: sessionB)

        IOSPlaybackHostView.dismantleUIViewController(containerA, coordinator: ())
        XCTAssertTrue(sessionB.isHostMounted)
        XCTAssertTrue(sessionB.host.parent === containerB)
        XCTAssertTrue(sessionB.host.view.superview === containerB.view)

        IOSPlaybackHostView.dismantleUIViewController(containerB, coordinator: ())
        XCTAssertFalse(sessionB.isHostMounted)
        XCTAssertNil(sessionB.host.parent)
    }

    private func makeSession(channelID: String) -> IOSPlaybackSession {
        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: channelID,
            streamURL: URL(string: "https://example.invalid/\(channelID)")!,
            title: channelID
        )
        return IOSPlaybackSession(
            presentation: PlayerChannelPresentation(request: request, logoURL: nil, programmes: []),
            dependencies: .uiTesting(playbackFixture: nil)
        )
    }

    private func makeIdentity(_ nonce: UInt64) -> PresentationIdentity {
        let session = PlaybackSessionIdentity(
            sessionID: 1,
            requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 1)
        return PresentationIdentity(
            sessionIdentity: session,
            backendIdentity: backend,
            outputLifecycleEpoch: OutputLifecycleEpoch(backendIdentity: backend, outputNonce: nonce),
            itemGeneration: OutputItemGeneration(rawValue: nonce),
            presentationNonce: nonce
        )
    }

    private func flushMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
