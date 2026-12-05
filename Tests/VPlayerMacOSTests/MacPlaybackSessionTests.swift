// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
import AppKit
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class MacPlaybackSessionTests: XCTestCase {
    private func request(_ title: String) -> PlaybackRequest {
        .init(sourceProfileID: UUID(), channelID: title,
              streamURL: URL(string: "https://example.invalid/live")!, title: title)
    }
    func testDelayedStopCannotCancelNewlySelectedChannel() async throws {
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        let old = request("旧频道")
        state.replaceSession(for: old)
        try await wait { state.session?.model.state == .playing(old) }
        let latest = request("新频道")
        state.replaceSession(for: latest)
        await state.stopPlayback(requestID: old.id)
        try await wait { state.session?.model.state == .playing(latest) }
        XCTAssertEqual(state.session?.model.request.id, latest.id)
        await state.shutdown()
    }

    func testRapidChannelReplacementClosesPredecessorBeforeStartingFinalRequest() async throws {
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        state.replaceSession(for: request("第一个频道"))
        try await wait {
            guard let session = state.session else { return false }
            return session.model.state == .playing(session.model.request)
        }
        let previous = try XCTUnwrap(state.session)
        let obsolete = request("被替换的频道")
        let final = request("最后一个频道")
        state.replaceSession(for: obsolete)
        state.replaceSession(for: final)
        try await wait { state.session?.model.request.id == final.id && state.session?.model.state == .playing(final) }
        XCTAssertTrue(previous.isClosing)
        XCTAssertEqual(previous.model.state, .stopped)
        await state.shutdown()
        XCTAssertNil(state.session)
    }
    func testDismissalBeforeCreationAndImmediateShutdownCannotStartStalePlayback() async throws {
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        state.replaceSession(for: request("已取消的频道"))
        state.replaceSession(for: nil)
        await state.shutdown()
        XCTAssertNil(state.session)
        state.replaceSession(for: request("退出前的频道"))
        await state.shutdown()
        XCTAssertNil(state.session)
    }
    func testRemoteStopClosesSessionEvenWithoutVisiblePlayerView() async throws {
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        let request = request("远程控制验收")
        state.replaceSession(for: request)
        try await wait { state.session?.model.state == .playing(request) }
        let session = try XCTUnwrap(state.session)
        await session.model.stopFromNowPlaying()
        try await wait { state.session == nil && session.isClosing }
        await state.shutdown()
    }
    func testWindowTrackingDoesNotAdoptUnrelatedSettingsWindow() throws {
        #if VPLAYER_MACOS_HEADLESS_TESTS
        throw XCTSkip("窗口验收需要已解锁的图形登录会话。")
        #else
        _ = NSApplication.shared
        let state = MacApplicationState()
        let library = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        state.registerLibraryWindow(library)
        XCTAssertTrue(state.isLibraryWindowVisible)
        state.registerLibraryWindow(nil)
        XCTAssertTrue(state.libraryWindow === library)
        state.libraryWindowWillClose(library)
        XCTAssertFalse(state.isLibraryWindowVisible)
        library.orderOut(nil)
        #endif
    }

    func testRefreshSerializesPlaylistThenEPGPreventsReentryAndSkipsEPGWhenProfileDeleted() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = SourceProfile(
            id: UUID(), name: "桌面测试源",
            m3uURL: URL(string: "https://example.invalid/list.m3u")!,
            epgURL: URL(string: "https://example.invalid/epg.xml")!,
            m3uRefreshInterval: .manual, epgRefreshInterval: .manual,
            m3uStatus: ResourceRefreshStatus(), epgStatus: ResourceRefreshStatus(),
            createdAt: now, updatedAt: now
        )
        let repository = RepositorySpy(profiles: [profile], activeProfileID: profile.id)
        let recorder = MacRefreshGateRecorder()
        let dependencies = AppDependencies(
            libraryStartup: LibraryStartup {},
            foregroundRefreshDriver: ForegroundRefreshDriver(
                loadProfiles: { [] }, refresh: { _, _, _ in [] }, reportStatus: { _ in }
            ),
            backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                scheduler: MacBackgroundSchedulerStub(),
                loadProfiles: { [] }, refresh: { _, _, _ in [] }, reportStatus: { _ in }
            ),
            repository: repository,
            refresh: { profileID, resources, trigger in
                await recorder.handle(profileID: profileID, resources: resources, trigger: trigger)
            }
        )
        let state = MacApplicationState(dependenciesForTesting: dependencies)
        let model = try XCTUnwrap(state.model)
        let loaded = await model.reload()
        XCTAssertTrue(loaded)

        // Load is already satisfied and must be a no-op.
        await state.load()
        XCTAssertNil(state.startupError)

        // First refresh runs playlist, blocks re-entry while active, then runs EPG.
        await recorder.gateNext()
        state.refresh()
        await recorder.waitUntilBlocked()
        XCTAssertTrue(state.isActiveProfileRefreshing)
        XCTAssertEqual(state.refreshingProfileID, profile.id)
        state.refresh() // Re-entrant call must be ignored.
        await recorder.release()
        try await wait { !state.isActiveProfileRefreshing }

        let firstCalls = await recorder.calls
        XCTAssertEqual(firstCalls.map(\.resources), [[.playlist], [.epg]])

        // If the profile disappears while playlist refresh runs, EPG refresh must be skipped.
        await recorder.reset()
        await recorder.gateNext()
        state.refresh()
        await recorder.waitUntilBlocked()
        try await repository.deleteProfile(id: profile.id)
        _ = await model.reload()
        await recorder.release()
        try await wait { state.refreshingProfileID == nil }

        let callsAfterDelete = await recorder.calls
        XCTAssertEqual(callsAfterDelete.map(\.resources), [[.playlist]])
        await state.shutdown()
    }

    func testShutdownCancelsInFlightRefreshAndClearsRefreshingState() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = SourceProfile(
            id: UUID(), name: "取消刷新源",
            m3uURL: URL(string: "https://example.invalid/list.m3u")!,
            epgURL: URL(string: "https://example.invalid/epg.xml")!,
            m3uRefreshInterval: .manual, epgRefreshInterval: .manual,
            m3uStatus: ResourceRefreshStatus(), epgStatus: ResourceRefreshStatus(),
            createdAt: now, updatedAt: now
        )
        let repository = RepositorySpy(profiles: [profile], activeProfileID: profile.id)
        let recorder = MacRefreshGateRecorder()
        let dependencies = AppDependencies(
            libraryStartup: LibraryStartup {},
            foregroundRefreshDriver: ForegroundRefreshDriver(
                loadProfiles: { [] }, refresh: { _, _, _ in [] }, reportStatus: { _ in }
            ),
            backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                scheduler: MacBackgroundSchedulerStub(),
                loadProfiles: { [] }, refresh: { _, _, _ in [] }, reportStatus: { _ in }
            ),
            repository: repository,
            refresh: { profileID, resources, trigger in
                await recorder.handle(profileID: profileID, resources: resources, trigger: trigger)
            }
        )
        let state = MacApplicationState(dependenciesForTesting: dependencies)
        _ = await state.model?.reload()

        await recorder.gateNext()
        state.refresh()
        await recorder.waitUntilBlocked()
        XCTAssertEqual(state.refreshingProfileID, profile.id)

        await state.shutdown()
        XCTAssertNil(state.refreshingProfileID)
        await recorder.release()
        let calls = await recorder.calls
        XCTAssertEqual(calls.map(\.resources), [[.playlist]], "Shutdown must prevent EPG refresh from starting")
    }

    func testModalSheetFlagsAndReopenCallbackReflectApplicationState() async {
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        XCTAssertFalse(state.hasActiveModalSheet)
        state.showsSourceManager = true
        XCTAssertTrue(state.hasActiveModalSheet)
        state.showsSourceManager = false
        state.showsAddSource = true
        XCTAssertTrue(state.hasActiveModalSheet)
        state.showsAddSource = false
        state.showsProgrammes = true
        XCTAssertTrue(state.hasActiveModalSheet)
        state.showsProgrammes = false
        XCTAssertFalse(state.hasActiveModalSheet)

        XCTAssertFalse(state.focusOrOpenLibraryWindow())
        var opened = 0
        state.openLibraryWindow = { opened += 1 }
        XCTAssertTrue(state.focusOrOpenLibraryWindow())
        XCTAssertEqual(opened, 1)
        await state.shutdown()
    }

    #if !VPLAYER_MACOS_HEADLESS_TESTS
    func testLibraryWindowWillCloseStopsPlaybackWithoutPiPAndIgnoresUnrelatedWindow() async throws {
        _ = NSApplication.shared
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        let library = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        let unrelated = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer {
            library.orderOut(nil)
            unrelated.orderOut(nil)
        }
        state.registerLibraryWindow(library)
        let req = request("关闭窗口停播")
        state.replaceSession(for: req)
        try await wait { state.session?.model.state == .playing(req) }

        // Unrelated window close must not affect library visibility or playback.
        state.libraryWindowWillClose(unrelated)
        XCTAssertTrue(state.isLibraryWindowVisible)
        XCTAssertNotNil(state.session)

        // Closing the tracked library window without active PiP stops playback.
        state.libraryWindowWillClose(library)
        XCTAssertFalse(state.isLibraryWindowVisible)
        try await wait { state.session == nil }
        await state.shutdown()
    }
    #endif

    func testModelObserversSyncPlaybackAndProgrammeUpdatesWithoutRootView() async throws {
        let dependencies = AppDependencies.uiTesting(playbackFixture: nil)
        let state = MacApplicationState(dependenciesForTesting: dependencies)
        let model = try XCTUnwrap(state.model)
        let opened = await dependencies.openInitialLibrary(using: model)
        XCTAssertTrue(opened)
        let channel = try XCTUnwrap(model.channels.first)

        model.select(channel: channel)
        try await wait {
            state.session?.model.request.channelID == channel.id
                && state.session?.model.state == .playing(state.session!.model.request)
        }

        let updatedProgramme = Programme(
            id: "pip-sync-programme",
            xmltvChannelID: channel.tvgID ?? channel.id,
            start: Date().addingTimeInterval(-60),
            stop: Date().addingTimeInterval(3600),
            title: "后台画中画同步节目",
            subtitle: nil,
            summary: nil,
            categories: []
        )
        model.programmesByChannelID[channel.id] = [updatedProgramme]
        try await wait {
            state.session?.presentation.programmes.first?.title == "后台画中画同步节目"
        }

        await state.shutdown()
    }

    func testChannelSwitchKeepsSessionNonNilAndCarriesOverOverlayPreferences() async throws {
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        let first = request("频道一")
        state.replaceSession(for: first)
        try await wait { state.session?.model.state == .playing(first) }
        let firstSession = try XCTUnwrap(state.session)
        firstSession.overlay.toggleInformation(paused: false)
        firstSession.overlay.toggleSidebar(paused: false)
        XCTAssertFalse(firstSession.overlay.informationEnabled)
        XCTAssertTrue(firstSession.overlay.sidebarVisible)

        let second = request("频道二")
        state.replaceSession(for: second)
        XCTAssertNotNil(state.session)
        try await wait {
            state.session?.model.request.id == second.id
                && state.session?.model.state == .playing(second)
        }
        let secondSession = try XCTUnwrap(state.session)
        XCTAssertFalse(secondSession.overlay.informationEnabled)
        XCTAssertFalse(secondSession.overlay.informationVisible)
        XCTAssertTrue(secondSession.overlay.sidebarVisible)

        await state.shutdown()
    }

    func testShutdownSerializesBehindInFlightStopPlayback() async throws {
        let state = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        let req = request("停止序列化")
        state.replaceSession(for: req)
        try await wait { state.session?.model.state == .playing(req) }
        let previous = try XCTUnwrap(state.session)

        let stopTask = Task { await state.stopPlayback(requestID: req.id) }
        await state.shutdown()
        await stopTask.value

        XCTAssertNil(state.session)
        XCTAssertTrue(previous.isClosing)
        XCTAssertEqual(previous.model.state, .stopped)
        XCTAssertFalse(state.hasInFlightReplacementForTesting)
    }

    func testPlaybackSessionHoldsDisplaySleepAssertionDuringBufferingAndReleasesOnPauseOrFailure() async throws {
        let bufferingState = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: "buffering"))
        let bufferingReq = request("缓冲保活")
        bufferingState.replaceSession(for: bufferingReq)
        try await wait { bufferingState.session?.model.state == .buffering(bufferingReq) }
        XCTAssertEqual(bufferingState.session?.holdsActivityForTesting, true)
        await bufferingState.shutdown()

        let playingState = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: nil))
        let playingReq = request("暂停释放")
        playingState.replaceSession(for: playingReq)
        try await wait { playingState.session?.model.state == .playing(playingReq) }
        XCTAssertEqual(playingState.session?.holdsActivityForTesting, true)
        playingState.session?.model.togglePause()
        try await wait { playingState.session?.model.isPaused == true }
        try await wait { playingState.session?.holdsActivityForTesting == false }
        await playingState.shutdown()

        let failedState = MacApplicationState(dependenciesForTesting: .uiTesting(playbackFixture: "failed"))
        let failedReq = request("失败释放")
        failedState.replaceSession(for: failedReq)
        try await wait {
            if case .failed = failedState.session?.model.state { return true }
            return false
        }
        XCTAssertEqual(failedState.session?.holdsActivityForTesting, false)
        await failedState.shutdown()
    }
    private func wait(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("播放会话未在 2 秒内完成状态切换")
        throw NSError(domain: "MacSessionTest", code: 1)
    }
}

private actor MacRefreshGateRecorder {
    struct Call: Sendable {
        let profileID: UUID
        let resources: Set<RefreshResource>
        let trigger: RefreshTrigger
    }

    private(set) var calls: [Call] = []
    private var shouldGate = false
    private var isBlocked = false
    private var blockWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func gateNext() { shouldGate = true }

    func reset() {
        calls = []
        shouldGate = false
        isBlocked = false
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func handle(
        profileID: UUID,
        resources: Set<RefreshResource>,
        trigger: RefreshTrigger
    ) async -> [RefreshOutcome] {
        calls.append(Call(profileID: profileID, resources: resources, trigger: trigger))
        if shouldGate {
            shouldGate = false
            isBlocked = true
            let waiters = blockWaiters
            blockWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { releaseContinuation = $0 }
            isBlocked = false
        }
        return resources.map { RefreshOutcome(resource: $0, succeeded: true, message: nil) }
    }

    func waitUntilBlocked() async {
        guard !isBlocked else { return }
        await withCheckedContinuation { blockWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@MainActor
private final class MacBackgroundSchedulerStub: BackgroundRefreshScheduling {
    func register(
        identifier: String,
        handler: @escaping @MainActor @Sendable (any BackgroundRefreshTask) -> Void
    ) -> Bool { true }
    func cancel(identifier: String) {}
    func submit(identifier: String, earliestBeginDate: Date) async throws {}
}
