// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import UIKit
import XCTest
@testable import VPlayer
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class IOSPlaybackSessionTests: XCTestCase {
    func testMinimizingAndRestoringKeepsSameModelAndRemoteStopRetiresSession() async {
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "synthetic",
            streamURL: URL(string: "https://example.invalid/live")!, title: "Synthetic")
        let session = IOSPlaybackSession(presentation: PlayerChannelPresentation(request: request,
            logoURL: nil, programmes: []), dependencies: .uiTesting(playbackFixture: nil))
        let model = session.model
        session.start()
        for _ in 0..<100 {
            if case .playing = model.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .playing = model.state else { XCTFail("Fixture did not start"); session.close(); return }
        let now = Date()
        let programme = Programme(id: "tomorrow", xmltvChannelID: "news", start: now,
            stop: now.addingTimeInterval(3_600), title: "次日节目", subtitle: nil,
            summary: nil, categories: [])
        let updated = PlayerChannelPresentation(request: request, logoURL: nil, programmes: [programme])
        session.updatePresentation(updated)
        XCTAssertEqual(session.presentation, updated)
        XCTAssertTrue(session.model === model, "节目单更新应沿用播放会话")
        guard case .playing = model.state else { XCTFail("更新节目单中断了播放"); session.close(); return }
        let otherRequest = PlaybackRequest(sourceProfileID: UUID(), channelID: "other",
            streamURL: URL(string: "https://example.invalid/other")!, title: "其他频道")
        session.updatePresentation(.init(request: otherRequest, logoURL: nil, programmes: []))
        XCTAssertEqual(session.presentation, updated, "旧会话不能接受其他频道的更新")
        session.isFullScreenPresented = false
        session.showFullScreen()
        session.start() // Reappearing must not register another playback owner.
        XCTAssertTrue(session.model === model)
        XCTAssertFalse(session.isClosing)
        await model.stopFromNowPlaying()
        for _ in 0..<100 {
            if session.isClosing { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.isClosing)
        XCTAssertFalse(session.isFullScreenPresented)
        session.close()
    }

    func testRestoreFullScreenTimeoutResetsFullScreenPresentedBeforeCompletion() async {
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "restore-timeout",
            streamURL: URL(string: "https://example.invalid/live")!, title: "Timeout")
        let session = IOSPlaybackSession(presentation: PlayerChannelPresentation(request: request,
            logoURL: nil, programmes: []), dependencies: .uiTesting(playbackFixture: nil),
            restorePollInterval: .milliseconds(5), restoreMaxAttempts: 4)
        defer { session.close() }
        var prepareCalls = 0
        session.onPrepareForFullScreenRestore = { prepareCalls += 1 }
        session.isFullScreenPresented = false

        var presentedDuringCompletion: Bool?
        let restored: Bool = await withCheckedContinuation { continuation in
            session.restoreFullScreen { success in
                presentedDuringCompletion = session.isFullScreenPresented
                continuation.resume(returning: success)
            }
        }
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertFalse(restored, "Blocked cover presentation must time out cleanly")
        XCTAssertEqual(presentedDuringCompletion, false,
            "isFullScreenPresented must be reset to false before completion(false) so the mini-bar reappears")
        XCTAssertFalse(session.isFullScreenPresented)
    }

    func testRestoreFullScreenRejectsStaleCoverAndWaitsForFreshContainerMount() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "restore-race",
            streamURL: URL(string: "https://example.invalid/live")!, title: "Race")
        let session = IOSPlaybackSession(presentation: PlayerChannelPresentation(request: request,
            logoURL: nil, programmes: []), dependencies: .uiTesting(playbackFixture: nil),
            restorePollInterval: .milliseconds(5), restoreMaxAttempts: 80)
        defer { session.close() }

        let oldContainer = IOSPlaybackHostContainerController()
        root.addChild(oldContainer)
        oldContainer.view.frame = root.view.bounds
        root.view.addSubview(oldContainer.view)
        oldContainer.didMove(toParent: root)
        oldContainer.attach(session: session)
        XCTAssertTrue(session.isHostActivelyPresented)

        // Simulate PiP having minimized full-screen while the old cover is still mounted/dismissing.
        session.isFullScreenPresented = false

        var completedResult: Bool?
        session.restoreFullScreen { success in
            completedResult = success
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(completedResult, "restoreFullScreen must not pass prematurely against the still-mounted old cover")

        // Mount a fresh cover container and verify reparenting + late old dismantle cannot strip host.
        let newContainer = IOSPlaybackHostContainerController()
        root.addChild(newContainer)
        newContainer.view.frame = root.view.bounds
        root.view.addSubview(newContainer.view)
        newContainer.didMove(toParent: root)
        newContainer.attach(session: session)
        oldContainer.detachIfOwned()
        XCTAssertTrue(session.host.parent === newContainer)
        XCTAssertTrue(session.host.view.superview === newContainer.view)
        XCTAssertTrue(session.isHostMounted)

        for _ in 0..<40 {
            if completedResult != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(completedResult, true, "restoreFullScreen must complete once the fresh container mounts")

        newContainer.detachIfOwned()
        XCTAssertNil(session.host.parent)
        XCTAssertFalse(session.isHostMounted)
    }

    func testClearingPiPMessageRestoresControlsAutoHideEligibility() {
        let target = PiPTestTarget()
        let coordinator = IOSPictureInPictureCoordinator(target: target, supportsPictureInPicture: { false })
        defer { coordinator.close() }
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "pip-msg",
            streamURL: URL(string: "https://example.invalid/live")!, title: "PiP Message")
        coordinator.start()
        XCTAssertNotNil(coordinator.message)
        XCTAssertFalse(IOSPlayerControlsVisibility.allowsAutoHide(state: .playing(request),
            isPresentingSettings: false, isVoiceOverRunning: false, isSceneActive: true,
            hasPlaybackMessage: coordinator.message != nil))
        coordinator.clearMessage()
        XCTAssertNil(coordinator.message)
        XCTAssertTrue(IOSPlayerControlsVisibility.allowsAutoHide(state: .playing(request),
            isPresentingSettings: false, isVoiceOverRunning: false, isSceneActive: true,
            hasPlaybackMessage: coordinator.message != nil))
    }

    func testRestoreFullScreenPreemptedByShowFullScreenOrNewerRestoreDoesNotClearFullScreenPresented() async throws {
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "restore-preempt",
            streamURL: URL(string: "https://example.invalid/live")!, title: "Preempt")
        let session = IOSPlaybackSession(presentation: PlayerChannelPresentation(request: request,
            logoURL: nil, programmes: []), dependencies: .uiTesting(playbackFixture: nil),
            restorePollInterval: .milliseconds(5), restoreMaxAttempts: 100)
        defer { session.close() }
        session.isFullScreenPresented = false

        var firstResult: Bool?
        session.restoreFullScreen { success in
            firstResult = success
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(firstResult)
        XCTAssertTrue(session.isFullScreenPresented)

        // Preempting with showFullScreen() cancels the old restore without resetting isFullScreenPresented.
        session.showFullScreen()
        for _ in 0..<40 {
            if firstResult != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(firstResult, false)
        XCTAssertTrue(session.isFullScreenPresented,
            "A cancelled older restore must not clear isFullScreenPresented after showFullScreen()")

        // Preempting an in-flight restore with a newer restore also preserves isFullScreenPresented.
        session.isFullScreenPresented = false
        var secondResult: Bool?
        var thirdResult: Bool?
        session.restoreFullScreen { secondResult = $0 }
        try await Task.sleep(for: .milliseconds(15))
        session.restoreFullScreen { thirdResult = $0 }
        for _ in 0..<40 {
            if secondResult != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(secondResult, false)
        XCTAssertTrue(session.isFullScreenPresented,
            "Preempting with a newer restoreFullScreen must keep isFullScreenPresented true")
        XCTAssertNil(thirdResult)
    }

    func testIsHostActivelyPresentedReflectsHiddenWindowAndHiddenView() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "host-active",
            streamURL: URL(string: "https://example.invalid/live")!, title: "Host Active")
        let session = IOSPlaybackSession(presentation: PlayerChannelPresentation(request: request,
            logoURL: nil, programmes: []), dependencies: .uiTesting(playbackFixture: nil))
        defer { session.close() }

        XCTAssertFalse(session.isHostActivelyPresented, "Unmounted host is not actively presented")

        let container = IOSPlaybackHostContainerController()
        root.addChild(container)
        container.view.frame = root.view.bounds
        root.view.addSubview(container.view)
        container.didMove(toParent: root)
        container.attach(session: session)
        XCTAssertTrue(session.isHostActivelyPresented)

        window.isHidden = true
        XCTAssertFalse(session.isHostActivelyPresented, "Hidden window must report host not actively presented")

        window.isHidden = false
        XCTAssertTrue(session.isHostActivelyPresented)

        session.host.view.isHidden = true
        XCTAssertFalse(session.isHostActivelyPresented, "Hidden host view must report host not actively presented")

        session.host.view.isHidden = false
        XCTAssertTrue(session.isHostActivelyPresented)
        container.detachIfOwned()
        XCTAssertFalse(session.isHostActivelyPresented)
    }

    func testBackgroundAutoPiPKeepsFullScreenPresentedWhileForegroundMinimizes() {
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "pip-background",
            streamURL: URL(string: "https://example.invalid/live")!, title: "Background PiP")

        let backgroundSession = IOSPlaybackSession(
            presentation: PlayerChannelPresentation(request: request, logoURL: nil, programmes: []),
            dependencies: .uiTesting(playbackFixture: nil),
            isApplicationActive: { false }
        )
        defer { backgroundSession.close() }

        XCTAssertTrue(backgroundSession.isFullScreenPresented)
        backgroundSession.pictureInPicture.onStarted?()
        XCTAssertTrue(backgroundSession.isFullScreenPresented,
            "退出到主屏幕触发的后台自动画中画不得收起全屏宿主，避免拆离 AVSampleBufferDisplayLayer")

        let foregroundSession = IOSPlaybackSession(
            presentation: PlayerChannelPresentation(request: request, logoURL: nil, programmes: []),
            dependencies: .uiTesting(playbackFixture: nil),
            isApplicationActive: { true }
        )
        defer { foregroundSession.close() }

        foregroundSession.pictureInPicture.onStarted?()
        XCTAssertFalse(foregroundSession.isFullScreenPresented,
            "前台主动进入画中画应继续收起全屏以方便应用内浏览频道")
    }
}
