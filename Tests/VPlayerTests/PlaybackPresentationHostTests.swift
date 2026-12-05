// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

#if !os(macOS)
import AVFoundation
import AVKit
import UIKit
import XCTest
@testable import VPlayer
@testable import VPlayerPlayback

@MainActor
final class PlaybackPresentationHostTests: XCTestCase {
    func testProductionHostRemovesOldWrapperBeforeConstructingReplacementAndDoesNotDeduplicateDifferentContext() {
        let firstController = AVPlayerViewController()
        let secondController = AVPlayerViewController()
        let thirdController = AVPlayerViewController()
        let sampleContext = PlaybackPresentationContext()
        let sampleView = sampleContext.makeVideoView()
        var factoryCallCount = 0

        let host = PlaybackPresentationHostController(avPlayerControllerFactory: {
            switch factoryCallCount {
            case 0:
                factoryCallCount = 1
                return firstController
            case 1:
                XCTAssertNil(firstController.player, "构造B前必须先解除A的player")
                XCTAssertNil(firstController.parent, "构造B前必须先移除A的child关系")
                XCTAssertNil(firstController.view.superview, "构造B前必须先移除A的view")
                factoryCallCount = 2
                return secondController
            case 2:
                XCTAssertNil(sampleView.superview, "构造AVPlayer wrapper前必须先移除SampleBuffer view")
                factoryCallCount = 3
                return thirdController
            default:
                XCTFail("每次有效替换只能构造一个AVPlayerViewController")
                return AVPlayerViewController()
            }
        })
        host.loadViewIfNeeded()
        let first = identifiedAVPlayer(nonce: 1)
        let second = identifiedAVPlayer(nonce: 2)

        host.replace(with: first)
        XCTAssertTrue(firstController.parent === host)
        XCTAssertTrue(firstController.view.isDescendant(of: host.view))

        host.replace(with: second)
        XCTAssertEqual(factoryCallCount, 2)
        XCTAssertTrue(secondController.parent === host)
        XCTAssertTrue(secondController.view.isDescendant(of: host.view))

        let sharedIdentity = presentationIdentity(nonce: 3)
        host.replace(with: IdentifiedPlaybackPresentation(
            identity: sharedIdentity,
            presentation: .sampleBuffer(sampleContext)
        ))
        XCTAssertNil(secondController.parent)
        XCTAssertTrue(sampleView.isDescendant(of: host.view))

        let replacementContext = AVPlayerPresentationContext(player: AVPlayer())
        host.replace(with: IdentifiedPlaybackPresentation(
            identity: sharedIdentity,
            presentation: .avPlayer(replacementContext)
        ))

        XCTAssertEqual(factoryCallCount, 3, "相同identity但不同context仍必须更换wrapper")
        XCTAssertFalse(sampleView.isDescendant(of: host.view))
        XCTAssertTrue(thirdController.parent === host)
        XCTAssertTrue(thirdController.player === replacementContext.player)
        XCTAssertEqual(host.mountedIdentity, sharedIdentity)
    }

    #if os(tvOS)
    func testLateAVPlayerDismantleOnlyDetachesItsExpectedController() {
        let context = AVPlayerPresentationContext(player: AVPlayer())
        let oldController = AVPlayerViewController()
        let currentController = AVPlayerViewController()
        let oldCoordinator = AVPlayerPlayerView.Coordinator(context: context)

        context.attach(to: oldController)
        context.attach(to: currentController)
        XCTAssertNil(oldController.player)
        XCTAssertTrue(currentController.player === context.player)

        AVPlayerPlayerView.dismantleUIViewController(
            oldController,
            coordinator: oldCoordinator
        )

        XCTAssertTrue(
            currentController.player === context.player,
            "迟到的A dismantle不得清除当前B"
        )
    }

    func testAVPlayerControllerDisablesSystemControls() {
        let context = AVPlayerPresentationContext(player: AVPlayer())

        let controller = AVPlayerPlayerView.makeController(context: context)

        XCTAssertFalse(controller.showsPlaybackControls)
        XCTAssertTrue(controller.player === context.player)

        let identified = identifiedAVPlayer(nonce: 401)
        guard case let .avPlayer(mountedContext) = identified.presentation else {
            return XCTFail("fixture不是AVPlayer presentation")
        }
        let mountedController = AVPlayerPlayerView.makeController(context: mountedContext)
        DefaultPlaybackPresentationMount().detach(identified)
        XCTAssertNil(mountedController.player)
    }
    #endif

    func testLateOuterHostDisconnectOnlyUninstallsItsExpectedHost() {
        let mount = PlaybackPresentationHostMount()
        let controllerA = AVPlayerViewController()
        let controllerB = AVPlayerViewController()
        let hostA = PlaybackPresentationHostController(
            avPlayerControllerFactory: { controllerA }
        )
        let hostB = PlaybackPresentationHostController(
            avPlayerControllerFactory: { controllerB }
        )
        hostA.loadViewIfNeeded()
        hostB.loadViewIfNeeded()
        let presentation = identifiedAVPlayer(nonce: 10)

        mount.connect(to: hostA)
        mount.attach(presentation)
        XCTAssertTrue(controllerA.parent === hostA)

        mount.connect(to: hostB)
        XCTAssertNil(controllerA.parent)
        XCTAssertTrue(controllerB.parent === hostB)
        XCTAssertTrue(controllerB.player === avPlayerContext(in: presentation)?.player)

        mount.disconnect(from: hostA)

        XCTAssertEqual(hostB.mountedIdentity, presentation.identity)
        XCTAssertTrue(controllerB.parent === hostB)
        XCTAssertTrue(
            controllerB.player === avPlayerContext(in: presentation)?.player,
            "迟到的外层A uninstall不得拆除当前B"
        )
    }

    func testOuterHostCoordinatorIsMountAndLateDismantleStillProtectsNewHost() {
        let mount = PlaybackPresentationHostMount()
        let coordinator = PlaybackPresentationHostView(mount: mount).makeCoordinator()
        XCTAssertTrue(coordinator === mount,
                      "SwiftUI coordinator必须直接复用既有mount，不得再分配包装对象")
        let hostA = PlaybackPresentationHostController()
        let hostB = PlaybackPresentationHostController()
        hostA.loadViewIfNeeded()
        hostB.loadViewIfNeeded()
        let presentation = identifiedAVPlayer(nonce: 11)
        mount.connect(to: hostA)
        mount.attach(presentation)
        mount.connect(to: hostB)

        PlaybackPresentationHostView.dismantleUIViewController(
            hostA, coordinator: coordinator)

        XCTAssertEqual(hostB.mountedIdentity, presentation.identity,
                       "迟到dismantle仍须按expected host保护新host")
    }

    private func identifiedAVPlayer(nonce: UInt64) -> IdentifiedPlaybackPresentation {
        IdentifiedPlaybackPresentation(
            identity: presentationIdentity(nonce: nonce),
            presentation: .avPlayer(AVPlayerPresentationContext(player: AVPlayer()))
        )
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

    private func avPlayerContext(
        in presentation: IdentifiedPlaybackPresentation
    ) -> AVPlayerPresentationContext? {
        guard case let .avPlayer(context) = presentation.presentation else { return nil }
        return context
    }
}
#endif
