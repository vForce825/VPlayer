// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import Observation
import UIKit
import VPlayerPlayback

/// Root-owned playback lifetime. SwiftUI presentation disappearance is not a
/// playback command; an explicit close is the only UI path that retires it.
@MainActor
@Observable
final class IOSPlaybackSession {
    private(set) var presentation: PlayerChannelPresentation
    let model: FullScreenPlayerViewModel
    let mount: PlaybackPresentationHostMount
    let settings: PlaybackSettingsStore
    let pictureInPicture: IOSPictureInPictureCoordinator
    let host: IOSPlaybackHostController
    var isFullScreenPresented = true
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var restoreGeneration: UInt64 = 0
    @ObservationIgnored private(set) var hostMountGeneration: UInt64 = 0
    @ObservationIgnored private(set) var isHostMounted = false
    @ObservationIgnored var onPrepareForFullScreenRestore: (@MainActor () -> Void)?
    @ObservationIgnored private let restorePollInterval: Duration
    @ObservationIgnored private let restoreMaxAttempts: Int
    @ObservationIgnored private let isApplicationActive: @MainActor () -> Bool
    private(set) var isClosing = false
    var id: UUID { presentation.request.id }

    init(presentation: PlayerChannelPresentation, dependencies: AppDependencies,
         restorePollInterval: Duration = .milliseconds(20), restoreMaxAttempts: Int = 100,
         isApplicationActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.presentation = presentation
        self.restorePollInterval = restorePollInterval
        self.restoreMaxAttempts = restoreMaxAttempts
        self.isApplicationActive = isApplicationActive
        settings = dependencies.playbackSettings
        let mount = PlaybackPresentationHostMount()
        self.mount = mount
        model = FullScreenPlayerViewModel(request: presentation.request,
            engine: dependencies.playbackEngine,
            presentationController: dependencies.playbackPresentationController,
            presentationStreamProvider: dependencies.playbackPresentationProvider,
            presentationMount: mount,
            mediaInformationProvider: dependencies.playbackMediaInformationProvider,
            settings: dependencies.playbackSettings, nowPlaying: dependencies.nowPlaying,
            channelPresentation: presentation)
        pictureInPicture = IOSPictureInPictureCoordinator(target: model)
        host = IOSPlaybackHostController(pictureInPicture: pictureInPicture)
        mount.connect(to: host)
        // 仅在前台主动进入画中画时收起全屏以方便浏览频道；退出到主屏幕触发的后台自动画中画
        // 必须保留全屏宿主挂载，避免后台拆离 AVSampleBufferDisplayLayer 导致画中画短暂播放后退出。
        pictureInPicture.onStarted = { [weak self] in
            guard let self, self.isApplicationActive() else { return }
            self.isFullScreenPresented = false
        }
        pictureInPicture.onStopped = { [weak self] in self?.close() }
        pictureInPicture.onRestore = { [weak self] completion in
            guard let self, !self.isClosing else { completion(false); return }
            self.restoreFullScreen(completion: completion)
        }
    }
    func updatePresentation(_ presentation: PlayerChannelPresentation) {
        guard !isClosing, presentation.request == self.presentation.request else { return }
        self.presentation = presentation
        model.updateChannelPresentation(presentation)
    }

    func start() {
        guard !isClosing, !hasStarted else { return }
        #if DEBUG
        IOSPlaybackRouteDiagnostics.record("session-start:stopped=\(model.hasStoppedCurrentRequest)")
        #endif
        hasStarted = true
        model.start()
        observePlaybackState()
    }
    private func observePlaybackState() {
        guard !isClosing else { return }
        #if DEBUG
        if IOSPlaybackRouteDiagnostics.isEnabled, model.hasStoppedCurrentRequest {
            IOSPlaybackRouteDiagnostics.record("observed-current-stop")
        }
        #endif
        if model.hasStoppedCurrentRequest { close(); return }
        withObservationTracking {
            pictureInPicture.update(state: model.state, paused: model.isPaused)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observePlaybackState() }
        }
    }
    func noteHostMounted(in container: IOSPlaybackHostContainerController) -> UInt64 {
        hostMountGeneration &+= 1
        isHostMounted = true
        return hostMountGeneration
    }

    func noteHostUnmounted(generation: UInt64) {
        guard hostMountGeneration == generation else { return }
        isHostMounted = false
    }

    var isHostActivelyPresented: Bool {
        guard isHostMounted, host.isViewLoaded,
              let view = host.view,
              let window = view.window,
              !window.isHidden, !view.isHidden else { return false }
        var current: UIViewController? = host
        while let controller = current {
            if controller.isBeingDismissed || controller.isMovingFromParent { return false }
            current = controller.parent
        }
        return true
    }

    func showFullScreen() {
        guard !isClosing else { return }
        restoreTask?.cancel()
        restoreTask = nil
        restoreGeneration &+= 1
        onPrepareForFullScreenRestore?()
        isFullScreenPresented = true
        pictureInPicture.stopForRestoration()
    }
    func restoreFullScreen(completion: @escaping @MainActor (Bool) -> Void) {
        restoreTask?.cancel()
        restoreGeneration &+= 1
        let generation = restoreGeneration
        let wasPresented = isFullScreenPresented
        let baselineMountGeneration = hostMountGeneration
        onPrepareForFullScreenRestore?()
        isFullScreenPresented = true
        let pollInterval = restorePollInterval
        let maxAttempts = restoreMaxAttempts
        restoreTask = Task { @MainActor [weak self] in
            for _ in 0..<maxAttempts {
                guard !Task.isCancelled, let self, !self.isClosing,
                      self.restoreGeneration == generation else {
                    completion(false)
                    return
                }
                let hasExpectedMount = wasPresented || self.hostMountGeneration > baselineMountGeneration
                if hasExpectedMount, self.isHostActivelyPresented {
                    completion(true)
                    return
                }
                do { try await Task.sleep(for: pollInterval) }
                catch {
                    if !self.isClosing, self.restoreGeneration == generation {
                        self.isFullScreenPresented = false
                    }
                    completion(false)
                    return
                }
            }
            if let self, !self.isClosing, self.restoreGeneration == generation {
                self.isFullScreenPresented = false
            }
            completion(false)
        }
    }
    func close() {
        guard !isClosing else { return }
        #if DEBUG
        IOSPlaybackRouteDiagnostics.record("session-close:stopped=\(model.hasStoppedCurrentRequest)")
        #endif
        isClosing = true
        restoreGeneration &+= 1
        restoreTask?.cancel()
        restoreTask = nil
        pictureInPicture.close()
        isFullScreenPresented = false
        UIApplication.shared.isIdleTimerDisabled = false
        mount.detachAll()
        let model = model
        Task { await model.stop() }
    }
}
