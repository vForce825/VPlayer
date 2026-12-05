// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
import AppKit
import AVFoundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerPlayback

@MainActor
final class MacPlaybackPresentationHostTests: XCTestCase {
    func testSwitchingBetweenSampleBufferAndAVPlayerDetachesPriorPlayerLayerAndOrdersCallbacks() throws {
        let host = PlaybackPresentationHostController()
        _ = host.view
        var events: [String] = []
        var mountedLayers: [UInt64: AVPlayerLayer] = [:]
        host.onPresentationMounted = { presentation, layer in
            events.append("mount:\(presentation.identity.presentationNonce):layer=\(layer != nil)")
            if let layer {
                mountedLayers[presentation.identity.presentationNonce] = layer
            }
        }
        host.onPresentationUnmounted = { identity in
            events.append("unmount:\(identity.presentationNonce)")
        }

        let sampleContext = PlaybackPresentationContext()
        let sampleView = sampleContext.makeVideoView()
        let first = IdentifiedPlaybackPresentation(
            identity: presentationIdentity(nonce: 1),
            presentation: .sampleBuffer(sampleContext)
        )
        host.replace(with: first)
        XCTAssertEqual(host.mountedIdentity, first.identity)
        XCTAssertTrue(sampleView.superview === host.view)
        XCTAssertEqual(host.children.count, 1)

        // Repeating the exact same presentation is a no-op.
        host.replace(with: first)
        XCTAssertEqual(events, ["mount:1:layer=false"])

        // Switch to AVPlayer -> unmounts sampleBuffer first, then mounts AVPlayerLayer.
        let avContext = AVPlayerPresentationContext(player: AVPlayer())
        let second = IdentifiedPlaybackPresentation(
            identity: presentationIdentity(nonce: 2),
            presentation: .avPlayer(avContext)
        )
        host.replace(with: second)
        let secondLayer = try XCTUnwrap(mountedLayers[2])
        XCTAssertNil(sampleView.superview)
        XCTAssertEqual(host.mountedIdentity, second.identity)
        XCTAssertTrue(secondLayer.player === avContext.player)
        XCTAssertEqual(events, [
            "mount:1:layer=false",
            "unmount:1",
            "mount:2:layer=true",
        ])

        // Switch back to sampleBuffer -> detaches previous AVPlayerLayer before mounting replacement.
        let thirdContext = PlaybackPresentationContext()
        let third = IdentifiedPlaybackPresentation(
            identity: presentationIdentity(nonce: 3),
            presentation: .sampleBuffer(thirdContext)
        )
        host.replace(with: third)
        XCTAssertNil(secondLayer.player, "Switching away from AVPlayer must detach playerLayer")
        XCTAssertEqual(host.mountedIdentity, third.identity)
        XCTAssertEqual(host.children.count, 1)
        XCTAssertEqual(events, [
            "mount:1:layer=false",
            "unmount:1",
            "mount:2:layer=true",
            "unmount:2",
            "mount:3:layer=false",
        ])

        host.replace(with: nil)
        XCTAssertNil(host.mountedIdentity)
        XCTAssertTrue(host.children.isEmpty)
        XCTAssertEqual(events.last, "unmount:3")
    }

    func testSameIdentityWithDifferentContextReplacesMountedPresentation() throws {
        let host = PlaybackPresentationHostController()
        _ = host.view
        let sharedIdentity = presentationIdentity(nonce: 7)
        let firstAV = AVPlayerPresentationContext(player: AVPlayer())
        let secondAV = AVPlayerPresentationContext(player: AVPlayer())
        var mountedLayers: [AVPlayerLayer] = []
        host.onPresentationMounted = { _, layer in
            if let layer { mountedLayers.append(layer) }
        }

        host.replace(with: IdentifiedPlaybackPresentation(
            identity: sharedIdentity,
            presentation: .avPlayer(firstAV)
        ))
        host.replace(with: IdentifiedPlaybackPresentation(
            identity: sharedIdentity,
            presentation: .avPlayer(secondAV)
        ))

        XCTAssertEqual(mountedLayers.count, 2)
        XCTAssertNil(mountedLayers[0].player)
        XCTAssertTrue(mountedLayers[1].player === secondAV.player)
        XCTAssertEqual(host.mountedIdentity, sharedIdentity)

        // Same identity switching from avPlayer to sampleBuffer also replaces.
        let sampleContext = PlaybackPresentationContext()
        host.replace(with: IdentifiedPlaybackPresentation(
            identity: sharedIdentity,
            presentation: .sampleBuffer(sampleContext)
        ))
        XCTAssertNil(mountedLayers[1].player)
        XCTAssertTrue(sampleContext.makeVideoView().superview === host.view)
        host.replace(with: nil)
    }

    func testMountTransfersPresentationAndIgnoresLateDisconnectFromOldHost() throws {
        let mount = PlaybackPresentationHostMount()
        let hostA = PlaybackPresentationHostController()
        let hostB = PlaybackPresentationHostController()
        _ = hostA.view
        _ = hostB.view

        var hostBLayer: AVPlayerLayer?
        hostB.onPresentationMounted = { _, layer in hostBLayer = layer }

        let context = AVPlayerPresentationContext(player: AVPlayer())
        let presentation = IdentifiedPlaybackPresentation(
            identity: presentationIdentity(nonce: 10),
            presentation: .avPlayer(context)
        )

        mount.connect(to: hostA)
        mount.attach(presentation)
        XCTAssertEqual(hostA.mountedIdentity, presentation.identity)

        // Reconnecting to hostB transfers the mounted presentation and unmounts hostA.
        mount.connect(to: hostB)
        XCTAssertNil(hostA.mountedIdentity)
        XCTAssertEqual(hostB.mountedIdentity, presentation.identity)
        XCTAssertTrue(hostBLayer?.player === context.player)

        // A late disconnect from hostA must not unmount hostB.
        mount.disconnect(from: hostA)
        XCTAssertEqual(hostB.mountedIdentity, presentation.identity)
        XCTAssertTrue(hostBLayer?.player === context.player)

        // Detaching an unrelated presentation leaves hostB intact.
        let unrelated = IdentifiedPlaybackPresentation(
            identity: presentationIdentity(nonce: 99),
            presentation: .sampleBuffer(PlaybackPresentationContext())
        )
        mount.detach(unrelated)
        XCTAssertEqual(hostB.mountedIdentity, presentation.identity)

        // Detaching the matching presentation clears hostB and desired state.
        mount.detach(presentation)
        XCTAssertNil(hostB.mountedIdentity)
        XCTAssertNil(hostBLayer?.player)

        // Re-attaching and calling detachAll clears everything cleanly.
        mount.attach(presentation)
        XCTAssertEqual(hostB.mountedIdentity, presentation.identity)
        mount.detachAll()
        XCTAssertNil(hostB.mountedIdentity)
    }

    private func presentationIdentity(nonce: UInt64) -> PresentationIdentity {
        let session = PlaybackSessionIdentity(
            sessionID: 1,
            requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let backend = PlaybackBackendIdentity(
            sessionIdentity: session,
            backendGeneration: nonce
        )
        return PresentationIdentity(
            sessionIdentity: session,
            backendIdentity: backend,
            outputLifecycleEpoch: OutputLifecycleEpoch(
                backendIdentity: backend,
                outputNonce: nonce
            ),
            itemGeneration: OutputItemGeneration(rawValue: nonce),
            presentationNonce: nonce
        )
    }
}
