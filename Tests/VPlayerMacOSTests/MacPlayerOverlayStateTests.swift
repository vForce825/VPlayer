// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif

@MainActor
final class MacPlayerOverlayStateTests: XCTestCase {
    func testKeyboardFocusKeepsSidebarOpenAfterPointerLeaves() async throws {
        let overlay = MacPlayerOverlayState(delay: .milliseconds(20))
        overlay.interact(paused: false, revealSidebar: true)
        overlay.sidebarHasFocus = true
        overlay.holdsSidebarOpen = false
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(overlay.sidebarVisible)
        overlay.sidebarHasFocus = false
        overlay.scheduleAutoHide(paused: false)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(overlay.sidebarVisible)
    }

    func testOverlayAutoHidesAndMouseActivityRestoresEnabledInformation() async throws {
        let overlay = MacPlayerOverlayState(delay: .milliseconds(30))
        XCTAssertFalse(overlay.sidebarVisible)
        overlay.interact(paused: false, revealSidebar: true)
        XCTAssertTrue(overlay.sidebarVisible)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertFalse(overlay.controlsVisible)
        XCTAssertFalse(overlay.informationVisible)
        XCTAssertFalse(overlay.sidebarVisible)
        overlay.interact(paused: false)
        XCTAssertTrue(overlay.controlsVisible)
        XCTAssertTrue(overlay.informationVisible)
        XCTAssertFalse(overlay.sidebarVisible)
        overlay.toggleSidebar(paused: false)
        XCTAssertTrue(overlay.sidebarVisible)
        overlay.cancel()
    }

    func testManualInformationDismissalSurvivesMouseMovementAndCanBeReopened() {
        let overlay = MacPlayerOverlayState()
        overlay.toggleInformation(paused: false)
        overlay.interact(paused: false)
        XCTAssertFalse(overlay.informationVisible)
        overlay.toggleInformation(paused: false)
        XCTAssertTrue(overlay.informationVisible)
        overlay.cancel()
    }

    func testPauseAndControlHoverPreventAutomaticDismissal() async throws {
        let overlay = MacPlayerOverlayState(delay: .milliseconds(30))
        overlay.interact(paused: true)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(overlay.controlsVisible)
        overlay.holdsControlsOpen = true
        overlay.interact(paused: false)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(overlay.controlsVisible)
        overlay.holdsControlsOpen = false
        overlay.holdsSidebarOpen = true
        overlay.interact(paused: false, revealSidebar: true)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(overlay.sidebarVisible)
        overlay.cancel()
    }

    func testPointerMovementReusesSingleAutoHideTaskWithoutThrashing() async throws {
        let overlay = MacPlayerOverlayState(delay: .milliseconds(50))
        overlay.interact(paused: false)
        XCTAssertEqual(overlay.hideTaskCreationCountForTesting, 1)
        for step in 1...15 {
            overlay.pointerMoved(to: CGPoint(x: Double(step * 4), y: 20), paused: false)
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(overlay.hideTaskCreationCountForTesting, 1)
        XCTAssertTrue(overlay.controlsVisible)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(overlay.controlsVisible)
        XCTAssertFalse(overlay.informationVisible)
    }

    func testPointerMoveAtDismissedLocationIsIgnoredUntilPointerActuallyMoves() {
        let overlay = MacPlayerOverlayState()
        let dismissedAt = CGPoint(x: 120, y: 80)
        overlay.hide(pointerLocation: dismissedAt)
        XCTAssertFalse(overlay.hasVisibleOverlay)

        overlay.pointerMoved(to: dismissedAt, paused: false)
        XCTAssertFalse(overlay.hasVisibleOverlay, "Layout-induced hover at same coordinate must not undo Escape hide")

        overlay.pointerMoved(to: CGPoint(x: 124, y: 80), paused: false)
        XCTAssertTrue(overlay.controlsVisible)
        XCTAssertTrue(overlay.informationVisible)
        overlay.cancel()
    }

    func testClosingSidebarWhileHoveringClearsHoldAndAllowsAutoHide() async throws {
        let overlay = MacPlayerOverlayState(delay: .milliseconds(30))
        overlay.toggleSidebar(paused: false)
        XCTAssertTrue(overlay.sidebarVisible)
        overlay.holdsSidebarOpen = true
        overlay.toggleSidebar(paused: false)
        XCTAssertFalse(overlay.sidebarVisible)
        XCTAssertFalse(overlay.holdsSidebarOpen)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertFalse(overlay.controlsVisible)
    }

    func testHasVisibleOverlayReflectsHiddenState() {
        let overlay = MacPlayerOverlayState()
        XCTAssertTrue(overlay.hasVisibleOverlay)
        overlay.hide(pointerLocation: CGPoint(x: 10, y: 10))
        XCTAssertFalse(overlay.hasVisibleOverlay)
    }

    func testOverlayCarryOverPreservesInformationSidebarFocusAndDropsHiddenSidebarHold() {
        let hiddenSource = MacPlayerOverlayState()
        hiddenSource.holdsSidebarOpen = true
        hiddenSource.sidebarHasFocus = false
        let hiddenSnapshot = hiddenSource.snapshotForChannelSwitch()
        XCTAssertFalse(hiddenSnapshot.sidebarVisible)
        XCTAssertFalse(hiddenSnapshot.holdsSidebarOpen)
        hiddenSource.cancel()

        let source = MacPlayerOverlayState()
        source.toggleInformation(paused: false)
        source.toggleSidebar(paused: false)
        source.holdsSidebarOpen = true
        source.sidebarHasFocus = true
        let snapshot = source.snapshotForChannelSwitch()
        source.cancel()

        let destination = MacPlayerOverlayState()
        destination.applyChannelSwitchCarryOver(snapshot, paused: false)
        XCTAssertFalse(destination.informationEnabled)
        XCTAssertFalse(destination.informationVisible)
        XCTAssertTrue(destination.sidebarVisible)
        XCTAssertTrue(destination.holdsSidebarOpen)
        XCTAssertTrue(destination.sidebarHasFocus)
        destination.cancel()
    }
}
