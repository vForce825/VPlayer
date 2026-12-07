// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
import AppKit
import AVFoundation
import CoreAudio
import SwiftUI
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class MacPlatformTests: XCTestCase {
    func testMacUsesDurableApplicationSupportStorage() throws {
        let root = try VPlayerModelContainer.persistentStoreRootURL()
        XCTAssertTrue(root.path.contains("Application Support"))
        XCTAssertEqual(VPlayerCore.deploymentTarget, "macOS 27.0")
    }

    func testMacDefaultAudioRouteIsFiniteAndMapsAllTransportPortNames() {
        let route = MacAudioRouteSnapshot()
        XCTAssertTrue(route.outputLatency.isFinite)
        XCTAssertTrue(route.ioBufferDuration.isFinite)
        XCTAssertGreaterThanOrEqual(route.outputLatency, 0)
        XCTAssertGreaterThanOrEqual(route.ioBufferDuration, 0)
        if route.endpointCount == 1 {
            XCTAssertFalse(route.endpoint(at: 0).uid.length == 0)
        }
        let outOfRange = route.endpoint(at: 99)
        XCTAssertEqual(outOfRange.uid, "")
        XCTAssertEqual(outOfRange.portType, "")

        XCTAssertEqual(
            MacAudioDeviceProperties.portName(transport: kAudioDeviceTransportTypeBuiltIn),
            PlaybackAudioPortNames.builtInSpeaker
        )
        XCTAssertEqual(
            MacAudioDeviceProperties.portName(transport: kAudioDeviceTransportTypeHDMI),
            PlaybackAudioPortNames.HDMI
        )
        XCTAssertEqual(
            MacAudioDeviceProperties.portName(transport: kAudioDeviceTransportTypeDisplayPort),
            PlaybackAudioPortNames.HDMI
        )
        XCTAssertEqual(
            MacAudioDeviceProperties.portName(transport: kAudioDeviceTransportTypeBluetooth),
            PlaybackAudioPortNames.bluetoothA2DP
        )
        XCTAssertEqual(
            MacAudioDeviceProperties.portName(transport: kAudioDeviceTransportTypeBluetoothLE),
            PlaybackAudioPortNames.bluetoothLE
        )
        XCTAssertEqual(
            MacAudioDeviceProperties.portName(transport: kAudioDeviceTransportTypeAirPlay),
            PlaybackAudioPortNames.airPlay
        )
        XCTAssertEqual(
            MacAudioDeviceProperties.portName(transport: kAudioDeviceTransportTypeUSB),
            "MacAudioOutput"
        )
    }

    func testMacPlaybackAudioSessionSDKActivatesDeactivatesAndFillsRandomBytes() async throws {
        let sdk = MacPlaybackAudioSessionSDK()
        try sdk.setPlaybackCategory(policy: .default)
        try sdk.setSupportsMultichannelContent()
        let activated = try await sdk.activate()
        let deactivated = try await sdk.deactivate()
        XCTAssertTrue(activated)
        XCTAssertTrue(deactivated)
        XCTAssertGreaterThanOrEqual(sdk.currentRoute().outputLatency, 0)

        var bytes = [UInt8](repeating: 0, count: 32)
        let filled = bytes.withUnsafeMutableBytes { sdk.fillRandomBytes($0) }
        XCTAssertTrue(filled)
        XCTAssertTrue(bytes.contains { $0 != 0 })
        XCTAssertFalse(sdk.fillRandomBytes(UnsafeMutableRawBufferPointer(start: nil, count: 0)))

        let observer = MacAudioDeviceObserver { _ in }
        observer.stop()
        observer.stop()
        observer.debugDrainQueue()
    }

    func testMacAudioDeviceObserverInitAndStopAreNonBlockingSuppressLateCallbacksAndReleaseImmediately() {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var callbacks = 0
            private var removes = 0
            private var hints: [Bool] = []
            func recordCallback(_ hint: Bool) {
                lock.withLock {
                    callbacks += 1
                    hints.append(hint)
                }
            }
            func recordRemove() { lock.withLock { removes += 1 } }
            var callbackCount: Int { lock.withLock { callbacks } }
            var removeCount: Int { lock.withLock { removes } }
            var deliveredHints: [Bool] { lock.withLock { hints } }
        }

        let bindEntered = DispatchSemaphore(value: 0)
        let releaseBind = DispatchSemaphore(value: 0)
        let removeCalled = DispatchSemaphore(value: 0)
        let stalledBox = CounterBox()

        let hooks = MacAudioDeviceObserver.DebugHooks(
            onBind: {
                bindEntered.signal()
                _ = releaseBind.wait(timeout: .now() + 5)
            },
            onRemove: {
                stalledBox.recordRemove()
                removeCalled.signal()
            }
        )

        weak var weakObserver: MacAudioDeviceObserver?
        autoreleasepool {
            // init 必须立即返回，即使底层 CoreAudio 绑定在后台串行队列上阻塞。
            let observer = MacAudioDeviceObserver(changed: { hint in
                stalledBox.recordCallback(hint)
            }, debugHooks: hooks)
            weakObserver = observer
            XCTAssertEqual(bindEntered.wait(timeout: .now() + 2), .success,
                "后台异步 bind 应在独立音频监听队列上启动")
            // stop() 在 bind 仍阻塞时也必须立即返回，不阻塞调用方或控制执行器。
            observer.stop()
            observer.stop()
        }
        XCTAssertNil(weakObserver, "stop 后外部引用释放时 MacAudioDeviceObserver 必须立即可回收")

        releaseBind.signal()
        XCTAssertEqual(removeCalled.wait(timeout: .now() + 2), .success,
            "bind 返回后发现已 stop 必须清理监听")
        XCTAssertEqual(stalledBox.removeCount, 1,
            "重复 stop 与 bind 收尾不得重复移除监听")
        XCTAssertEqual(stalledBox.callbackCount, 0)

        // 验证正常回调在 stop 前生效、stop 后立即被抑制且不保留旧闭包。
        let liveBox = CounterBox()
        let liveObserver = MacAudioDeviceObserver(changed: { hint in
            liveBox.recordCallback(hint)
        }, debugHooks: .init())
        liveObserver.debugDrainQueue()
        liveObserver.debugDeliverPropertyChange(
            selector: kAudioDevicePropertyDeviceIsAlive,
            currentDefaultOutput: 42
        )
        XCTAssertEqual(liveBox.deliveredHints, [true])

        liveObserver.stop()
        liveObserver.debugDeliverPropertyChange(
            selector: kAudioDevicePropertyDeviceIsAlive,
            currentDefaultOutput: 42
        )
        XCTAssertEqual(liveBox.deliveredHints, [true],
            "stop 返回后的迟到属性回调必须立即丢弃")
    }

    func testMacRouteAllocationReservationStaysWithinFourKiBCapAndGlobalCap() {
        PlaybackRuntimeAllocationReservations.validateRouteAndGlobalCaps()
        XCTAssertLessThanOrEqual(
            PlaybackRuntimeAllocationReservations.route.total,
            PlaybackRuntimeAllocationReservations.routeHardCap
        )
        XCTAssertLessThanOrEqual(
            PlaybackRuntimeAllocationReservations.globalReachablePeak,
            PlaybackRuntimeAllocationReservations.globalHardCap
        )
    }

    func testMacAudioDeviceObserverIgnoresUnrelatedDevicesAndScopesTopologyHints() {
        let active: AudioObjectID = 42
        let replacement: AudioObjectID = 99

        // Unrelated audio device add/remove (mic, webcam, Continuity Camera) when
        // default output is unchanged must be ignored to prevent spurious dropouts.
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioHardwarePropertyDevices,
                observedDevice: active,
                currentDefaultOutput: active
            ),
            .ignore
        )
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioHardwarePropertyDefaultOutputDevice,
                observedDevice: active,
                currentDefaultOutput: active
            ),
            .ignore
        )

        // Default output switch must rebind and signal topology change.
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioHardwarePropertyDevices,
                observedDevice: active,
                currentDefaultOutput: replacement
            ),
            .notify(rebind: true, topologyChangeHint: true)
        )
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioHardwarePropertyDefaultOutputDevice,
                observedDevice: active,
                currentDefaultOutput: replacement
            ),
            .notify(rebind: true, topologyChangeHint: true)
        )

        // Timing/sample-rate changes on the same active output do not set topologyChangeHint.
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioDevicePropertyLatency,
                observedDevice: active,
                currentDefaultOutput: active
            ),
            .notify(rebind: false, topologyChangeHint: false)
        )
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioDevicePropertyBufferFrameSize,
                observedDevice: active,
                currentDefaultOutput: active
            ),
            .notify(rebind: false, topologyChangeHint: false)
        )

        // Stream configuration or device-alive loss on active device signals topology change.
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioDevicePropertyDeviceIsAlive,
                observedDevice: active,
                currentDefaultOutput: active
            ),
            .notify(rebind: false, topologyChangeHint: true)
        )
        XCTAssertEqual(
            MacAudioDeviceObserver.changeDecision(
                for: kAudioDevicePropertyStreamConfiguration,
                observedDevice: active,
                currentDefaultOutput: active
            ),
            .notify(rebind: false, topologyChangeHint: true)
        )
    }

    func testSystemAirPlayAudioDeviceKeepsMacSampleBufferOutput() throws {
        XCTAssertEqual(try PlaybackBackendSelection.select(ports: [.airPlay], actualPolicy: .default), .sampleBuffer)
        XCTAssertNil(try PlaybackBackendSelection.select(ports: [], actualPolicy: .default))
    }

    func testNativeSurfaceMountingMovesOneOwnedViewBetweenHosts() {
        #if !VPLAYER_MACOS_HEADLESS_TESTS
        _ = NSApplication.shared
        #endif
        let context = PlaybackPresentationContext()
        #if VPLAYER_MACOS_HEADLESS_TESTS
        let container = NSView(frame: .init(x: 0, y: 0, width: 640, height: 360))
        let surface = context.makeVideoView()
        container.addSubview(surface)
        XCTAssertTrue(surface.superview === container)
        #else
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled], backing: .buffered, defer: false)
        let surface = context.makeVideoView()
        window.contentView = surface
        XCTAssertTrue(surface.window === window)
        #endif
        XCTAssertTrue(context.makeVideoView() === surface)
        XCTAssertTrue(surface.pictureInPictureDisplayLayer.superlayer === surface.layer)
        context.teardown()
        #if !VPLAYER_MACOS_HEADLESS_TESTS
        window.orderOut(nil)
        #endif
    }

    func testSidebarPreferencesDefersPersistenceUntilCommitAndClampsNonFiniteOrCorruptValues() throws {
        let suiteName = "com.vplayer.tests.sidebar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = MacSidebarPreferences(defaults: defaults)
        XCTAssertEqual(preferences.width, MacSidebarPreferences.defaultWidth)
        preferences.resize(to: 300)
        XCTAssertEqual(preferences.width, 300)
        XCTAssertNil(defaults.object(forKey: MacSidebarPreferences.widthKey))

        preferences.resize(to: 500)
        XCTAssertEqual(preferences.width, 360)
        preferences.resize(to: 600)
        XCTAssertEqual(preferences.width, 360)
        preferences.resize(to: 100)
        XCTAssertEqual(preferences.width, 220)
        preferences.resize(to: .nan)
        XCTAssertEqual(preferences.width, MacSidebarPreferences.defaultWidth)
        preferences.resize(to: .infinity)
        XCTAssertEqual(preferences.width, MacSidebarPreferences.defaultWidth)
        preferences.resize(to: -.infinity)
        XCTAssertEqual(preferences.width, MacSidebarPreferences.defaultWidth)
        XCTAssertNil(defaults.object(forKey: MacSidebarPreferences.widthKey))

        preferences.resize(to: 360)
        preferences.commitWidth()
        XCTAssertEqual(defaults.double(forKey: MacSidebarPreferences.widthKey), 360)

        // Corrupt non-Double or out-of-range stored values clamp/fallback safely on init.
        defaults.set("corrupt-width", forKey: MacSidebarPreferences.widthKey)
        XCTAssertEqual(MacSidebarPreferences(defaults: defaults).width, MacSidebarPreferences.defaultWidth)
        defaults.set(50.0, forKey: MacSidebarPreferences.widthKey)
        XCTAssertEqual(MacSidebarPreferences(defaults: defaults).width, 220)
        defaults.set(999.0, forKey: MacSidebarPreferences.widthKey)
        XCTAssertEqual(MacSidebarPreferences(defaults: defaults).width, 360)
    }

    func testPlayerKeyShortcutResolutionRespectsTextEditingAndEscapeOverride() {
        XCTAssertEqual(
            MacPlayerKeyShortcut.resolve(keyCode: 53, charactersIgnoringModifiers: nil, modifierFlags: [], isRepeat: false, isEditingText: true),
            .escape
        )
        XCTAssertEqual(
            MacPlayerKeyShortcut.resolve(keyCode: 49, charactersIgnoringModifiers: " ", modifierFlags: [], isRepeat: false, isEditingText: false),
            .togglePause
        )
        XCTAssertNil(
            MacPlayerKeyShortcut.resolve(keyCode: 49, charactersIgnoringModifiers: " ", modifierFlags: [], isRepeat: false, isEditingText: true)
        )
        XCTAssertEqual(
            MacPlayerKeyShortcut.resolve(keyCode: 34, charactersIgnoringModifiers: "i", modifierFlags: [], isRepeat: false, isEditingText: false),
            .toggleInformation
        )
        XCTAssertEqual(
            MacPlayerKeyShortcut.resolve(keyCode: 14, charactersIgnoringModifiers: "e", modifierFlags: [], isRepeat: false, isEditingText: false),
            .showProgrammes
        )
        XCTAssertEqual(
            MacPlayerKeyShortcut.resolve(keyCode: 37, charactersIgnoringModifiers: "l", modifierFlags: [], isRepeat: false, isEditingText: false),
            .toggleSidebar
        )
        XCTAssertNil(
            MacPlayerKeyShortcut.resolve(keyCode: 37, charactersIgnoringModifiers: "l", modifierFlags: [], isRepeat: true, isEditingText: false)
        )
        XCTAssertNil(
            MacPlayerKeyShortcut.resolve(keyCode: 37, charactersIgnoringModifiers: "l", modifierFlags: [.command], isRepeat: false, isEditingText: false)
        )
        XCTAssertNil(
            MacPlayerKeyShortcut.resolve(keyCode: 34, charactersIgnoringModifiers: "i", modifierFlags: [], isRepeat: false, isEditingText: true)
        )
        XCTAssertNil(
            MacPlayerKeyShortcut.resolve(
                keyCode: 49,
                charactersIgnoringModifiers: " ",
                modifierFlags: [],
                isRepeat: false,
                isEditingText: false,
                isActivatingControl: true
            )
        )
        XCTAssertEqual(
            MacPlayerKeyShortcut.resolve(
                keyCode: 34,
                charactersIgnoringModifiers: "i",
                modifierFlags: [],
                isRepeat: false,
                isEditingText: false,
                isActivatingControl: true
            ),
            .toggleInformation
        )
    }

    func testPictureInPictureClampsToContainingSecondaryMonitor() {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = NSRect(x: 1440, y: 0, width: 2560, height: 1440)
        let screens = [primary, secondary]

        let savedOnSecondary = NSRect(x: 1600, y: 120, width: 480, height: 270)
        XCTAssertEqual(
            MacPictureInPictureCoordinator.clampedFrame(savedOnSecondary, screens: screens, fallbackVisibleFrame: primary),
            savedOnSecondary
        )

        let slightlyOffSecondaryRight = NSRect(x: 3800, y: 120, width: 480, height: 270)
        XCTAssertEqual(
            MacPictureInPictureCoordinator.clampedFrame(slightlyOffSecondaryRight, screens: screens, fallbackVisibleFrame: primary),
            NSRect(x: 3520, y: 120, width: 480, height: 270)
        )

        let completelyOffAllScreens = NSRect(x: 9000, y: 9000, width: 480, height: 270)
        XCTAssertEqual(
            MacPictureInPictureCoordinator.clampedFrame(completelyOffAllScreens, screens: screens, fallbackVisibleFrame: primary),
            NSRect(x: 960, y: 630, width: 480, height: 270)
        )
    }

    func testWindowVisibilityRequiresVisibleUnminiaturizedOnActiveSpaceAndUnoccluded() {
        XCTAssertTrue(MacApplicationState.isWindowVisiblyOnScreen(
            isVisible: true, isMiniaturized: false, isOnActiveSpace: true, occlusionState: .visible
        ))
        XCTAssertFalse(MacApplicationState.isWindowVisiblyOnScreen(
            isVisible: true, isMiniaturized: false, isOnActiveSpace: true, occlusionState: []
        ))
        XCTAssertFalse(MacApplicationState.isWindowVisiblyOnScreen(
            isVisible: true, isMiniaturized: false, isOnActiveSpace: false, occlusionState: .visible
        ))
        XCTAssertFalse(MacApplicationState.isWindowVisiblyOnScreen(
            isVisible: true, isMiniaturized: true, isOnActiveSpace: true, occlusionState: .visible
        ))
        XCTAssertFalse(MacApplicationState.isWindowVisiblyOnScreen(
            isVisible: false, isMiniaturized: false, isOnActiveSpace: true, occlusionState: .visible
        ))
    }

    func testMacPlayerSheetsDoNotInheritForcedDarkColorSchemeInLightWindow() async throws {
        let dependencies = AppDependencies.uiTesting(playbackFixture: nil)
        let state = MacApplicationState(dependenciesForTesting: dependencies)
        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "ch-1",
            streamURL: URL(string: "https://example.invalid/live")!,
            title: "测试频道"
        )
        let session = MacPlaybackSession(
            presentation: PlayerChannelPresentation(request: request, logoURL: nil, programmes: []),
            dependencies: dependencies
        )
        state.showsProgrammes = true

        var observedScheme: ColorScheme?
        let view = MacPlayerView(
            session: session,
            state: state,
            settings: dependencies.playbackSettings,
            onProgrammeSheetColorSchemeForTesting: { observedScheme = $0 }
        )
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<20 where observedScheme == nil {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
        }

        XCTAssertEqual(observedScheme, .light)
        await session.close()
        await state.shutdown()
    }

    func testMacChannelInformationOverlayHighlightsEnhancedInterlacedFrameRate() {
        let media = PlaybackMediaInformation(
            width: 1920,
            height: 1080,
            scanMode: .interlaced,
            sourceFrameRate: MediaRational(num: 25, den: 1),
            outputFrameRate: 50,
            isSmoothMotionEnhanced: true
        )
        let presentation = PlaybackMediaInformationPresentation(information: media)
        XCTAssertEqual(presentation.visualResolutionText, "1920×1080i")
        XCTAssertEqual(presentation.visualFrameRateText, "25 → 50 fps")
        XCTAssertTrue(presentation.showsEnhancedFrameRateHighlight)

        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "ch-1080i",
            streamURL: URL(string: "https://example.invalid/live")!,
            title: "测试高清频道"
        )
        let overlay = MacChannelInformationOverlay(
            presentation: PlayerChannelPresentation(request: request, logoURL: nil, programmes: []),
            mediaInformation: media,
            onHide: {}
        )
        .frame(width: 360)
        .environment(\.colorScheme, .dark)

        let host = NSHostingView(rootView: overlay)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    #if !VPLAYER_MACOS_HEADLESS_TESTS
    func testApplicationDelegateReopensLibraryWhenMainWindowIsNotVisible() {
        let app = NSApplication.shared
        let delegate = MacApplicationDelegate()
        let state = MacApplicationState()
        delegate.state = state

        XCTAssertTrue(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false))

        var reopenCount = 0
        delegate.openLibraryWindow = { reopenCount += 1 }
        XCTAssertFalse(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: true))
        XCTAssertEqual(reopenCount, 1)

        XCTAssertEqual(
            MacApplicationState.libraryWindowReopenAction(hasWindow: true, isVisible: false, isMiniaturized: true),
            .deminiaturizeAndFocus
        )
        XCTAssertEqual(
            MacApplicationState.libraryWindowReopenAction(hasWindow: true, isVisible: true, isMiniaturized: false),
            .focusExisting
        )
        XCTAssertEqual(
            MacApplicationState.libraryWindowReopenAction(hasWindow: true, isVisible: false, isMiniaturized: false),
            .openNew
        )
        XCTAssertEqual(
            MacApplicationState.libraryWindowReopenAction(hasWindow: false, isVisible: false, isMiniaturized: false),
            .openNew
        )
    }
    #endif
}
