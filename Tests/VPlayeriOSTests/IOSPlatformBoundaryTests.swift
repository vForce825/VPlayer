// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CoreMedia
import UIKit
import XCTest
@testable import VPlayer
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class IOSPlatformBoundaryTests: XCTestCase {
    func testPhoneDisplayAdapterNeverSynthesizesTVSwitchEvents() throws {
        let recorder = DisplayModeRecorder()
        let context = PlaybackPresentationContext(displayModeFactory: { _, _, _ in
            recorder.created += 1
            return recorder
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "Hosted iOS boundary test requires the app window scene")
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let view = context.makeVideoView()
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264, width: 1920, height: 1080,
            extensions: nil, formatDescriptionOut: &format), noErr)
        let description = try XCTUnwrap(format)
        context.attach(to: window)
        context.attach(to: window)
        context.updateDisplayCriteria(formatDescription: description, outputFrameRate: 50)
        context.updateDisplayCriteria(formatDescription: description, outputFrameRate: 50)
        XCTAssertEqual(recorder.created, 1)
        XCTAssertEqual(recorder.rates, [50])
        context.teardown()
        context.updateDisplayCriteria(formatDescription: description, outputFrameRate: 60)
        context.attach(to: window)
        XCTAssertEqual(recorder.rates, [50])
        XCTAssertEqual(recorder.created, 1)
        XCTAssertTrue(view === context.makeVideoView())
        XCTAssertNil(view.windowDidChange)
    }

    func testBluetoothA2DPHFPAndLEStayOnLocalSampleBufferPathAcrossVisualActivity() async throws {
        let sdk = AudioSessionSDKSpy(categoryResults: [], multichannelFails: false,
            executor: ControlTaskRegistry().executor)
        let salt = try XCTUnwrap(AudioSessionEndpointSalt.make(using: sdk))
        for port in [AVAudioSession.Port.bluetoothA2DP, .bluetoothHFP, .bluetoothLE] {
            let route = GraphRouteSnapshot([.init(uid: "synthetic-headset",
                portType: port.rawValue as NSString, dataSource: .missing)])
            guard case let .available(ports, _, _) = AudioSessionBlockingCallLane.project(route, salt: salt) else {
                return XCTFail("Bluetooth endpoint projection failed")
            }
            XCTAssertEqual(ports, .bluetooth)
            XCTAssertFalse(ports.contains(.airPlay))
            let harness = RouteServiceTestHarness(initialPorts: ports)
            try await harness.acquireWithoutNotification()
            await harness.advanceThroughStabilityWindow()
            let visualGate = GPUVideoProcessingGate()
            for foreground in [true, false, true] {
                visualGate.setForeground(foreground)
                XCTAssertEqual(harness.committedBackend, .sampleBuffer)
            }
        }
    }

    func testPhoneStoreUsesApplicationSupportAndDeploymentLabel() throws {
        let url = try VPlayerModelContainer.persistentStoreRootURL()
        let expected = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        XCTAssertEqual(url, expected)
        XCTAssertEqual(VPlayerCore.deploymentTarget, "iOS 27.0")
    }

    func testPhoneBundleDeclaresBackgroundRefreshIdentifierAndFetchMode() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let modes = try XCTUnwrap(info["UIBackgroundModes"] as? [String])
        XCTAssertTrue(modes.contains("audio"))
        XCTAssertTrue(modes.contains("fetch"))
        let identifiers = try XCTUnwrap(info["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        XCTAssertTrue(identifiers.contains(BackgroundRefreshRegistrar.identifier))
    }

    func testRestoredOrientationPrefersPriorInterfaceOrientation() {
        XCTAssertEqual(IOSWindowSceneDelegate.restoredOrientationMask(for: .portrait), .portrait)
        XCTAssertEqual(IOSWindowSceneDelegate.restoredOrientationMask(for: .portraitUpsideDown), .portrait)
        XCTAssertEqual(IOSWindowSceneDelegate.restoredOrientationMask(for: .unknown), .portrait)
        XCTAssertEqual(IOSWindowSceneDelegate.restoredOrientationMask(for: nil), .portrait)
        XCTAssertEqual(IOSWindowSceneDelegate.restoredOrientationMask(for: .landscapeLeft), .landscapeLeft)
        XCTAssertEqual(IOSWindowSceneDelegate.restoredOrientationMask(for: .landscapeRight), .landscapeRight)
    }

    func testMiniPlayerActionResolvesFailureRetryLoadingAndPlayPauseStates() {
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "mini-fixture",
            streamURL: URL(string: "https://example.invalid/live")!, title: "Mini")
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .playing(request), isPaused: false, canControlPlayback: true),
            .playPause(isPaused: false)
        )
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .paused(request), isPaused: true, canControlPlayback: true),
            .playPause(isPaused: true)
        )
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .preparing(request), isPaused: false, canControlPlayback: false),
            .loading
        )
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .buffering(request), isPaused: false, canControlPlayback: true),
            .playPause(isPaused: false)
        )
        let retryable = PlaybackFailure(code: "net", userMessage: "网络错误", retryDisposition: .retrySameRequest)
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .failed(retryable), isPaused: false, canControlPlayback: false),
            .retry
        )
        let terminal = PlaybackFailure(code: "unsupported", userMessage: "不支持", retryDisposition: .doNotRetry)
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .failed(terminal), isPaused: false, canControlPlayback: false),
            .none
        )
        let switchChannel = PlaybackFailure(code: "gone", userMessage: "频道不可用", retryDisposition: .chooseAnotherChannel)
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .failed(switchChannel), isPaused: false, canControlPlayback: false),
            .none
        )
        XCTAssertEqual(
            IOSMiniPlayerAction.resolve(state: .stopped, isPaused: false, canControlPlayback: false),
            .none
        )
    }

    func testChannelBrowserSelectionRestoresSameMinimizedChannelAndPreservesPiPOnRejectedURL() {
        let profileID = UUID()
        let activeChannel = Channel(
            id: "ch-1",
            sourceProfileID: profileID,
            displayName: "CCTV-1",
            streamURL: URL(string: "https://example.invalid/cctv1.m3u8")!,
            tvgID: nil,
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 0
        )
        let multicastChannel = Channel(
            id: "ch-udp",
            sourceProfileID: profileID,
            displayName: "UDP",
            streamURL: URL(string: "udp://239.0.0.1:1234")!,
            tvgID: nil,
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 1
        )
        let otherHTTPChannel = Channel(
            id: "ch-2",
            sourceProfileID: profileID,
            displayName: "CCTV-2",
            streamURL: URL(string: "https://example.invalid/cctv2.m3u8")!,
            tvgID: nil,
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 2
        )

        XCTAssertEqual(
            IOSChannelBrowserSelectionPolicy.resolve(
                channel: activeChannel,
                activeSessionProfileID: profileID,
                activeSessionChannelID: "ch-1",
                isSessionClosing: false,
                isFullScreenPresented: false,
                hasPresentedPlaybackRequest: true
            ),
            .restoreFullScreen
        )
        XCTAssertEqual(
            IOSChannelBrowserSelectionPolicy.resolve(
                channel: multicastChannel,
                activeSessionProfileID: profileID,
                activeSessionChannelID: "ch-1",
                isSessionClosing: false,
                isFullScreenPresented: false,
                hasPresentedPlaybackRequest: true
            ),
            .rejectPreservingPlayback("首版暂不支持组播地址")
        )
        XCTAssertEqual(
            IOSChannelBrowserSelectionPolicy.resolve(
                channel: otherHTTPChannel,
                activeSessionProfileID: profileID,
                activeSessionChannelID: "ch-1",
                isSessionClosing: false,
                isFullScreenPresented: false,
                hasPresentedPlaybackRequest: true
            ),
            .selectInModel
        )
    }

    func testChannelBrowserEmptyStateDistinguishesRefreshingPlaylistFromEmptyResult() {
        XCTAssertEqual(
            IOSChannelBrowserEmptyState.resolve(
                isLoading: false,
                hasActiveProfile: true,
                hasChannels: false,
                playlistRefreshState: .refreshing
            ),
            .refreshingChannels
        )
        XCTAssertEqual(
            IOSChannelBrowserEmptyState.resolve(
                isLoading: false,
                hasActiveProfile: true,
                hasChannels: false,
                playlistRefreshState: .succeeded
            ),
            .noChannels
        )
    }
}

@MainActor
private final class DisplayModeRecorder: PlaybackDisplayModeControlling {
    var created = 0
    var rates: [Float] = []
    func enterFullScreen(formatDescription: CMFormatDescription, outputFrameRate: Float) {
        rates.append(outputFrameRate)
    }
    func leaveFullScreen() {}
}
