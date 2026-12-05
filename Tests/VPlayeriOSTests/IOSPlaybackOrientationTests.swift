// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import UIKit
import XCTest
@testable import VPlayer
@testable import VPlayerPlayback

@MainActor
final class IOSPlaybackOrientationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "IOSPlaybackOrientationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testNilSceneLookupReturnsNil() {
        XCTAssertNil(IOSWindowSceneDelegate.delegate(for: nil))
    }

    func testBindTracksForceLandscapeAcrossFullScreenPiPPreferenceAndSessionClose() async throws {
        let scene = try activeWindowScene()
        let window = makeWindow(in: scene)
        defer { teardown(window) }

        let settings = PlaybackSettingsStore(defaults: defaults)
        let sessionBox = IOSActivePlaybackSessionBox()
        let session = makeSession(settings: settings)
        defer { session.close() }

        let delegate = IOSWindowSceneDelegate()
        let owner = UUID()
        delegate.bind(owner: owner, playback: settings, sessionBox: sessionBox, window: window)
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)

        // Enabling forceLandscape without an active session keeps all orientations.
        settings.forceLandscapePlayback = true
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)

        // Assigning an active full-screen session locks landscape.
        sessionBox.session = session
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .landscape)

        // Entering PiP (minimizing full-screen) unlocks orientation.
        session.isFullScreenPresented = false
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)

        // Returning to full-screen restores landscape lock.
        session.isFullScreenPresented = true
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .landscape)

        // Disabling the preference unlocks immediately.
        settings.forceLandscapePlayback = false
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)

        // Re-enabling locks again; closing the session unlocks.
        settings.forceLandscapePlayback = true
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .landscape)

        delegate.sceneDidBecomeActive(scene)
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .landscape)

        session.close()
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)

        delegate.release(owner: owner, window: window)
    }

    func testReleaseRequiresMatchingOwnerAndStopsFurtherObservation() async throws {
        let scene = try activeWindowScene()
        let window = makeWindow(in: scene)
        defer { teardown(window) }

        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.forceLandscapePlayback = true
        let sessionBox = IOSActivePlaybackSessionBox()
        let session = makeSession(settings: settings)
        defer { session.close() }
        sessionBox.session = session

        let delegate = IOSWindowSceneDelegate()
        let owner = UUID()
        delegate.bind(owner: owner, playback: settings, sessionBox: sessionBox, window: window)
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .landscape)

        // Wrong owner must not unlock orientation or clear binding.
        delegate.release(owner: UUID(), window: window)
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .landscape)

        // Matching owner unlocks orientation and stops reacting to later mutations.
        delegate.release(owner: owner, window: window)
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)

        settings.forceLandscapePlayback = false
        settings.forceLandscapePlayback = true
        await settleObservation()
        XCTAssertEqual(delegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)
    }

    func testOrientationViewBindsThroughHostSceneDelegateAndSceneDisconnectResetsLock() async throws {
        let scene = try activeWindowScene()
        let window = makeWindow(in: scene)
        defer { teardown(window) }

        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.forceLandscapePlayback = true
        let sessionBox = IOSActivePlaybackSessionBox()
        let session = makeSession(settings: settings)
        defer { session.close() }
        sessionBox.session = session

        // 1. Exercise IOSPlaybackOrientationView binding/detaching through the real host delegate.
        if let hostDelegate = IOSWindowSceneDelegate.delegate(for: scene) {
            let orientationView = IOSPlaybackOrientationView()
            window.rootViewController?.view.addSubview(orientationView)
            orientationView.update(playback: settings, sessionBox: sessionBox)
            await settleObservation()
            XCTAssertEqual(hostDelegate.supportedInterfaceOrientations(for: scene), .landscape)

            IOSPlaybackOrientationPreference.dismantleUIView(orientationView, coordinator: ())
            await settleObservation()
            XCTAssertEqual(hostDelegate.supportedInterfaceOrientations(for: scene), .allButUpsideDown)
        }

        // 2. Exercise sceneDidDisconnect on a standalone delegate instance.
        let standalone = IOSWindowSceneDelegate()
        standalone.bind(owner: UUID(), playback: settings, sessionBox: sessionBox, window: window)
        XCTAssertEqual(standalone.supportedInterfaceOrientations(for: scene), .landscape)

        standalone.sceneDidDisconnect(scene)
        XCTAssertEqual(standalone.supportedInterfaceOrientations(for: scene), .allButUpsideDown)

        settings.forceLandscapePlayback = false
        settings.forceLandscapePlayback = true
        await settleObservation()
        XCTAssertEqual(standalone.supportedInterfaceOrientations(for: scene), .allButUpsideDown)
    }

    private func activeWindowScene() throws -> UIWindowScene {
        try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "Hosted iOS orientation test requires an active UIWindowScene"
        )
    }

    private func makeWindow(in scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIViewController()
        window.isHidden = false
        return window
    }

    private func teardown(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func makeSession(settings: PlaybackSettingsStore) -> IOSPlaybackSession {
        let base = AppDependencies.uiTesting(playbackFixture: nil)
        let dependencies = AppDependencies(
            libraryStartup: base.libraryStartup,
            foregroundRefreshDriver: base.foregroundRefreshDriver,
            backgroundRefreshRegistrar: base.backgroundRefreshRegistrar,
            repository: base.repository,
            refresh: base.refresh,
            playbackSettings: settings,
            playbackEngine: base.playbackEngine
        )
        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "orientation-fixture",
            streamURL: URL(string: "https://example.invalid/live")!,
            title: "Orientation"
        )
        return IOSPlaybackSession(
            presentation: PlayerChannelPresentation(request: request, logoURL: nil, programmes: []),
            dependencies: dependencies
        )
    }

    private func settleObservation() async {
        for _ in 0..<10 {
            await Task.yield()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
