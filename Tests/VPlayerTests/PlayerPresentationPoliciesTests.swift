// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerPlayback

@MainActor
final class PlayerPresentationPoliciesTests: XCTestCase {
    func testTransportControlsAutoHideOnlyDuringSteadyPlayback() {
        let request = makeRequest()
        let failure = PlaybackFailure(code: "demux.open", userMessage: "failed")

        // Steady playback is timed; preparing and paused are pinned. Terminal
        // states must remove the transport and channel overlays entirely.
        XCTAssertFalse(PlayerControlsVisibilityPolicy.staysVisible(for: .playing(request)))
        XCTAssertTrue(PlayerControlsVisibilityPolicy.staysVisible(for: .idle))
        XCTAssertTrue(PlayerControlsVisibilityPolicy.staysVisible(for: .preparing(request)))
        XCTAssertTrue(PlayerControlsVisibilityPolicy.staysVisible(for: .buffering(request)))
        XCTAssertTrue(PlayerControlsVisibilityPolicy.staysVisible(for: .recovering(request)))
        XCTAssertTrue(PlayerControlsVisibilityPolicy.staysVisible(for: .paused(request)))
        XCTAssertFalse(PlayerControlsVisibilityPolicy.staysVisible(for: .stopped))
        XCTAssertFalse(PlayerControlsVisibilityPolicy.staysVisible(for: .failed(failure)))
        XCTAssertEqual(PlayerControlsVisibilityPolicy.idleTimeout, .seconds(3))
    }

    func testOverlayVisibilityModeSeparatesHiddenPinnedAndTimedStates() {
        let request = makeRequest()
        let failure = PlaybackFailure(code: "demux.open", userMessage: "failed")

        XCTAssertEqual(
            PlayerControlsVisibilityPolicy.mode(for: .failed(failure)),
            .hidden
        )
        XCTAssertEqual(
            PlayerControlsVisibilityPolicy.mode(for: .stopped),
            .hidden
        )
        XCTAssertEqual(
            PlayerControlsVisibilityPolicy.mode(for: .preparing(request)),
            .pinned
        )
        XCTAssertEqual(
            PlayerControlsVisibilityPolicy.mode(for: .buffering(request)),
            .pinned
        )
        XCTAssertEqual(
            PlayerControlsVisibilityPolicy.mode(for: .recovering(request)),
            .pinned
        )
        XCTAssertEqual(
            PlayerControlsVisibilityPolicy.mode(for: .paused(request)),
            .pinned
        )
        XCTAssertEqual(
            PlayerControlsVisibilityPolicy.mode(for: .playing(request)),
            .timed
        )
        XCTAssertFalse(
            PlayerControlsVisibilityPolicy.mountsOverlays(for: .failed(failure))
        )
        XCTAssertFalse(
            PlayerControlsVisibilityPolicy.mountsOverlays(for: .stopped)
        )
        XCTAssertTrue(
            PlayerControlsVisibilityPolicy.mountsOverlays(for: .preparing(request))
        )
        XCTAssertTrue(
            PlayerControlsVisibilityPolicy.mountsOverlays(for: .buffering(request))
        )
        XCTAssertTrue(
            PlayerControlsVisibilityPolicy.mountsOverlays(for: .recovering(request))
        )
        XCTAssertTrue(
            PlayerControlsVisibilityPolicy.mountsOverlays(for: .paused(request))
        )
        XCTAssertTrue(
            PlayerControlsVisibilityPolicy.mountsOverlays(for: .playing(request))
        )
    }

    func testAutoHideStateChangesKeyForTerminalStateWakeAndMediaEvents() {
        var state = PlayerControlsVisibilityState(mode: .timed, wakeRevision: 7)
        let playingKey = state.key

        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(PlayerControlsAutoHidePolicy.shouldSleep(for: playingKey))
        XCTAssertTrue(
            PlayerControlsAutoHidePolicy.shouldHide(after: playingKey, current: playingKey)
        )

        state.apply(.stateChanged(.pinned))
        let pausedKey = state.key
        XCTAssertNotEqual(pausedKey, playingKey)
        XCTAssertTrue(state.isVisible)
        XCTAssertFalse(PlayerControlsAutoHidePolicy.shouldSleep(for: pausedKey))
        XCTAssertFalse(
            PlayerControlsAutoHidePolicy.shouldHide(after: playingKey, current: pausedKey)
        )
        state.apply(.stateChanged(.pinned))
        XCTAssertEqual(state.key, pausedKey)
        state.apply(.mediaInformationBecameAvailable)
        XCTAssertEqual(state.key, pausedKey)

        state.apply(.stateChanged(.hidden))
        let stoppedKey = state.key
        XCTAssertNotEqual(stoppedKey, pausedKey)
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(PlayerControlsAutoHidePolicy.shouldSleep(for: stoppedKey))

        state.apply(.stateChanged(.timed))
        let resumedKey = state.key
        XCTAssertTrue(state.isVisible)
        state.apply(.mediaInformationBecameAvailable)
        let mediaReadyKey = state.key
        XCTAssertNotEqual(mediaReadyKey, resumedKey)
        state.apply(.userInteraction)
        XCTAssertNotEqual(state.key, mediaReadyKey)
        XCTAssertTrue(state.isVisible)
    }

    func testVisibilityReducerKeepsPinnedInteractionVisibleWithoutStartingATimer() {
        var state = PlayerControlsVisibilityState(mode: .pinned, wakeRevision: 11)
        let pinnedKey = state.key

        state.apply(.userInteraction)

        XCTAssertEqual(state.key, pinnedKey)
        XCTAssertTrue(state.isVisible)
        XCTAssertFalse(PlayerControlsAutoHidePolicy.shouldSleep(for: state.key))
    }

    func testTimeoutCompletionOnlyHidesTheCurrentTimedKey() {
        var state = PlayerControlsVisibilityState(mode: .timed, wakeRevision: 3)
        let originalKey = state.key

        state.apply(.userInteraction)
        let currentKey = state.key
        XCTAssertNotEqual(currentKey, originalKey)

        state.apply(.timeoutCompleted(originalKey))
        XCTAssertTrue(state.isVisible)

        state.apply(.timeoutCompleted(currentKey))
        XCTAssertFalse(state.isVisible)

        state.apply(.stateChanged(.pinned))
        state.apply(.timeoutCompleted(currentKey))
        XCTAssertTrue(state.isVisible)

        state.apply(.stateChanged(.hidden))
        state.apply(.timeoutCompleted(currentKey))
        XCTAssertFalse(state.isVisible)
    }

    func testPlayPauseCommandWakesBeforeTogglingPlayback() {
        var wakeRevision = 0
        var events: [String] = []

        PlayerControlsCommandPolicy.handlePlayPause(
            wake: {
                wakeRevision += 1
                events.append("wake:\(wakeRevision)")
            },
            toggle: {
                events.append("toggle:\(wakeRevision)")
            }
        )

        XCTAssertEqual(events, ["wake:1", "toggle:1"])
    }

    func testIdleTimerIsDisabledOnlyWhilePreparingOrPlaying() {
        let request = makeRequest()
        let failure = PlaybackFailure(code: "demux.open", userMessage: "failed")

        XCTAssertFalse(PlaybackIdleTimerPolicy.isDisabled(for: .idle))
        XCTAssertTrue(PlaybackIdleTimerPolicy.isDisabled(for: .preparing(request)))
        XCTAssertTrue(PlaybackIdleTimerPolicy.isDisabled(for: .buffering(request)))
        XCTAssertTrue(PlaybackIdleTimerPolicy.isDisabled(for: .recovering(request)))
        XCTAssertTrue(PlaybackIdleTimerPolicy.isDisabled(for: .playing(request)))
        XCTAssertFalse(PlaybackIdleTimerPolicy.isDisabled(for: .paused(request)))
        XCTAssertFalse(PlaybackIdleTimerPolicy.isDisabled(for: .stopped))
        XCTAssertFalse(PlaybackIdleTimerPolicy.isDisabled(for: .failed(failure)))
    }

    func testFailureActionPolicyShowsRetryOnlyForTheSameRequestDisposition() {
        for (disposition, expected) in [
            (PlaybackRetryDisposition.retrySameRequest, true),
            (.chooseAnotherChannel, false),
            (.doNotRetry, false),
        ] {
            XCTAssertEqual(
                PlayerFailureActionPolicy.showsRetry(for: PlaybackFailure(
                    code: "fixture.failure",
                    userMessage: "播放失败。",
                    retryDisposition: disposition
                )),
                expected
            )
        }
    }

    func testPlayerLifecycleStopsOnlyWhenDisappearanceIsNotCausedBySettingsSheet() {
        XCTAssertFalse(
            FullScreenPlayerLifecyclePolicy.shouldStopOnDisappear(
                isPresentingSettings: true
            )
        )
        XCTAssertTrue(
            FullScreenPlayerLifecyclePolicy.shouldStopOnDisappear(
                isPresentingSettings: false
            )
        )
    }

    private func makeRequest() -> PlaybackRequest {
        PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "fixture",
            streamURL: URL(string: "https://fixture.invalid/live")
                ?? URL(fileURLWithPath: "/fixture.invalid/live"),
            title: "Fixture"
        )
    }
}
