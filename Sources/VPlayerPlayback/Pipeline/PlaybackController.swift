// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
#if os(macOS)
import AppKit
#endif
import Foundation
import VPlayerCore

protocol PlaybackTerminalMetricsProviding: Sendable {
    func snapshot(window: Duration) -> PlaybackMetricsSnapshot
}

extension PlaybackMetrics: PlaybackTerminalMetricsProviding {}

final class DefaultAudioSessionCompletionReceiver: PlaybackAudioSessionCompletionReceiving, @unchecked Sendable {
    func receiveAudioSessionCompletion(permit: AudioSessionBlockingCallPermit, completion: AudioSessionBlockingCallCompletion) {}
}

public actor PlaybackController: PlaybackEngine, PlaybackPauseCommandAcknowledging, PlaybackPresentationControlling, PlaybackMetricsProviding, PlaybackMediaInformationProviding, PlaybackMediaInformationPreparing, PlaybackOwnedInterruptionCleanupReceiving, PlaybackBackendMediaInformationReceiving {
    private let registry: ControlTaskRegistry
    private let deadlineScheduler: PlaybackDeadlineScheduler
    private let audioSessionOwner: PlaybackAudioSessionOwner
    private let routeService: PlaybackAudioRouteService?
    private let backendFactory: any PlaybackBackendFactory
    private let audioEventMonitor: SystemAudioEventMonitor?
    private let defaultReceiver: any PlaybackAudioSessionCompletionReceiving
    private let presentationRelay: PlaybackPresentationRelay
    let recoveryCoordinator: PlaybackRecoveryCoordinator
    public let watchdog: HLSPlaybackWatchdog
    
    private var controllerState = PlaybackControllerState()
    private var userControlRevision: UInt64 = 0
    private var playAdmissionGeneration: UInt64 = 0
    private var latestAdmittedSession: PlaybackSessionIdentity?
    private var terminalMetricsProvider: (any PlaybackTerminalMetricsProviding)?
    private var mediaGeneration: MediaGeneration?
    private var currentMediaInformation: PlaybackMediaInformation?
    private var mediaInformationLifecycle: OutputLifecycleEpoch?
    private var interruptionActive = false
    private var systemPauseRequired = false
    private var resumeVetoRequired = false
    private var resumeRequestInFlight: AudioSessionLifecycleEpoch?
    // 同一session的终态只关闭一次presentation；恢复/切路由只clear，不占用此终态身份。
    private var finishedPresentationSession: PlaybackSessionIdentity?
    private var diagnosticStage = "init" {
        didSet {
            #if DEBUG
            PlaybackDiagnosticTracker.shared.set(diagnosticStage)
            #endif
        }
    }

    #if DEBUG
    enum RequestScopedControlCheckpoint: Equatable, Sendable { case pauseIngress, stopAfterWatchdog }
    private var requestScopedControlCheckpoint: (@Sendable (RequestScopedControlCheckpoint) async -> Void)?
    private var beforePresentationCommitForTesting: (@Sendable () -> Void)?
    private var beforePresentationMountClaimForTesting: (@Sendable () -> Void)?
    #endif
    private var admittedRun: PlaybackRunIdentity? {
        guard case .coldStart(let admission) = registry.playbackRequestAdmissionSnapshot() else { return nil }
        return .init(sessionID: admission.identity.sessionIdentity.sessionID,
            requestID: admission.identity.sessionIdentity.requestID)
    }
    private var tuning = PlaybackTuning.default

    private enum StartupFailure: String {
        case admission, acquisition, acquisitionStart, registration
        case relayPreparation, relayBinding, acquisitionToken, acquisitionCommit, acquisitionHandoff
        case stableRoute, successorContext, successorOwner, resetReceipt, successorNonce
        case outputCycle, outputRebase, factoryClaim, factoryRelayBinding, factoryStart, outputReprepare

        var playbackFailure: PlaybackFailure {
            let message = switch self {
            case .admission: "无法建立本次播放请求，请重新选择频道。"
            case .acquisition: "无法创建音频会话获取任务，播放尚未开始。"
            case .acquisitionStart: "音频会话获取任务未能启动，设备配置尚未执行。"
            case .registration: "音频会话登记无效，无法确认本次播放设备。"
            case .relayPreparation: "音频设备事件监听准备失败，播放已停止。"
            case .relayBinding: "音频设备事件监听绑定失败，播放已停止。"
            case .acquisitionToken: "音频会话配置完成，但未取得播放接管凭证。"
            case .acquisitionCommit: "音频会话接管被拒绝，播放未能启动。"
            case .acquisitionHandoff: "音频会话接管多次重试后仍未完成。"
            case .stableRoute: "无法确认稳定的音频输出路由，播放已停止。"
            case .successorContext: "音频输出资源在切换时丢失，播放已停止。"
            case .successorOwner: "音频输出资源的控制权已变化，播放已停止。"
            case .resetReceipt: "音频服务恢复凭证不匹配，播放已停止。"
            case .successorNonce: "音频输出切换凭证已失效，播放已停止。"
            case .outputCycle: "音频输出周期更新失败，播放已停止。"
            case .outputRebase: "音频输出资源交接失败，播放已停止。"
            case .factoryClaim: "播放器创建任务领取失败，播放已停止。"
            case .factoryRelayBinding: "播放器事件监听绑定失败，播放已停止。"
            case .factoryStart: "播放器创建任务未能启动，播放已停止。"
            case .outputReprepare: "播放器恢复准备失败，播放已停止。"
            }
            return .init(code: "playback.startup.\(rawValue)", userMessage: message)
        }
    }

    private static func recoveryFailure(for stage: PlaybackAudioSessionRecoveryFailureStage) -> PlaybackFailure {
        switch stage {
        case .mediaServicesResetConfiguration:
            .init(code: "audio.session.recovery.configuration",
                userMessage: "音频服务重置后，播放设备的音频会话重新配置失败，请重试。")
        case .mediaServicesResetActivation:
            .init(code: "audio.session.recovery.activation",
                userMessage: "音频服务重置后，播放设备的音频会话重新激活失败，请重试。")
        case .interruptionReactivation:
            .init(code: "audio.session.recovery.reactivation",
                userMessage: "音频中断结束后，播放设备的音频会话重新激活失败，请重试。")
        case .eventRelayCapacity:
            .init(code: "audio.session.recovery.event-relay",
                userMessage: "音频设备事件过多，无法可靠恢复播放，请重试。")
        }
    }

    static let routeUnavailableFailure = PlaybackFailure(
        code: "route.unavailable",
        userMessage: "音频输出路由不可用，播放已停止。"
    )

    static let watchdogHardCapacityFailure = PlaybackFailure(
        code: "hls.watchdog.capacity",
        userMessage: "播放缓冲超出限制，已停止播放。"
    )

    @MainActor
    public init() {
        let allocator = PlaybackIdentityAllocator()
        let registry = ControlTaskRegistry(allocator: allocator)
        #if os(macOS)
        let sdk = MacPlaybackAudioSessionSDK()
        let workspaceMonitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress,
            notificationCenter: NSWorkspace.shared.notificationCenter)
        let owner = try! PlaybackAudioSessionOwner(registry: registry, sdk: sdk, monitor: workspaceMonitor)
        #else
        let sdk = SystemPlaybackAudioSessionSDK(session: AVAudioSession.sharedInstance())
        let owner = try! PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
        #endif
        let routeService = PlaybackAudioRouteService(registry: registry, owner: owner)
        let monitor = owner.monitor
        let pipelineFactory = SystemPlaybackPipelineFactory(routeMonitor: AudioOutputRouteMonitor(service: routeService))
        let backendFactory = SystemPlaybackBackendFactory(pipelineFactory: pipelineFactory)
        let receiver = DefaultAudioSessionCompletionReceiver()
        
        self.registry = registry
        let deadlineScheduler = PlaybackDeadlineScheduler(registry: registry)
        self.deadlineScheduler = deadlineScheduler
        self.audioSessionOwner = owner
        self.routeService = routeService
        self.backendFactory = backendFactory
        self.audioEventMonitor = monitor
        self.defaultReceiver = receiver
        self.presentationRelay = PlaybackPresentationRelay(allocator: allocator)
        let recoveryCoordinator = PlaybackRecoveryCoordinator(allocator: allocator)
        self.recoveryCoordinator = recoveryCoordinator
        self.watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recoveryCoordinator)
        registry.bindPlaybackRuntime(scheduler: deadlineScheduler, receiver: self)
        
        monitor.bindProductionRegistry(registry)
        monitor.start()
        recoveryCoordinator.setWatchdogRecoveryHandler { [weak self] reason, nonce in
            guard let self else { return }
            guard self.recoveryCoordinator.isCurrentNonce(nonce) else { return }
            await self.handleWatchdogRecovery(reason: reason)
        }
        routeService.setRouteCommitHandler { [weak self] commit in
            guard let self else { return }
            self.recoveryCoordinator.scheduleRecoveryTransaction { [weak self] nonce in
                guard let self else { return }
                guard self.recoveryCoordinator.isCurrentNonce(nonce) else { return }
                await self.handleRouteCommit(commit)
            }
        }
        routeService.setRouteUnavailableHandler { [weak self] in
            guard let self else { return }
            self.recoveryCoordinator.scheduleRecoveryTransaction { [weak self] nonce in
                guard let self else { return }
                guard self.recoveryCoordinator.isCurrentNonce(nonce) else { return }
                await self.handleRouteUnavailableFromService()
            }
        }
    }

    init(
        registry: ControlTaskRegistry? = nil,
        audioSessionOwner: PlaybackAudioSessionOwner? = nil,
        routeService: PlaybackAudioRouteService? = nil,
        audioEventMonitor: SystemAudioEventMonitor? = nil,
        backendFactory: (any PlaybackBackendFactory)? = nil,
        allocator: PlaybackIdentityAllocator? = nil
    ) {
        let actualRegistry = registry ?? audioSessionOwner?.registry ?? ControlTaskRegistry(allocator: allocator ?? PlaybackIdentityAllocator())
        self.registry = actualRegistry
        let deadlineScheduler = PlaybackDeadlineScheduler(registry: actualRegistry)
        self.deadlineScheduler = deadlineScheduler
        let owner = audioSessionOwner ?? (try! PlaybackAudioSessionOwner(registry: actualRegistry))
        self.audioSessionOwner = owner
        self.routeService = routeService
        let monitor = audioEventMonitor ?? owner.monitor
        self.audioEventMonitor = monitor
        self.backendFactory = backendFactory ?? SystemPlaybackBackendFactory()
        self.defaultReceiver = DefaultAudioSessionCompletionReceiver()
        self.presentationRelay = PlaybackPresentationRelay(allocator: actualRegistry.allocator)
        let recoveryCoordinator = PlaybackRecoveryCoordinator(allocator: actualRegistry.allocator)
        self.recoveryCoordinator = recoveryCoordinator
        self.watchdog = HLSPlaybackWatchdog(recoveryCoordinator: recoveryCoordinator)
        actualRegistry.bindPlaybackRuntime(scheduler: deadlineScheduler, receiver: self)
        
        monitor.bindProductionRegistry(actualRegistry)
        monitor.start()
        recoveryCoordinator.setWatchdogRecoveryHandler { [weak self] reason, nonce in
            guard let self else { return }
            guard self.recoveryCoordinator.isCurrentNonce(nonce) else { return }
            await self.handleWatchdogRecovery(reason: reason)
        }
        routeService?.setRouteCommitHandler { [weak self] commit in
            guard let self else { return }
            self.recoveryCoordinator.scheduleRecoveryTransaction { [weak self] nonce in
                guard let self else { return }
                guard self.recoveryCoordinator.isCurrentNonce(nonce) else { return }
                await self.handleRouteCommit(commit)
            }
        }
        routeService?.setRouteUnavailableHandler { [weak self] in
            guard let self else { return }
            self.recoveryCoordinator.scheduleRecoveryTransaction { [weak self] nonce in
                guard let self else { return }
                guard self.recoveryCoordinator.isCurrentNonce(nonce) else { return }
                await self.handleRouteUnavailableFromService()
            }
        }
    }

    init(
        factory: any PlaybackPipelineFactory,
        audioSessionOwner: PlaybackAudioSessionOwner? = nil,
        routeService: PlaybackAudioRouteService? = nil,
        audioEventMonitor: SystemAudioEventMonitor? = nil
    ) {
        let registry = audioSessionOwner?.registry ?? ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let backendFactory = SystemPlaybackBackendFactory(pipelineFactory: factory)
        self.init(
            registry: registry,
            audioSessionOwner: audioSessionOwner,
            routeService: routeService,
            audioEventMonitor: audioEventMonitor,
            backendFactory: backendFactory,
            allocator: registry.allocator
        )
    }

    init(backendFactory: any PlaybackBackendFactory) {
        let allocator = PlaybackIdentityAllocator()
        let registry = ControlTaskRegistry(allocator: allocator)
        self.init(registry: registry, backendFactory: backendFactory, allocator: allocator)
    }

    public func events() -> AsyncStream<PlaybackState> {
        registry.makeStateStream()
    }

    public func presentations() throws -> AsyncStream<PlaybackPresentationReplacement> {
        do {
            return try presentationRelay.presentations()
        } catch PlaybackPresentationRelayError.identitySpaceExhausted {
            registry.failPresentationControl()
            throw PlaybackPresentationRelayError.identitySpaceExhausted
        }
    }

    public func claimPresentationMountOwnership(
        for replacement: PlaybackPresentationReplacement
    ) -> PlaybackPresentationMountClaimResult {
        #if DEBUG
        beforePresentationMountClaimForTesting?()
        #endif
        return registry.claimPresentationMountOwnership(
            for: replacement,
            relay: presentationRelay
        )
    }

    public func failPresentationControl() {
        registry.failPresentationControl()
    }

    #if DEBUG
    func setRequestScopedControlCheckpointForTesting(
        _ hook: (@Sendable (RequestScopedControlCheckpoint) async -> Void)?
    ) {
        requestScopedControlCheckpoint = hook
    }

    func setBeforePresentationCommitForTesting(_ hook: (@Sendable () -> Void)?) {
        beforePresentationCommitForTesting = hook
    }

    func setBeforePresentationMountClaimForTesting(_ hook: (@Sendable () -> Void)?) {
        beforePresentationMountClaimForTesting = hook
    }

    func setPresentationRelayDeliveryHooksForTesting(
        before: (@Sendable (UInt64, Bool) -> Void)? = nil,
        after: (@Sendable (UInt64, Bool) -> Void)? = nil
    ) {
        presentationRelay.setDeliveryHooksForTesting(before: before, after: after)
    }
    #endif

    public func playbackMediaInformation() -> AsyncStream<PlaybackMediaInformation?> {
        registry.makeMediaStream(initial: currentMediaInformation)
    }

    public func play(_ request: PlaybackRequest) async {
        await preparePlayback(request, afterMediaInformationReset: nil)
    }

    public func play(_ request: PlaybackRequest,
                     afterMediaInformationReset: @escaping @Sendable () async -> Void) async {
        await preparePlayback(request, afterMediaInformationReset: afterMediaInformationReset)
    }

    private func preparePlayback(_ request: PlaybackRequest,
                                 afterMediaInformationReset: (@Sendable () async -> Void)?) async {
        guard !Task.isCancelled else { return }
        let originalActionEpoch = AudioSessionLifecycleEpoch(registry.executor.safetyIngress.snapshot)
        let (generation, overflow) = playAdmissionGeneration.addingReportingOverflow(1)
        guard !overflow else { return }
        playAdmissionGeneration = generation
        diagnosticStage = "play_entry"
        recoveryCoordinator.cancelCurrentRecovery()
        // Revoke old arm authority before replacement preparation starts. This
        // transition has its own generation because independently queued actor
        // calls must not rely on FIFO delivery for correctness.
        await watchdog.beginReplacement(generation: generation, retiring: latestAdmittedSession)
        guard !Task.isCancelled, playAdmissionGeneration == generation else { return }
        // 新播放请求一进入actor就撤销旧UI所有权，不能让前驱资源排空时间延长旧画面寿命。
        if let context = registry.outputResourceContextSnapshot() {
            finishPresentation(for: context.sessionIdentity)
        } else {
            presentationRelay.finish()
        }
        clearMediaInformation()
        // 入口时冻结身份与预算；前驱排空、SDK配置及route稳定都不能重置起点。
        let sessionIdentity: PlaybackSessionIdentity
        let parentDeadline: CurrentPlaybackOperationDeadlineTicket
        do {
            diagnosticStage = "admitting_request"
            parentDeadline = try await admitAfterJoiningCleanup(requestID: request.id, generation: generation,
                originalActionEpoch: originalActionEpoch)
            guard case .coldStart(let budget) = parentDeadline else { diagnosticStage = "parentDeadline_not_coldStart"; return }
            sessionIdentity = budget.identity.sessionIdentity
        } catch is CancellationError {
            return
        } catch {
            guard playAdmissionGeneration == generation else { return }
            diagnosticStage = "admit_failed"
            publish(.failed(Self.failure(for: .capture(error, stage: "startup.admission"))))
            return
        }
        guard playAdmissionGeneration == generation else { return }
        invalidateSession()
        let runIdentity = PlaybackRunIdentity(sessionID: sessionIdentity.sessionID, requestID: request.id)
        
        terminalMetricsProvider = nil
        clearMediaInformation()
        
        controllerState.request = request
        controllerState.userPaused = false
        controllerState.readinessCycle = 0
        controllerState.activeRoutePorts = nil
        publish(.preparing(request))
        if let afterMediaInformationReset {
            await afterMediaInformationReset()
            // A queued UI callback may return after Stop or a newer play attempt.
            guard !Task.isCancelled, playAdmissionGeneration == generation, isCurrent(runIdentity) else { return }
        }

        // 1. Predecessor teardown
        diagnosticStage = "joining_cleanup"
        await joinOwnedSessionCleanup(reason: .stop)
        guard isCurrent(runIdentity) else { diagnosticStage = "predecessor_not_current"; return }
        
        // 2. Acquisition & Cold Start Deadline
        let committedHandoff: OutputAcquisitionHandoff
        do {
            diagnosticStage = "begin_acquisition"
            guard let acquisition = try registry.beginOutputAcquisition(
                admission: parentDeadline,
                resetRecoveryMandatorySuffix: 3_000_000_000
            ) else {
                diagnosticStage = "beginOutputAcquisition_failed"
                throw StartupFailure.acquisition.playbackFailure
            }
            
            let receiver = routeService ?? defaultReceiver
            guard try audioSessionOwner.startAcquisition(acquisition, receiver: receiver) else {
                diagnosticStage = "startAcquisition_failed"
                _ = registry.cancelAcquisitionSession()
                throw StartupFailure.acquisitionStart.playbackFailure
            }
            
            interruptionActive = registry.executor.safetyIngress.snapshot.interruptionState == .began
            guard let reg = audioSessionOwner.registration(for: acquisition),
                  reg.identity.sessionIdentity == sessionIdentity,
                  let resource = registry.outputResourceContextSnapshot(), resource.sessionIdentity == sessionIdentity
            else {
                diagnosticStage = "registration_lookup_failed"
                throw StartupFailure.registration.playbackFailure
            }
            let audioGroup = try registry.createGroup(
                resource: .monitor(session: sessionIdentity, lifecycle: reg.identity.monitorLifecycle),
                parent: resource.reservation.ownerGroup)
            let audioDrain = try registry.enqueue(group: audioGroup, slot: .systemEventRelay, policy: .safetyBypass)
            let leaseID = reg.identity.leaseID
            let lease = PlaybackAudioSessionLease(
                id: leaseID,
                generation: leaseID,
                isInterruptedAtAcquisition: interruptionActive
            )
            let audioRelay = PlaybackAudioSessionEventRelay(identity: runIdentity, lease: lease) {
                [weak self] identity, lease, key, drain in
                await self?.receiveAudioSessionEvent(key, lease: lease, identity: identity, drain: drain)
            }
            audioRelay.terminalReceiver = self
            // 先登记准确owner但不开放receiver；暴露入口后原固定ring的overflow即可同步撤权。
            guard registry.prepareAudioEventRelayBinding(audioRelay, to: audioDrain)
            else {
                diagnosticStage = "prepareAudioEventRelayBinding_failed"
                throw StartupFailure.relayPreparation.playbackFailure
            }
            guard registry.bindEventRelay(audioRelay, to: audioDrain) else {
                diagnosticStage = "bindEventRelay_failed"
                throw StartupFailure.relayBinding.playbackFailure
            }
            let initialSafety = registry.executor.safetyIngress.snapshot
            resumeVetoRequired = initialSafety.interruptionVeto && initialSafety.interruptionState != .began
            systemPauseRequired = initialSafety.interruptionVeto
            if resumeVetoRequired { publish(.paused(request)) }

            var token: OutputAcquisitionCommitToken?
            while token == nil {
                guard isCurrent(runIdentity) else {
                    diagnosticStage = "acquisition_token_not_current"
                    // 真实SDK失败可先撤销admission；返回前只join这个session的原terminal尾部。
                    await registry.joinOwnedTerminalCleanup(session: sessionIdentity)
                    return
                }
                token = registry.outputAcquisitionCommitSnapshot()
                if token != nil { break }
                diagnosticStage = "waiting_for_token"
                // began期间保留原acquisition；ended只能继续其准确configured lease，不能重acquire。
                if let acquiring = registry.outputResourceContextSnapshot(),
                   acquiring.sessionIdentity == sessionIdentity,
                   let next = try? registry.beginOutputAcquisitionActivation(contextNonce: acquiring.contextNonce) {
                    _ = audioSessionOwner.invoke(next, receiver: receiver)
                }
                guard await registry.waitForPlaybackProgress(.acquisition(acquisition)) else {
                    diagnosticStage = "waitForPlaybackProgress_acquisition_failed"
                    return
                }
            }
            
            guard let validToken = token else {
                diagnosticStage = "validToken_nil"
                _ = registry.cancelAcquisitionSession()
                throw StartupFailure.acquisitionToken.playbackFailure
            }
            
            var handoff: OutputAcquisitionHandoff?
            var currentToken = validToken
            for _ in 0..<50 {
                guard isCurrent(runIdentity) else {
                    diagnosticStage = "commit_not_current"
                    await registry.joinOwnedTerminalCleanup(session: sessionIdentity)
                    return
                }
                let result = try registry.commitAcquisitionRelayAndContext(currentToken)
                switch result {
                case .committed(let h):
                    handoff = h
                case .retry(let next):
                    currentToken = next
                case .rejected:
                    diagnosticStage = "commitAcquisition_rejected"
                    _ = registry.cancelAcquisitionSession()
                    throw StartupFailure.acquisitionCommit.playbackFailure
                }
                if handoff != nil { break }
            }
            
            guard let finalHandoff = handoff else {
                diagnosticStage = "finalHandoff_nil"
                _ = registry.cancelAcquisitionSession()
                throw StartupFailure.acquisitionHandoff.playbackFailure
            }
            committedHandoff = finalHandoff
            
            let safety = registry.executor.safetyIngress.snapshot
            let ownerInterrupted = audioSessionOwner.isInterruptedAtAcquisition
            interruptionActive = safety.interruptionState == .began || ownerInterrupted
            // 通用suspend标记也会由旧输出teardown置位，不得将它当成新session的物理中断。
            systemPauseRequired = interruptionActive || safety.interruptionVeto
            if systemPauseRequired { advanceReadinessCycle() }
            
            if let routeService {
                routeService.bindSession(registration: reg, initialSampler: finalHandoff.sampler)
            }
        } catch {
            diagnosticStage = "acquisition_threw_\(error)"
            guard isCurrent(runIdentity) else {
                await registry.joinOwnedTerminalCleanup(session: sessionIdentity)
                return
            }
            let failure: PlaybackFailure
            if case let .failed(original) = registry.playbackStateSnapshot() { failure = original }
            else if let typed = error as? PlaybackFailure { failure = typed }
            else if let core = error as? PlaybackCoreError { failure = Self.failure(for: core) }
            else { failure = Self.failure(for: .capture(error, stage: "startup.acquisition")) }
            registry.deactivateOutputEventRelays(session: sessionIdentity)
            routeService?.unbindSession()
            if let context = registry.outputResourceContextSnapshot(), context.sessionIdentity == sessionIdentity,
               let owner = context.owner, owner.reason.releasesLease {
                _ = registry.startOwnedTerminalCleanup(owner: owner, receiver: self, terminalState: .failed(failure))
                await registry.joinOwnedTerminalCleanup(session: sessionIdentity)
            } else {
                publish(.failed(failure))
            }
            return
        }
        
        diagnosticStage = "calling_prepare_successor"
        await prepareSuccessor(request: request, runIdentity: runIdentity,
            contextNonce: committedHandoff.successorContextNonce, owner: nil)
    }


    private func admitAfterJoiningCleanup(requestID: UUID, generation: UInt64,
        originalActionEpoch: AudioSessionLifecycleEpoch) async throws -> CurrentPlaybackOperationDeadlineTicket {
        while true {
            // A scoped close may arrive before this request has an installed
            // controller state. Never admit its canceled startup after cleanup.
            guard !Task.isCancelled, playAdmissionGeneration == generation else { throw CancellationError() }
            do {
                let admission = try registry.admitPlaybackRequest(requestID: requestID, expectedEpoch: originalActionEpoch)
                if case .coldStart(let budget) = admission {
                    latestAdmittedSession = budget.identity.sessionIdentity
                }
                return admission
            } catch ControlTaskRegistry.Failure.cleanupTailPending {
                await registry.joinAutomaticCleanupTailBeforeAdmission()
            }
        }
    }

    private func prepareSuccessor(request: PlaybackRequest, runIdentity: PlaybackRunIdentity,
        contextNonce: UInt64, owner: OutputTransitionOwnerTicket?, fromEventRelay: Bool = false,
        resetActivationNonce: UInt64? = nil) async {
        diagnosticStage = "prepare_successor_entry"
        let sessionIdentity = PlaybackSessionIdentity(sessionID: runIdentity.sessionID, requestID: runIdentity.requestID)
        // 冷启动与handoff共用真实route、factory、prepare及一次activation入口。
        do {
            var stableCommit: StableRouteCommitIdentity?
            while stableCommit == nil {
                diagnosticStage = "waiting_for_stable_commit"
                guard isCurrent(runIdentity) else { diagnosticStage = "route_not_current"; return }
                stableCommit = registry.stableRouteCommitSnapshot()
                if stableCommit != nil { break }
                guard await registry.waitForPlaybackProgress(.route(sessionIdentity)) else {
                    diagnosticStage = "waitForPlaybackProgress_route_failed"
                    return
                }
            }
            guard let stableCommit else {
                diagnosticStage = "stableCommit_nil"
                throw StartupFailure.stableRoute.playbackFailure
            }
            diagnosticStage = "stable_commit_obtained"
            guard let successor = registry.outputResourceContextSnapshot() else {
                diagnosticStage = "successor_snapshot_nil"
                throw StartupFailure.successorContext.playbackFailure
            }
            guard successor.owner == owner else {
                diagnosticStage = "successor_owner_mismatch"
                throw StartupFailure.successorOwner.playbackFailure
            }
            let successorNonce: UInt64
            if let resetActivationNonce {
                // reset稳定提交会换context nonce；只承接原真实activation的准确rebase，
                // 不能把任意latest context当成原completion的后继。
                guard stableCommit.authority.audioSessionActivationNonce == resetActivationNonce,
                      successor.retainedRebase?.stableCommit == stableCommit,
                      successor.retainedRebase?.contextNonce == successor.contextNonce else {
                    diagnosticStage = "resetActivationNonce_mismatch"
                    throw StartupFailure.resetReceipt.playbackFailure
                }
                successorNonce = successor.contextNonce
            } else {
                guard successor.contextNonce == contextNonce else {
                    diagnosticStage = "successorNonce_mismatch"
                    throw StartupFailure.successorNonce.playbackFailure
                }
                successorNonce = contextNonce
            }
            if owner == nil {
                guard
                      registry.seal(successor.reservation.workGroup),
                      try registry.renewOutputCycle(contextNonce: successorNonce) != nil else {
                    diagnosticStage = "seal_or_renewOutputCycle_failed"
                    throw StartupFailure.outputCycle.playbackFailure
                }
            }
            guard let rebase = try registry.rebaseRetainedOutput(contextNonce: successorNonce, stableCommit: stableCommit, owner: owner) else {
                diagnosticStage = "rebaseRetainedOutput_nil"
                throw StartupFailure.outputRebase.playbackFailure
            }

            let backendIdentity: PlaybackBackendIdentity
            if let claim = rebase.successorClaim {
                diagnosticStage = "claiming_successor"
                guard let factoryTicket = try registry.claimOutputSuccessor(claim),
                      let creation = registry.outputResourceContextSnapshot(),
                      creation.sourceTask == factoryTicket,
                      let candidateID = creation.candidateBackendIdentity,
                      let kind = creation.desiredBackendKind else {
                    diagnosticStage = "claimOutputSuccessor_guards_failed"
                    throw StartupFailure.factoryClaim.playbackFailure
                }
                backendIdentity = candidateID
                let relay = PlaybackSessionEventRelay(identity: runIdentity) { [weak self] identity, event in
                    await self?.receivePipelineEvent(event, identity: identity, backendIdentity: candidateID)
                }
                let relayParent = kind == .hlsAVPlayer
                    ? creation.reservation.ownerGroup : creation.reservation.workGroup
                let relayGroup = try registry.createGroup(resource: .backend(candidateID), parent: relayParent)
                let relayDrain = try registry.enqueue(group: relayGroup, slot: .accounting, policy: .routeNeutral)
                guard registry.bindEventRelay(relay, to: relayDrain) else {
                    diagnosticStage = "bind_factory_relay_failed"
                    throw StartupFailure.factoryRelayBinding.playbackFailure
                }
                guard registry.startOutputFactoryOperation(factoryTicket, input: .init(factory: backendFactory,
                        kind: kind, identity: candidateID, request: request, tuning: tuning, relay: relay)) else {
                    diagnosticStage = "startOutputFactory_failed"
                    throw StartupFailure.factoryStart.playbackFailure
                }
                diagnosticStage = "joining_factory"
                switch await registry.joinOutputBackendOperation(factoryTicket) {
                case .succeeded:
                    diagnosticStage = "factory_succeeded"
                case .failed(let error):
                    diagnosticStage = "factory_failed_\(error)"
                    throw error
                case .canceled:
                    diagnosticStage = "factory_canceled"
                    return
                }
            } else {
                guard try registry.reprepareQuiescentOutput(rebase) != nil,
                      let installed = registry.outputResourceContextSnapshot(),
                      let candidateID = installed.candidateBackendIdentity else {
                    diagnosticStage = "reprepareQuiescentOutput_failed"
                    throw StartupFailure.outputReprepare.playbackFailure
                }
                backendIdentity = candidateID
            }

            guard let installed = registry.outputResourceContextSnapshot(), installed.phase == .installed,
                  installed.candidateBackendIdentity == backendIdentity,
                  let prepareCommand = installed.sourceTask, isCurrent(runIdentity),
                  registry.startOutputPrepareOperation(prepareCommand) else {
                diagnosticStage = "startOutputPrepare_guards_failed"
                return
            }
            diagnosticStage = "joining_prepare"
            switch await registry.joinOutputBackendOperation(prepareCommand) {
            case .succeeded:
                diagnosticStage = "prepare_succeeded"
            case .failed(let error):
                diagnosticStage = "prepare_failed_\(error)"
                throw error
            case .canceled:
                diagnosticStage = "prepare_canceled"
                return
            }
            guard let prepared = registry.outputResourceContextSnapshot(),
                  prepared.contextNonce == installed.contextNonce, prepared.prepared,
                  isCurrent(runIdentity) else {
                diagnosticStage = "prepared_guards_failed"
                return
            }
            #if DEBUG
            beforePresentationCommitForTesting?()
            #endif
            guard try publishInstalledPresentation() else {
                diagnosticStage = "publishInstalledPresentation_failed"
                return
            }
            if controllerState.userPaused {
                publish(.paused(request))
            } else if systemPauseRequired {
                publish(resumeVetoRequired ? .paused(request) : .recovering(request))
            }
            diagnosticStage = "calling_startPreparedSampleBuffer"
            registry.startPreparedSampleBuffer(contextNonce: prepared.contextNonce, backendIdentity: backendIdentity,
                readinessCycle: controllerState.readinessCycle,
                initiallyPaused: controllerState.userPaused || systemPauseRequired)
            if !controllerState.userPaused && !systemPauseRequired {
                let activationControlRevision = userControlRevision
                guard let activation = try registry.beginOutputActivation(contextNonce: prepared.contextNonce),
                      registry.startOutputActivationOperation(activation) else {
                    diagnosticStage = "startOutputActivation_failed"
                    return
                }
                diagnosticStage = "joining_activation"
                let outcome = await registry.joinOutputBackendOperation(activation)
                guard ownsUserControl(runIdentity, revision: activationControlRevision) else { return }
                switch outcome {
                case .succeeded:
                    let isHLS = registry.outputResourceContextSnapshot()?.desiredBackendKind == .hlsAVPlayer
                    if rebase.successorClaim == nil || isHLS {
                        if isHLS {
                            // The original startup/recovery media deadline stays
                            // live until the coordinator observes clock advance.
                            recoveryCoordinator.resetRecovery.resetFinished()
                        }
                        publish(.playing(request))
                    }
                    // HLS observation starts from direct AVPlayer media-clock
                    // samples under its exact Registry activation. Successful
                    // rate admission alone must not arm a stall watchdog.
                    guard ownsUserControl(runIdentity, revision: activationControlRevision) else { return }
                    diagnosticStage = isHLS ? "hls_playing" : "activation_succeeded_waiting_for_pipeline"
                case .failed(let error):
                    diagnosticStage = "activation_failed_\(error)"
                    throw error
                case .canceled:
                    diagnosticStage = "activation_canceled"
                    return
                }
            } else if controllerState.userPaused { publish(.paused(request)) }
            controllerState.activeRoutePorts = stableCommit.authority.semanticIdentity?.ports
            if resetActivationNonce != nil {
                recoveryCoordinator.resetRecovery.resetFinished()
            }

        } catch {
            guard isCurrent(runIdentity) else { return }
            let failure: PlaybackFailure
            if let typed = error as? PlaybackFailure { failure = typed }
            else if let core = error as? PlaybackCoreError { failure = Self.failure(for: core) }
            else { failure = Self.failure(for: .capture(error, stage: "startup.successor")) }
            if fromEventRelay {
                if let context = registry.outputResourceContextSnapshot() {
                    beginOwnedBackendTerminal(context: context, terminalState: .failed(failure))
                }
                return
            }
            registry.deactivateOutputEventRelays(session: sessionIdentity)
            finishPresentation(for: sessionIdentity)
            await joinOwnedSessionCleanup(reason: .terminal, terminalState: .failed(failure))
        }
    }

    public func setPaused(_ paused: Bool) async {
        _ = await setPaused(paused, expectedRequestID: nil)
    }

    public func setPaused(_ paused: Bool, requestID: UUID) async {
        _ = await setPaused(paused, expectedRequestID: requestID)
    }

    public func setPausedAcknowledged(_ paused: Bool, requestID: UUID) async -> PlaybackPauseCommandResult {
        await setPaused(paused, expectedRequestID: requestID)
    }

    private func setPaused(_ paused: Bool, expectedRequestID: UUID?) async -> PlaybackPauseCommandResult {
        #if DEBUG
        if expectedRequestID != nil { await requestScopedControlCheckpoint?(.pauseIngress) }
        #endif
        // FullScreen cancels the originating pause task before every retry.
        // Actor hops preserve that task's cancellation capability, even though
        // retry deliberately reuses the same PlaybackRequest UUID. Check it
        // before adopting the current admittedRun, not only after a suspension.
        guard !Task.isCancelled,
              let request = controllerState.request,
              expectedRequestID.map({ $0 == request.id }) ?? true,
              let controlRun = admittedRun, controlRun.requestID == request.id else { return .superseded }
        switch registry.playbackStateSnapshot() {
        case .failed, .stopped, .idle:
            return .rejected(.unavailable)
        case .preparing, .buffering, .recovering, .playing, .paused:
            break
        }
        
        guard let context = registry.outputResourceContextSnapshot() else { return .superseded }
        let safety = registry.executor.safetyIngress.snapshot
        // 中断未结束时无法兑现播放；拒绝必须先于用户意图和命令修订号的修改。
        // 否则一次无效点击会取消手动暂停，甚至在系统允许时意外自动播放。
        if !paused, safety.interruptionState == .began { return .rejected(.audioInterruption) }
        let resumeEpoch = AudioSessionLifecycleEpoch(safety)
        // Safety callbacks fold synchronously before their actor messages arrive.
        // Admit this action against that current physical state, even if the
        // controller's reset/ended presentation flags have not caught up yet.
        let requiresExplicitResume = resumeVetoRequired || safety.interruptionVeto || safety.mediaServicesResumeRequired
        // An idempotent duplicate does not cancel the earlier physical command.
        // In particular a duplicate Play rejected by resumeRequestInFlight must
        // not strand the original resume waiter with an obsolete revision.
        let duplicatePause = paused && controllerState.userPaused
        let duplicateResume = !paused && (requiresExplicitResume ? resumeRequestInFlight == resumeEpoch : !controllerState.userPaused)
        if !duplicatePause && !duplicateResume { userControlRevision &+= 1 }
        let controlRevision = userControlRevision
        let sessionIdentity = context.sessionIdentity
        guard sessionIdentity.requestID == request.id else { return .superseded }
        if !paused, requiresExplicitResume {
            if resumeRequestInFlight == resumeEpoch { return .accepted }
            guard let run = admittedRun, let lease = registry.audioSessionLease(session: sessionIdentity) else {
                return .rejected(.unavailable)
            }
            let previousUserPaused = controllerState.userPaused
            controllerState.userPaused = false
            publish(.paused(request))
            resumeRequestInFlight = resumeEpoch
            await registry.joinOwnedTerminalCleanup()
            guard isCurrent(run), ownsUserControl(controlRun, revision: controlRevision),
                  AudioSessionLifecycleEpoch(registry.executor.safetyIngress.snapshot) == resumeEpoch else { return .superseded }
            if let retained = registry.outputResourceContextSnapshot(), let owner = retained.owner,
               owner.reason == .recovery, retained.pendingReset == nil {
                // 新中断可能早于旧 SDK 激活返回；当时排空证明尚不能成立。
                // 本次显式重试重新核验真实终态，不能永久沿用上次未完成的排空结果。
                _ = registry.settleOutputInterruptionDrain(owner: owner)
                _ = try? registry.finishRetainedOutputCleanup(owner: owner)
            }
            if !audioSessionOwner.requestResume(for: lease, expectedEpoch: resumeEpoch) {
                clearResumeRequest(matching: resumeEpoch)
                controllerState.userPaused = previousUserPaused
                return .rejected(.unavailable)
            }
            if context.phase == .pendingLeaseAcquisition, resumeRequestInFlight == resumeEpoch {
                // 此session仍由原acquisition等待者消费真实active completion，不启动第二prepare。
                resumeVetoRequired = false
                systemPauseRequired = false
            }
            return .accepted
        }
        let userControl = OutputUserControlRequest(
            kind: paused ? .pause : .resume,
            sessionIdentity: sessionIdentity,
            expectedOwner: context.owner,
            contextNonce: context.contextNonce,
            interruptionEpoch: safety.interruptionEpoch,
            mediaServicesEpoch: safety.mediaServicesEpoch,
            resetPreRouteBinding: context.resetPreRouteBinding
        )
        let controlResult = registry.performOutputUserControl(userControl)
        if case .rejected = controlResult { return .rejected(.unavailable) }
        if paused { resumeRequestInFlight = nil }
        
        guard controllerState.userPaused != paused else { return .accepted }
        controllerState.userPaused = paused
        advanceReadinessCycle()
        // The existing recovery owner may already be draining the old output.
        // Fold presentation intent now, even when no second pause owner is admitted.
        if paused { publish(.paused(request)) }
        if context.phase == .pendingLeaseAcquisition {
            // Registry already folded intent and canceled any pending activation.
            // The original acquisition caller still owns physical settlement and
            // preparation; there is no backend to suspend or pause owner to create.
            publish(paused ? .paused(request) : (systemPauseRequired ? .recovering(request) : .preparing(request)))
            return .accepted
        }
        if context.phase == .pendingSuccessorLease {
            publish(paused ? .paused(request) : .recovering(request))
            guard !paused, let run = admittedRun else { return .accepted }
            if context.pendingReset != nil {
                await continueResetRecovery(identity: run)
            } else if safety.interruptionState != .began, let lease = registry.audioSessionLease(session: sessionIdentity) {
                resumeRequestInFlight = resumeEpoch
                await registry.joinOwnedTerminalCleanup()
                guard isCurrent(run), ownsUserControl(controlRun, revision: controlRevision),
                      AudioSessionLifecycleEpoch(registry.executor.safetyIngress.snapshot) == resumeEpoch else { return .superseded }
                if let owner = registry.outputResourceContextSnapshot()?.owner {
                    _ = try? registry.finishRetainedOutputCleanup(owner: owner)
                }
                if !audioSessionOwner.requestResume(for: lease, expectedEpoch: resumeEpoch) {
                    clearResumeRequest(matching: resumeEpoch)
                }
            }
            return .accepted
        }
        if context.phase == .installed && !context.prepared {
            // prepare在原command中继续；只折叠意图，完成CAS之后才可领取一次activation。
            publish(paused ? .paused(request) : (systemPauseRequired ? .recovering(request) : .preparing(request)))
            return .accepted
        }
        
        if paused {
            let coordinator = OutputCleanupCoordinator(registry: registry)
            guard let owner = try? coordinator.begin(contextNonce: context.contextNonce,
                reason: .pause, at: registry.clock.nowNanoseconds), owner.reason == .pause,
                let original = registry.outputResourceContextSnapshot(), original.owner == owner,
                original.contextNonce == context.contextNonce,
                original.sessionIdentity == sessionIdentity,
                original.candidateBackendIdentity == context.candidateBackendIdentity,
                let stop = original.suspend else { return .superseded }
            // The MainActor relay can start this exact runner after user-control
            // ingress revokes rate and before this actor admits the pause owner.
            // First-start remains strict; losing that race still joins the same
            // captured ticket, never a newer owner's or successor's suspension.
            _ = registry.startOutputSuspendOperation(stop.task, owner: owner)
            guard case .succeeded = await registry.joinOutputBackendOperation(stop.task),
                  ownsUserControl(controlRun, revision: controlRevision),
                  registry.finishOutputPause(owner: owner) else { return .superseded }
            // A prepare notification can lose to this pause owner. Replay after
            // the retained pause settles, even when there will be no activation.
            refreshPreparedMediaInformation(for: stop.lifecycle)
            await watchdog.disarm(session: sessionIdentity, controlRevision: controlRevision)
            guard ownsUserControl(controlRun, revision: controlRevision) else { return .superseded }
            registry.updatePreparedSampleBufferPause(contextNonce: original.contextNonce,
                paused: true, readinessCycle: controllerState.readinessCycle)
            publish(.paused(request))
        } else if systemPauseRequired {
            publish(.recovering(request))
        } else {
            guard let activation = try? registry.beginOutputActivation(contextNonce: context.contextNonce),
                  registry.startOutputActivationOperation(activation) else { return .superseded }
            let outcome = await registry.joinOutputBackendOperation(activation)
            guard ownsUserControl(controlRun, revision: controlRevision) else { return .superseded }
            switch outcome {
            case .succeeded:
                break // The resumed item must establish fresh media-clock progress.
            case .failed(let error):
                if let context = registry.outputResourceContextSnapshot() {
                    beginOwnedBackendTerminal(context: context, terminalState: .failed(Self.failure(for: error)))
                }
                return .superseded
            case .canceled: return .superseded
            }
            registry.updatePreparedSampleBufferPause(contextNonce: context.contextNonce,
                paused: false, readinessCycle: controllerState.readinessCycle)
            // HLS activation is its readiness acknowledgement; only SampleBuffer
            // reports a later ready event after reopening the shared timebase.
            publish(context.desiredBackendKind == .hlsAVPlayer ? .playing(request) : .preparing(request))
        }
        return .accepted
    }

    /// This marker only coalesces controller actions; Registry still owns physical permission.
    private func clearResumeRequest(matching epoch: AudioSessionLifecycleEpoch) {
        if resumeRequestInFlight == epoch { resumeRequestInFlight = nil }
    }

    private func discardObsoleteResumeRequest() {
        guard let pending = resumeRequestInFlight,
              pending != AudioSessionLifecycleEpoch(registry.executor.safetyIngress.snapshot) else { return }
        clearResumeRequest(matching: pending)
    }

    public func stop() async { await stop(expectedRequestID: nil) }

    public func stop(requestID: UUID) async { await stop(expectedRequestID: requestID) }

    private func stop(expectedRequestID: UUID?) async {
        guard expectedRequestID == nil || !Task.isCancelled else { return }
        let requestID = controllerState.request?.id
        guard expectedRequestID == nil || expectedRequestID == requestID else { return }
        let stoppingRun = admittedRun
        let stoppingPlayGeneration = playAdmissionGeneration
        let reservation = registry.cleanupReservationSnapshot()?.ticket
        // Explicit Stop dismisses an already-settled failure's collector even
        // when its request and physical cleanup reservation have both retired.
        terminalMetricsProvider = nil
        guard requestID != nil || reservation != nil else { return }
        let presentationSession = registry.outputResourceContextSnapshot()?.sessionIdentity
        let originalCleanupTask: ControlTaskTicket?
        if let session = presentationSession, let context = registry.outputResourceContextSnapshot(),
           context.sessionIdentity == session, context.reservation == reservation,
           let owner = context.owner, owner.reason.releasesLease {
            originalCleanupTask = registry.outputCleanupOwnerTask(owner)
        } else { originalCleanupTask = nil }
        userControlRevision &+= 1
        let stoppingControlRevision = userControlRevision
        recoveryCoordinator.cancelCurrentRecovery()
        if let session = presentationSession {
            await watchdog.disarm(session: session, controlRevision: stoppingControlRevision)
        }
        #if DEBUG
        if expectedRequestID != nil { await requestScopedControlCheckpoint?(.stopAfterWatchdog) }
        #endif
        // The watchdog call is a real actor suspension. Do not read a replacement
        // request and accidentally adopt it as the target of this earlier Stop.
        guard expectedRequestID == nil || !Task.isCancelled else { return }
        guard controllerState.request?.id == requestID, admittedRun == stoppingRun,
              stoppingRun != nil || registry.cleanupReservationSnapshot()?.ticket == reservation else {
            // A same-session failure may already have revoked admission. Stop
            // still owes that original physical join, without adopting a newer
            // request or publishing state after its control scope became stale.
            var cleanupTask = originalCleanupTask
            if cleanupTask == nil, let session = presentationSession, let reservation,
               let context = registry.outputResourceContextSnapshot(),
               context.sessionIdentity == session, context.reservation == reservation,
               let owner = context.owner, owner.reason.releasesLease {
                cleanupTask = registry.outputCleanupOwnerTask(owner)
            }
            if let session = presentationSession, let cleanupTask {
                await registry.joinOwnedTerminalCleanup(session: session, task: cleanupTask)
            }
            // The original failure may have installed its terminal collector
            // while Stop was suspended. Only that unchanged control/play scope
            // may dismiss it; a replacement's retained metrics belong to it.
            if playAdmissionGeneration == stoppingPlayGeneration,
               userControlRevision == stoppingControlRevision,
               controllerState.request == nil, admittedRun == nil {
                terminalMetricsProvider = nil
            }
            return
        }
        terminalMetricsProvider = nil
        if let stoppingRun {
            _ = registry.cancelPlaybackRequest(.init(sessionID: stoppingRun.sessionID, requestID: stoppingRun.requestID))
        }
        invalidateSession()
        clearMediaInformation()
        controllerState.request = nil
        controllerState.userPaused = false
        controllerState.readinessCycle = 0
        controllerState.activeRoutePorts = nil
        if let presentationSession {
            finishPresentation(for: presentationSession)
        } else {
            presentationRelay.finish()
        }
        
        await joinOwnedSessionCleanup(reason: .stop)
        guard registry.playbackRequestAdmissionSnapshot() == nil, admittedRun == nil else { return }
        if case .failed = registry.playbackStateSnapshot() { return }
        
        publish(.stopped)
    }

    private func joinOwnedSessionCleanup(reason: OutputTransitionReason, terminalState: PlaybackState = .stopped) async {
        guard let reservation = registry.cleanupReservationSnapshot()?.ticket,
              case .session(let session) = reservation.ownerGroup.resourceIdentity else { return }
        await registry.joinOwnedTerminalCleanup(session: session)
        guard let context = registry.outputResourceContextSnapshot(),
              context.sessionIdentity == session, context.reservation.ownerGroup == reservation.ownerGroup,
              let owner = try? registry.beginOutputTransition(contextNonce: context.contextNonce,
                reason: reason, anchorInstant: registry.clock.nowNanoseconds, teardown: true) else { return }
        guard registry.startOwnedTerminalCleanup(owner: owner, receiver: self, terminalState: terminalState) else {
            await registry.joinOwnedTerminalCleanup(session: session)
            return
        }
        await registry.joinOwnedTerminalCleanup(session: session)
    }

    private func teardownCurrentSession(
        reason: OutputTransitionReason = .stop,
        exactOwner: OutputTransitionOwnerTicket? = nil
    ) async {
        if let context = registry.outputResourceContextSnapshot() {
            let coordinator = OutputCleanupCoordinator(registry: registry)
            let now = registry.clock.nowNanoseconds
            if let owner = exactOwner ?? (try? coordinator.begin(
                contextNonce: context.contextNonce,
                reason: reason,
                at: now,
                teardown: true
            )), registry.outputResourceContextSnapshot()?.owner == owner {
                guard await registry.joinOutputBackendOperations(owner: owner) else { return }
                _ = try? coordinator.advance(owner: owner)
                guard await registry.joinOutputEventRelays(owner: owner) else { return }
                var previousTicket: ControlTaskTicket?
                var loopCount = 0
                while registry.outputResourceContextSnapshot()?.owner == owner,
                      registry.ownedResourceSnapshot() != nil {
                    guard let ticket = try? coordinator.advance(owner: owner) else {
                        guard await registry.waitForPlaybackProgress(.cleanup(owner)) else { return }
                        continue
                    }
                    loopCount += 1
                    if loopCount > 50 { break }
                    guard let reservation = registry.cleanupReservationSnapshot() else { break }
                    // 更强stop/terminal继承原recovery/pause suspend票，不能按预留槽猜其身份。
                    if ticket == registry.outputResourceContextSnapshot()?.suspend?.task {
                        let currentContext = registry.outputResourceContextSnapshot()
                        if let stop = currentContext?.suspend,
                           let invocation = registry.claimOutputBackendCleanup(ticket, owner: owner),
                           invocation.lifecycle == stop.lifecycle,
                           let suspendInvocation = invocation.suspendInvocation {
                            let result = await invocation.backend.suspendOutput(invocation: suspendInvocation)
                            _ = registry.completeOutputSuspend(result,
                                invocation: suspendInvocation,
                                backend: invocation.backend)
                        } else {
                            break
                        }
                    } else if ticket == reservation.task(for: .retirement) {
                        if let invocation = registry.claimOutputBackendCleanup(ticket, owner: owner),
                           let lifecycle = invocation.lifecycle {
                            let result = await registry.performOutputRetirement(invocation)
                            #if DEBUG
                            PlaybackDiagnosticTracker.shared.append("teardown_retire_\(result)")
                            #endif
                            guard result == .confirmedLocalOutputStopped,
                                  coordinator.completeRetirement(ticket, lifecycle: lifecycle) else {
                                #if DEBUG
                                PlaybackDiagnosticTracker.shared.append("teardown_retire_failed_or_unconfirmed")
                                #endif
                                return
                            }
                        } else {
                            break
                        }
                    } else if ticket == reservation.task(for: .teardown) {
                        if let invocation = registry.claimOutputBackendCleanup(ticket, owner: owner) {
                            _ = coordinator.completeTeardown(ticket, backend: invocation.backend.identity,
                                contextNonce: invocation.contextNonce)
                        } else {
                            break
                        }
                    } else if ticket == reservation.task(for: .monitorStop) {
                        let startsMonitorStop = registry.phase(of: ticket) == .queued
                        if startsMonitorStop, !registry.claimStart(ticket) { break }
                        guard registry.phase(of: ticket) == .running else { break }
                        let monitorLifecycle: UInt64?
                        if let snap = registry.ownedResourceSnapshot() {
                            switch snap.payload {
                            case .monitor(_, let lifecycle):
                                monitorLifecycle = lifecycle
                            case .lease(_, _, let opt, _):
                                monitorLifecycle = opt
                            case .backend(_, _, _, let opt, _):
                                monitorLifecycle = opt
                            }
                        } else {
                            monitorLifecycle = nil
                        }
                        guard let monitorLifecycle else { break }
                        if startsMonitorStop { routeService?.unbindSession() }
                        // Claim/unbind once; callback and sampler tails may reject the ACK until
                        // their real exit. Retry only this exact running task after owned progress.
                        // This wait is one stage, not an outer-loop iteration or a new stop claim.
                        while true {
                            guard let current = registry.outputResourceContextSnapshot(),
                                  current.owner == owner, current.monitorStop == ticket else { return }
                            if coordinator.completeMonitorStop(ticket, lifecycle: monitorLifecycle) { break }
                            guard registry.phase(of: ticket) == .running,
                                  await registry.waitForPlaybackProgress(.cleanup(owner)) else { return }
                        }
                    } else if ticket == reservation.task(for: .audioSession) {
                        _ = audioSessionOwner.invoke(ticket, receiver: defaultReceiver)
                        while true {
                            let snap = registry.outputResourceContextSnapshot()
                            if snap?.owner == nil || registry.cleanupReservationSnapshot() == nil { break }
                            if (try? coordinator.advance(owner: owner)) != ticket { break }
                            guard await registry.waitForPlaybackProgress(.cleanup(owner)) else { return }
                        }
                        if (try? coordinator.advance(owner: owner)) == ticket {
                            break
                        }
                    } else if ticket == reservation.task(for: .leaseRelease) {
                        if let _ = registry.claimOwnedResourceReleaseRunner(ticket) {
                            _ = registry.complete(ticket)
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                    if ticket == previousTicket {
                        break
                    }
                    previousTicket = ticket
                }
                
                if registry.ownedResourceSnapshot() == nil, let reservation = registry.cleanupReservationSnapshot() {
                    // recovery升级stop可复用未承诺槽的原owner；不能按预留槽补造另一张完成票。
                    if let originalOwnerTask = registry.outputCleanupOwnerTask(owner) {
                        _ = registry.complete(originalOwnerTask)
                    }
                    _ = registry.releaseCleanupReservation(reservation.ticket)
                }
            }
        } else {
            _ = registry.cancelAcquisitionSession()
        }
        
        routeService?.unbindSession()
    }

    public func setTuning(_ tuning: PlaybackTuning) async {
        self.tuning = tuning
        registry.updateInstalledSampleBufferTuning(tuning)
    }

    public func playbackMetricsSnapshot(window: Duration) -> PlaybackMetricsSnapshot? {
        registry.metricsProjection(window: window)
            ?? terminalMetricsProvider?.snapshot(window: window)
    }

    func publishRouteRecovering(request: PlaybackRequest) {
        publish(controllerState.userPaused ? .paused(request) : .recovering(request))
    }

    func publishRouteUnavailableFailure() {
        publish(.failed(Self.routeUnavailableFailure))
    }

    func handleRouteCommit(_ commit: StableRouteCommitIdentity) async {
        // A queued notification cannot control a newer route or cancel its timer.
        guard registry.stableRouteCommitSnapshot() == commit else { return }
        recoveryCoordinator.cancelRouteUnavailableTimeout()
        guard let request = controllerState.request, let runIdentity = admittedRun, isCurrent(runIdentity) else {
            return
        }
        guard let context = registry.outputResourceContextSnapshot(),
              context.sessionIdentity.requestID == request.id,
              commit.authority.sessionIdentity == context.sessionIdentity else {
            return
        }
        let ports = commit.authority.semanticIdentity?.ports ?? []
        if ports.isEmpty {
            await handleRouteUnavailable(runIdentity: runIdentity, request: request)
            return
        }
        if context.owner != nil {
            return
        }
        guard let targetKind = commit.authority.semanticIdentity?.backend else {
            return
        }
        guard let currentKind = context.desiredBackendKind else {
            return
        }
        if targetKind != currentKind {
            await requestRouteHandoff(to: targetKind)
        } else {
            // The stable-route wake and its notification run independently. A
            // successor may already own this exact commit while its prepare or
            // activation is awaiting the SDK and activeRoutePorts still names
            // the predecessor. Keep that original lifecycle in charge. Derive
            // ownership from the live prepare, so no separate marker can survive
            // cancellation, replacement, or teardown; newer commits still act.
            if context.phase == .installed, let prepare = context.prepareTicket,
               prepare.backendIdentity == context.candidateBackendIdentity,
               prepare.backendIdentity.sessionIdentity == context.sessionIdentity,
               prepare.stableRouteCommitEpoch == commit.epoch,
               prepare.audioAdmissionFenceRevision == commit.authority.audioAdmissionFenceRevision {
                return
            }
            let activePorts = controllerState.activeRoutePorts
            if activePorts == nil {
                controllerState.activeRoutePorts = ports
                await resumeActiveOutputFromRouteRecovery()
            } else if activePorts != ports {
                await requestQuiescentEndpointHandoff()
            }
        }
    }

    func handleRouteUnavailableFromService() async {
        guard let request = controllerState.request, let runIdentity = admittedRun, isCurrent(runIdentity) else {
            return
        }
        await handleRouteUnavailable(runIdentity: runIdentity, request: request)
    }

    func handleRouteUnavailable(runIdentity: PlaybackRunIdentity, request: PlaybackRequest) async {
        await suspendActiveOutputForRouteUnavailable()
        recoveryCoordinator.handleRouteUnavailable(controller: self, runIdentity: runIdentity, request: request)
    }

    func suspendActiveOutputForRouteUnavailable() async {
        guard let request = controllerState.request else { return }
        publishRouteRecovering(request: request)
        controllerState.activeRoutePorts = nil
        guard let context = registry.outputResourceContextSnapshot(),
              context.owner == nil || context.owner?.reason == .pause,
              context.phase == .installed, context.prepared else {
            return
        }
        let coordinator = OutputCleanupCoordinator(registry: registry)
        guard let owner = try? coordinator.begin(contextNonce: context.contextNonce,
            reason: .pause, at: registry.clock.nowNanoseconds), owner.reason == .pause,
            let original = registry.outputResourceContextSnapshot(), original.owner == owner,
            original.contextNonce == context.contextNonce,
            original.sessionIdentity == context.sessionIdentity,
            original.candidateBackendIdentity == context.candidateBackendIdentity,
            let stop = original.suspend else {
            return
        }
        _ = registry.startOutputSuspendOperation(stop.task, owner: owner)
        switch await registry.joinOutputBackendOperation(stop.task) {
        case .succeeded:
            guard registry.finishOutputPause(owner: owner) else { return }
        case .failed(let error):
            beginOwnedBackendTerminal(context: original, terminalState: .failed(Self.failure(for: error)))
            return
        case .canceled: return
        }
        registry.updatePreparedSampleBufferPause(contextNonce: original.contextNonce,
            paused: true, readinessCycle: controllerState.readinessCycle)
    }

    func resumeActiveOutputFromRouteRecovery() async {
        guard let request = controllerState.request,
              let runIdentity = admittedRun,
              isCurrent(runIdentity),
              let context = registry.outputResourceContextSnapshot(),
              context.owner == nil, context.phase == .installed, context.prepared else {
            return
        }
        let revision = userControlRevision
        if case .backend(_, let lifecycle?, _, _, _) = registry.ownedResourceSnapshot()?.payload {
            refreshPreparedMediaInformation(for: lifecycle)
        }
        // Route loss may temporarily publish recovering, but restoring a route
        // must return manual pause to an actionable state without activating it.
        guard !controllerState.userPaused else {
            publish(.paused(request))
            return
        }
        guard !systemPauseRequired else {
            publish(.recovering(request))
            return
        }
        guard let activation = try? registry.beginOutputActivation(contextNonce: context.contextNonce),
              registry.startOutputActivationOperation(activation) else {
            return
        }
        let outcome = await registry.joinOutputBackendOperation(activation)
        guard ownsUserControl(runIdentity, revision: revision) else { return }
        switch outcome {
        case .succeeded:
            guard !controllerState.userPaused, !systemPauseRequired else { return }
            let awaitsPipelineReadiness = registry.updatePreparedSampleBufferPause(
                contextNonce: context.contextNonce,
                paused: false,
                readinessCycle: controllerState.readinessCycle
            )
            // HLS activation (and non-pipeline test backends) acknowledge readiness
            // immediately; a pipeline-backed SampleBuffer backend emits .ready after
            // reopening its shared timebase.
            publish(awaitsPipelineReadiness ? .preparing(request) : .playing(request))
        case .failed(let error):
            if let currentContext = registry.outputResourceContextSnapshot() {
                beginOwnedBackendTerminal(context: currentContext, terminalState: .failed(Self.failure(for: error)))
            }
        case .canceled:
            break
        }
    }

    func handleRouteUnavailableTimeout() async {
        if let context = registry.outputResourceContextSnapshot() {
            beginOwnedBackendTerminal(context: context, terminalState: .failed(Self.routeUnavailableFailure))
            await registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
        } else {
            publishRouteUnavailableFailure()
            await stop()
        }
    }

    func handleWatchdogRecovery(reason: HLSPlaybackWatchdog.TriggerReason) async {
        guard controllerState.request != nil, admittedRun != nil else { return }
        switch reason {
        case .playbackStalled, .bufferStarvation, .playbackBacklogExceeded:
            guard !controllerState.userPaused, !systemPauseRequired else { return }
            _ = await registry.requestCurrentHLSWatchdogRecovery()
        case .prepareBacklogExceeded, .hardCapacityExceeded:
            if let context = registry.outputResourceContextSnapshot() {
                beginOwnedBackendTerminal(context: context, terminalState: .failed(Self.watchdogHardCapacityFailure))
                await registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
            } else {
                await stop()
            }
        }
    }

    func requestQuiescentEndpointHandoff() async {
        guard let request = controllerState.request, let runIdentity = admittedRun,
              let context = registry.outputResourceContextSnapshot(),
              context.sessionIdentity.requestID == request.id,
              let admission = try? registry.admitOutputQuiescentEndpointHandoff(session: context.sessionIdentity) else { return }
        guard admission.startsCleanup else { return }
        clearPresentation()
        advanceReadinessCycle()
        publishRouteRecovering(request: request)
        guard registry.startOwnedInterruptionCleanup(owner: admission.owner, receiver: self) else { return }
        await registry.joinOwnedTerminalCleanup()
        guard isCurrent(runIdentity),
              let retained = registry.outputResourceContextSnapshot(),
              retained.owner == admission.owner, retained.phase == .quiescentBackend,
              let nonce = try? registry.finishRetainedOutputCleanup(owner: admission.owner) else { return }
        await prepareSuccessor(request: request, runIdentity: runIdentity,
            contextNonce: nonce, owner: admission.owner)
    }

    func requestRouteHandoff(to kind: PlaybackBackendKind) async {
        guard let request = controllerState.request, let runIdentity = admittedRun,
              let context = registry.outputResourceContextSnapshot(),
              context.sessionIdentity.requestID == request.id,
              let admission = try? registry.admitOutputHandoff(session: context.sessionIdentity, requestedKind: kind) else { return }
        guard admission.startsCleanup else { return }
        clearPresentation()
        advanceReadinessCycle()
        publishRouteRecovering(request: request)
        guard registry.startOwnedInterruptionCleanup(owner: admission.owner, receiver: self) else { return }
        await registry.joinOwnedTerminalCleanup()
        guard isCurrent(runIdentity),
              let retained = registry.outputResourceContextSnapshot(),
              retained.owner == admission.owner, retained.phase == .pendingSuccessorLease,
              let nonce = try? registry.finishRetainedOutputCleanup(owner: admission.owner) else { return }
        routeService?.resample(reason: .routeConfigurationChange)
        await prepareSuccessor(request: request, runIdentity: runIdentity,
            contextNonce: nonce, owner: admission.owner)
    }

    private func retireRetainedBackend(owner: OutputTransitionOwnerTicket) async {
        guard let context = registry.outputResourceContextSnapshot(), context.owner == owner else { return }
        // 已无backend时不能advance到monitorStop；该排空只退休data plane，lease/monitor继续由原图持有。
        // 否则第二began/reset会遗留一张queued monitorStop，阻止原cycle退休与新proof配置。
        if context.phase == .pendingSuccessorLease || context.phase == .quiescentBackend { return }
        let coordinator = OutputCleanupCoordinator(registry: registry)
        guard await registry.joinOutputBackendOperations(owner: owner) else { return }
        _ = try? coordinator.advance(owner: owner)
        guard await registry.joinOutputEventRelays(owner: owner, pipelineOnly: true) else { return }
        while let currentPhase = registry.outputResourceContextSnapshot()?.phase,
              currentPhase != .pendingSuccessorLease && currentPhase != .quiescentBackend,
              let ticket = try? coordinator.advance(owner: owner) {
            guard let context = registry.outputResourceContextSnapshot(), context.owner == owner else { return }
            if let stop = context.suspend, stop.task == ticket {
                guard let invocation = registry.claimOutputBackendCleanup(ticket, owner: owner),
                      invocation.lifecycle == stop.lifecycle,
                      let suspendInvocation = invocation.suspendInvocation else { return }
                let result = await invocation.backend.suspendOutput(invocation: suspendInvocation)
                guard registry.completeOutputSuspend(result,
                    invocation: suspendInvocation,
                    backend: invocation.backend) else { return }
            } else if context.retirement == ticket {
                guard let invocation = registry.claimOutputBackendCleanup(ticket, owner: owner),
                      let lifecycle = invocation.lifecycle else { return }
                let result = await registry.performOutputRetirement(invocation)
                #if DEBUG
                PlaybackDiagnosticTracker.shared.append("context_retire_\(result)")
                #endif
                guard result == .confirmedLocalOutputStopped,
                      coordinator.completeRetirement(ticket, lifecycle: lifecycle) else {
                    #if DEBUG
                    PlaybackDiagnosticTracker.shared.append("context_retire_failed_or_unconfirmed")
                    #endif
                    return
                }
            } else if context.teardown == ticket {
                guard let invocation = registry.claimOutputBackendCleanup(ticket, owner: owner) else { return }
                guard coordinator.completeTeardown(ticket, backend: invocation.backend.identity,
                    contextNonce: invocation.contextNonce) != nil else { return }
            } else { return }
        }
    }

    func performOwnedInterruptionCleanup(owner: OutputTransitionOwnerTicket, task: ControlTaskTicket) async {
        await retireRetainedBackend(owner: owner)
        // 原SDK退场、pipeline relay join及work终态全部完成后才可形成proof。
        guard registry.outputCleanupOwnerTask(owner) == task else { return }
        _ = registry.settleOutputInterruptionDrain(owner: owner)
        // body返回，record仍持有Task；ended/explicit-resume或stop从外部准确join。
    }

    private func continueResetRecovery(identity: PlaybackRunIdentity) async {
        guard let original = registry.outputResourceContextSnapshot(), let root = original.pendingReset,
              original.disposition != .releaseAfterTeardown, !original.poisoned else { return }
        if original.systemRecoveryBinding == nil {
            // 新reset必须封口当前cycle；此前ended(false)留下的retained owner不是本次排空证明。
            if let owner = original.owner {
                guard await registry.finishAudioEventRecoveryDisposition(owner: owner) else { return }
            }
            guard isCurrent(identity), let current = registry.outputResourceContextSnapshot(),
                  current.contextNonce == original.contextNonce, current.pendingReset == root,
                  let owner = try? registry.beginOutputTransition(contextNonce: current.contextNonce,
                reason: .recovery, anchorInstant: registry.clock.nowNanoseconds, teardown: true) else { return }
            clearPresentation()
            guard registry.startOwnedInterruptionCleanup(owner: owner, receiver: self) else { return }
        }
        // 此runner仅join pipeline；audio receiver可以等待它，不能等待terminal release runner。
        guard let cleanup = registry.outputResourceContextSnapshot()?.owner, cleanup.reason == .recovery else { return }
        guard await registry.finishAudioEventRecoveryDisposition(owner: cleanup) else { return }
        guard isCurrent(identity), let context = registry.outputResourceContextSnapshot(),
              context.owner == cleanup, context.pendingReset == root,
              context.phase == .pendingSuccessorLease else { return }
        let next: ControlTaskTicket?
        if context.systemRecoveryBinding == nil {
            let isHLS = context.desiredBackendKind == .hlsAVPlayer
            let suffix = recoveryCoordinator.resetRecovery.recordReset(at: registry.clock.nowNanoseconds, isHLS: isHLS)
            next = try? registry.beginRetainedOutputResetConfiguration(owner: cleanup,
                mandatorySuffix: suffix)
        } else {
            // 配置可在began期间完成，但真实activation必须重新经过Cell proof/epoch gate。
            next = try? registry.beginOutputResetConfigurationActivation(contextNonce: context.contextNonce)
        }
        if let next { _ = audioSessionOwner.invoke(next, receiver: audioSessionOwner) }
    }

    var currentStateForTesting: PlaybackState { registry.playbackStateSnapshot() }
    var audioSessionInterruptedForTesting: Bool { interruptionActive }
    var readinessCycleForTesting: UInt64 { controllerState.readinessCycle }

    func receiveAudioSessionEvent(
        _ key: PlaybackAudioSessionEventKey,
        lease: PlaybackAudioSessionLease,
        identity: PlaybackRunIdentity,
        drain: ControlTaskTicket
    ) async {
        guard isCurrent(identity),
              let request = controllerState.request,
              let envelope = registry.consumeAudioSessionEvent(key, run: identity, lease: lease, drain: drain)
        else { return }
        let event = envelope.event
        switch event {
        case .interruptionBegan:
            discardObsoleteResumeRequest()
            guard !interruptionActive else { return }
            interruptionActive = true
            systemPauseRequired = true
            advanceReadinessCycle()
            // framework安全事件一经当前relay确认，旧画面必须在任何cleanup join/await前失权。
            clearPresentation()
            if !controllerState.userPaused {
                publish(resumeVetoRequired ? .paused(request) : .recovering(request))
            }
            if registry.outputResourceContextSnapshot()?.systemRecoveryBinding != nil {
                // reset安全配置可以继续；新began只使原activation失效，不能取消整个配置cycle。
                await continueResetRecovery(identity: identity)
                return
            }
            if let previous = registry.outputResourceContextSnapshot(), previous.owner?.reason == .recovery {
                guard let owner = previous.owner,
                      await registry.finishAudioEventRecoveryDisposition(owner: owner) else { return }
            }
            if isCurrent(identity), let context = registry.outputResourceContextSnapshot(),
               context.owner == nil || context.owner?.reason == .recovery,
               let owner = try? OutputCleanupCoordinator(registry: registry).begin(
                contextNonce: context.contextNonce, reason: .recovery,
                at: registry.clock.nowNanoseconds, teardown: true) {
                clearPresentation()
                _ = registry.startOwnedInterruptionCleanup(owner: owner, receiver: self)
            }
        case .mediaServicesWereReset:
            discardObsoleteResumeRequest()
            interruptionActive = registry.executor.safetyIngress.snapshot.interruptionState == .began
            systemPauseRequired = true
            resumeVetoRequired = true
            advanceReadinessCycle()
            clearPresentation()
            if !controllerState.userPaused {
                publish(resumeVetoRequired ? .paused(request) : .recovering(request))
            }
            await continueResetRecovery(identity: identity)
        case let .interruptionEnded(shouldResume):
            interruptionActive = false
            discardObsoleteResumeRequest()
            let requiresUserResume = registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired
            resumeVetoRequired = !shouldResume || requiresUserResume
            systemPauseRequired = true
            if !controllerState.userPaused { publish(resumeVetoRequired ? .paused(request) : .recovering(request)) }
            if registry.outputResourceContextSnapshot()?.pendingReset != nil {
                await continueResetRecovery(identity: identity)
                return
            }
            guard let run = admittedRun, let context = registry.outputResourceContextSnapshot(),
                  let owner = context.owner, owner.reason == .recovery else { return }
            // 这里只join另一条cleanup任务；它仅join pipeline，不会等待本audio receiver。
            guard await registry.finishAudioEventRecoveryDisposition(owner: owner) else { return }
            guard isCurrent(run), registry.outputResourceContextSnapshot()?.owner == owner else { return }
            guard shouldResume, !controllerState.userPaused,
                  let lease = registry.audioSessionLease(session: context.sessionIdentity) else { return }
            _ = try? registry.finishRetainedOutputCleanup(owner: owner)
            let automaticEpoch = AudioSessionLifecycleEpoch(registry.executor.safetyIngress.snapshot)
            if audioSessionOwner.requestAutomaticResume(for: lease) {
                resumeRequestInFlight = automaticEpoch
            }
        case .explicitResumeSucceeded, .resetConfigurationSucceeded:
            if let receipt = envelope.reactivationReceipt {
                clearResumeRequest(matching: .init(interruption: receipt.interruptionEpoch,
                    mediaServices: receipt.mediaServicesEpoch))
            }
            guard systemPauseRequired, !interruptionActive,
                  !registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired,
                  let run = admittedRun, let context = registry.outputResourceContextSnapshot() else { return }
            resumeVetoRequired = false
            systemPauseRequired = false
            guard !controllerState.userPaused else { return }
            publish(.preparing(request))
            if case .pending(let pending) = registry.outputRouteObservationSnapshot(), let sampler = pending.sampler {
                _ = audioSessionOwner.sample(sampler, receiver: routeService ?? defaultReceiver)
            }
            await prepareSuccessor(request: request, runIdentity: run, contextNonce: context.contextNonce,
                owner: context.owner, fromEventRelay: true,
                resetActivationNonce: event == .resetConfigurationSucceeded ? envelope.reactivationReceipt?.activationNonce : nil)
        case .recoveryFailed(let stage):
            guard let original = registry.outputResourceContextSnapshot() else { return }
            // recovery runner只join pipeline；先等它归还原SDK责任，不能改其owner。
            // 已有release runner则由它join本receiver，绝不反向等待形成环。
            if let owner = original.owner {
                guard owner.reason == .recovery else { return }
                guard await registry.finishAudioEventRecoveryDisposition(owner: owner) else { return }
            }
            guard isCurrent(identity), let context = registry.outputResourceContextSnapshot(),
                  context.contextNonce == original.contextNonce, context.owner == original.owner else { return }
            terminalMetricsProvider = registry.terminalMetricsProjection(backendIdentity: original.candidateBackendIdentity)
            beginOwnedBackendTerminal(context: context, terminalState: .failed(Self.recoveryFailure(for: stage)))
        }
    }

    private func receivePipelineEvent(_ event: PlaybackPipelineEvent, identity: PlaybackRunIdentity,
        backendIdentity: PlaybackBackendIdentity) async {
        #if DEBUG
        PlaybackDiagnosticTracker.shared.set("pipeline_event_received")
        #endif
        guard isCurrent(identity) else {
            #if DEBUG
            PlaybackDiagnosticTracker.shared.set("pipeline_event_not_current_identity")
            #endif
            return
        }
        guard let context = registry.outputResourceContextSnapshot() else {
            #if DEBUG
            PlaybackDiagnosticTracker.shared.set("pipeline_event_no_context")
            #endif
            return
        }
        guard context.phase == .installed else {
            #if DEBUG
            PlaybackDiagnosticTracker.shared.set("pipeline_event_phase_\(context.phase)")
            #endif
            return
        }
        guard context.candidateBackendIdentity == backendIdentity else {
            #if DEBUG
            PlaybackDiagnosticTracker.shared.set("pipeline_event_backend_mismatch")
            #endif
            return
        }
        let mayReceive: Bool
        if case let .backendFailed(_, scope, _) = event {
            // prepareNonce 只在已核对的原 run/backend/Registry 域中识别完整冻结票。
            guard let ticket = context.prepareTicket, ticket.backendIdentity == backendIdentity,
                  scope.matches(ticket) else { return }
            // 普通 pause 保留同一媒体图；等待 suspend 时到达的唯一首错仍须终止该图。
            mayReceive = context.owner == nil || context.owner?.reason == .pause
        } else {
            mayReceive = context.owner == nil
        }
        if case let .backendStopped(scope) = event {
            guard let ticket = context.prepareTicket, ticket.backendIdentity == backendIdentity,
                  scope.matches(ticket) else { return }
        }
        guard mayReceive else {
            #if DEBUG
            PlaybackDiagnosticTracker.shared.set("pipeline_event_has_owner")
            #endif
            return
        }
        #if DEBUG
        PlaybackDiagnosticTracker.shared.set("pipeline_event_dispatched")
        #endif
        switch event {
        case let .mediaInformation(information, generation: eventGeneration?):
            guard finishedPresentationSession != backendIdentity.sessionIdentity else { return }
            guard mediaGeneration.map({ eventGeneration >= $0 }) ?? true else { return }
            mediaInformationLifecycle = nil
            if mediaGeneration != eventGeneration {
                mediaGeneration = eventGeneration
                if currentMediaInformation != nil, information != nil {
                    publishMediaInformation(nil)
                }
            }
            guard currentMediaInformation != information else { break }
            publishMediaInformation(information)
        case let .mediaInformation(information, generation: nil):
            guard finishedPresentationSession != backendIdentity.sessionIdentity else { return }
            mediaInformationLifecycle = nil
            guard currentMediaInformation != information else { break }
            publishMediaInformation(information)
        case let .ready(eventCycle):
            let readinessResult = registry.completeSampleBufferReadiness(backendIdentity)
            guard let request = controllerState.request,
                  !controllerState.userPaused,
                  !systemPauseRequired,
                  eventCycle == controllerState.readinessCycle,
                  readinessResult else { return }
            recoveryCoordinator.resetRecovery.resetFinished()
            publish(.playing(request))
        case let .phase(phase, eventCycle):
            guard let request = controllerState.request,
                  !controllerState.userPaused,
                  !systemPauseRequired,
                  !resumeVetoRequired,
                  eventCycle == controllerState.readinessCycle else { return }
            switch phase {
            case .buffering:
                publish(.buffering(request))
            case .recovering:
                publish(.recovering(request))
            }
        case .stopped, .backendStopped:
            beginOwnedBackendTerminal(context: context, terminalState: .stopped)
        case let .failed(error):
            terminalMetricsProvider = registry.terminalMetricsProjection(backendIdentity: backendIdentity)
            let resolvedError = Self.resolvePipelineFailure(error, url: controllerState.request?.streamURL)
            beginOwnedBackendTerminal(context: context, terminalState: .failed(Self.failure(for: resolvedError)))
        case let .backendFailed(diagnostic, _, metadataOwner):
            // 同步映射期间显式保留原预费；终态只留映射后的有界字符串，不保存 raw snapshot。
            withExtendedLifetime(metadataOwner) {
                terminalMetricsProvider = registry.terminalMetricsProjection(backendIdentity: backendIdentity)
                let error = PlaybackCoreError.capture(diagnostic, stage: "hls.mediaGraph.runtime")
                beginOwnedBackendTerminal(context: context, terminalState: .failed(Self.failure(for: error)))
            }
        }
    }

    private func beginOwnedBackendTerminal(context: OutputResourceContext, terminalState: PlaybackState) {
        guard let owner = try? registry.beginOutputTransition(contextNonce: context.contextNonce,
            reason: .terminal, anchorInstant: registry.clock.nowNanoseconds, teardown: true) else { return }
        finishPresentation(for: context.sessionIdentity, requiring: owner)
        _ = registry.cancelPlaybackRequest(context.sessionIdentity)
        invalidateSession()
        controllerState.request = nil
        controllerState.userPaused = false
        controllerState.activeRoutePorts = nil
        clearMediaInformation()
        _ = registry.startOwnedTerminalCleanup(owner: owner, receiver: self, terminalState: terminalState)
    }

    func performOwnedTerminalCleanup(owner: OutputTransitionOwnerTicket,
        task: ControlTaskTicket, terminalState: PlaybackState) async {
        if let context = registry.outputResourceContextSnapshot(), context.owner == owner {
            // automatic fail-closed也必须先交付nil/EOF，之后才允许任何await或backend teardown。
            finishPresentation(for: context.sessionIdentity, requiring: owner)
        }
        let automaticFailure = registry.outputResourceContextSnapshot()?.poisoned == true
        if let context = registry.outputResourceContextSnapshot(), context.owner == owner,
           admittedRun?.sessionID == context.sessionIdentity.sessionID {
            _ = registry.cancelPlaybackRequest(context.sessionIdentity)
            invalidateSession()
            controllerState.request = nil
            controllerState.userPaused = false
            controllerState.activeRoutePorts = nil
            clearMediaInformation()
        }
        await teardownCurrentSession(reason: .terminal, exactOwner: owner)
        guard registry.finishOwnedCleanupResources(task, owner: owner),
              registry.playbackRequestAdmissionSnapshot() == nil, admittedRun == nil else { return }
        if !automaticFailure {
            if case .failed = registry.playbackStateSnapshot() { return }
            publish(terminalState)
        }
    }

    private func invalidateSession() {
        interruptionActive = false
        systemPauseRequired = false
        resumeVetoRequired = false
        resumeRequestInFlight = nil
        if let context = registry.outputResourceContextSnapshot() {
            registry.deactivateOutputEventRelays(session: context.sessionIdentity)
        }
    }

    private func isCurrent(_ identity: PlaybackRunIdentity) -> Bool {
        guard admittedRun == identity,
              case .coldStart(let admission) = registry.playbackRequestAdmissionSnapshot() else { return false }
        return admission.identity.sessionIdentity == PlaybackSessionIdentity(
            sessionID: identity.sessionID, requestID: identity.requestID)
    }

    private func ownsUserControl(_ run: PlaybackRunIdentity, revision: UInt64) -> Bool {
        !Task.isCancelled && userControlRevision == revision && isCurrent(run)
    }

    private func advanceReadinessCycle() {
        if controllerState.readinessCycle < UInt64.max {
            controllerState.readinessCycle += 1
        }
    }

    private func publish(_ newState: PlaybackState) {
        registry.publishState(newState)
    }

    private func publishInstalledPresentation() throws -> Bool {
        switch try registry.commitInstalledPresentation(to: presentationRelay) {
        case .committed:
            return true
        case .supersededBySafety:
            return false
        }
    }

    private func clearPresentation() {
        clearMediaInformation()
        do {
            try presentationRelay.replace(with: nil)
        } catch PlaybackPresentationRelayError.identitySpaceExhausted {
            registry.failPresentationControl()
        } catch {}
    }

    private func finishPresentation(
        for session: PlaybackSessionIdentity,
        requiring owner: OutputTransitionOwnerTicket? = nil
    ) {
        guard finishedPresentationSession != session else { return }
        if let owner {
            guard let context = registry.outputResourceContextSnapshot(),
                  context.sessionIdentity == session,
                  context.owner == owner else { return }
        }
        finishedPresentationSession = session
        presentationRelay.finish()
    }

    private func publishMediaInformation(_ information: PlaybackMediaInformation?) {
        currentMediaInformation = information
        registry.publishMediaInformation(information)
    }

    func updateProbedSourceMediaInformation(_ information: PlaybackMediaInformation,
        source: ResolvedPlaybackSource, invocation: ControlTaskRegistry.BackendPrepareInvocation) {
        let lifecycle = invocation.outputLifecycleEpoch
        guard information.isSourceProbe, let run = admittedRun, isCurrent(run),
              finishedPresentationSession != lifecycle.backendIdentity.sessionIdentity,
              invocation.revalidateProbedSource(source) else { return }
        // A delayed probe notification can never replace selected/output facts.
        if mediaInformationLifecycle == lifecycle, currentMediaInformation?.isSourceProbe == false { return }
        if mediaInformationLifecycle != lifecycle { clearMediaInformation() }
        mediaInformationLifecycle = lifecycle
        publishMediaInformation(information)
    }

    /// No await: the notifying Registry runner may itself be awaited by play or
    /// pause. Revalidate its exact scope without joining or changing ownership.
    func refreshPreparedMediaInformation(for lifecycle: OutputLifecycleEpoch) {
        guard let run = admittedRun, isCurrent(run),
              finishedPresentationSession != lifecycle.backendIdentity.sessionIdentity,
              let snapshot = registry.preparedHLSMediaInformation(for: lifecycle) else { return }
        if mediaInformationLifecycle != lifecycle { clearMediaInformation() }
        guard mediaInformationLifecycle != lifecycle || currentMediaInformation != snapshot.information else { return }
        mediaInformationLifecycle = lifecycle
        publishMediaInformation(snapshot.information)
    }

    func updateNativeMediaInformation(for lifecycle: OutputLifecycleEpoch, activation: ActivationEpoch?, invalidated: Bool) {
        // Recheck after the notifier's actor hop. A queued old activation cannot
        // republish or clear a successor's current metadata.
        guard registry.nativeMetadataScopeIsCurrent(lifecycle: lifecycle, activation: activation, invalidated: invalidated) else { return }
        if invalidated { invalidatePreparedMediaInformation(for: lifecycle) }
        else { refreshPreparedMediaInformation(for: lifecycle) }
    }

    func invalidatePreparedMediaInformation(for lifecycle: OutputLifecycleEpoch) {
        guard mediaInformationLifecycle == lifecycle,
              let run = admittedRun, isCurrent(run),
              registry.outputResourceContextSnapshot()?.candidateBackendIdentity == lifecycle.backendIdentity else { return }
        clearMediaInformation()
    }

    private func clearMediaInformation() {
        guard currentMediaInformation != nil || mediaGeneration != nil || mediaInformationLifecycle != nil else { return }
        mediaGeneration = nil
        mediaInformationLifecycle = nil
        publishMediaInformation(nil)
    }

    static func failure(for error: PlaybackCoreError) -> PlaybackFailure {
        let mapped = switch error {
        case .unsupportedProtocol(let scheme):
            detailedFailure(code: "protocol.unsupported", message: "不支持此播放协议，请使用 HTTP 或 HTTPS 地址。",
                detail: ErrorDiagnosticSnapshot(typeName: "播放协议", message: scheme).summary)
        case .demuxOpen(let status):
            demuxFailure(status: status, opening: true)
        case .demuxRead(let status):
            demuxFailure(status: status, opening: false)
        case let .ffmpegFailure(kind, stage, status):
            ffmpegFailure(kind: kind, stage: stage, status: status)
        case .networkTimeout:
            PlaybackFailure(code: "network.timeout", userMessage: "连接频道超时，请检查网络后重试。")
        case .localNetworkPermissionDenied(let diagnostic):
            localNetworkPermissionFailure(diagnostic: diagnostic)
        case .unsupportedVideoCodec:
            PlaybackFailure(code: "video.codec", userMessage: "不支持此频道的视频编码，请尝试其他频道。")
        case .unsupportedAudioCodec:
            PlaybackFailure(code: "audio.codec", userMessage: "不支持此频道的音频编码，请尝试其他频道。")
        case .videoFormatDescription(let status):
            detailedFailure(code: "video.format", message: "无法解析视频格式，请尝试其他频道。",
                detail: "系统返回码 \(status)", diagnosticCode: "video.format.status.\(status)")
        case .hardwareDecoderUnavailable:
            PlaybackFailure(code: "video.hardware", userMessage: "硬件视频解码器不可用，请稍后重试。")
        case .videoDecoderTransitionTimeout:
            PlaybackFailure(
                code: "video.decoder-timeout",
                userMessage: "视频解码器响应超时，请稍后重试。",
                diagnosticCode: "video.decoder-transition.timeout"
            )
        case let .videoDecode(status):
            videoDataFailure(status: status)
        case .videoDecoderFailure(let cause):
            videoDecoderFailure(for: cause)
        case let .videoSampleBuffer(reason):
            detailedFailure(
                code: "video.sample-buffer",
                message: "视频画面处理出现异常，请稍后重试。",
                detail: ErrorDiagnosticSnapshot(typeName: "videoSampleBuffer", message: reason).summary,
                diagnosticCode: "video.sample-buffer.reason.\(safeRendererReason(reason))"
            )
        case let .videoRendererFailed(reason):
            detailedFailure(
                code: "video.renderer",
                message: "视频输出出现异常，请稍后重试。",
                detail: ErrorDiagnosticSnapshot(typeName: "videoRendererFailed", message: reason).summary,
                diagnosticCode: "video.renderer.reason.\(safeRendererReason(reason))"
            )
        case .audioFormatDescription(let status):
            detailedFailure(code: "audio.format", message: "无法解析音频格式，请尝试其他频道。",
                detail: "系统返回码 \(status)", diagnosticCode: "audio.format.status.\(status)")
        case let .audioFallbackDecode(status):
            detailedFailure(
                code: "audio.decode",
                message: "音频解码失败，请尝试其他频道。",
                detail: "返回码 \(status)",
                diagnosticCode: "audio.decode.status.\(status)"
            )
        case let .audioRendererFailed(reason):
            detailedFailure(
                code: "audio.renderer",
                message: "音频输出失败，请检查播放设备后重试。",
                detail: ErrorDiagnosticSnapshot(typeName: "audioRendererFailed", message: reason).summary,
                diagnosticCode: "audio.renderer.reason.\(safeRendererReason(reason))"
            )
        case .renderTextureMapping:
            PlaybackFailure(code: "video.texture", userMessage: "视频纹理处理失败，请稍后重试。")
        case .metalCommand(let reason):
            detailedFailure(code: "metal.command", message: "视频渲染失败，请稍后重试。",
                detail: ErrorDiagnosticSnapshot(typeName: "metalCommand", message: reason).summary,
                diagnosticCode: "metal.command.reason.\(safeRendererReason(reason))")
        case .cancelled:
            PlaybackFailure(code: "playback.cancelled", userMessage: "播放已取消，请重新选择频道。")
        case .controlEventCapacityExceeded:
            PlaybackFailure(code: "playback.control-capacity", userMessage: "播放状态切换过于频繁，播放已安全停止，请重新选择频道。")
        case .outputActivationRejected:
            PlaybackFailure(code: "playback.activation-rejected", userMessage: "音频输出占用已失效，请重新选择频道。")
        case .backendPublicationReplacementRejected:
            PlaybackFailure(code: "playback.publication-replacement", userMessage: "播放器画面通道状态已变化，请重新选择频道。")
        case .presented(let failure):
            failure
        case let .unexpected(stage, diagnostic):
            detailedFailure(
                code: "playback.\(stage)",
                message: unexpectedFailureMessage(stage: stage, diagnostic: diagnostic),
                detail: diagnostic.summary,
                diagnosticCode: "playback.\(stage).\(diagnostic.typeName)"
            )
        }
        return PlaybackFailure(
            code: mapped.code,
            userMessage: mapped.userMessage,
            diagnosticCode: mapped.diagnosticCode,
            retryDisposition: error.retryDisposition
        )
    }

    private static func localNetworkPermissionFailure(diagnostic: ErrorDiagnosticSnapshot?) -> PlaybackFailure {
        #if os(macOS)
        let message = "本地网络访问被系统拒绝，请在“系统设置 > 隐私与安全性 > 本地网络”中允许 VPlayer 访问本地网络后重试。"
        #else
        let message = "本地网络访问被系统拒绝，请在“设置”中允许 VPlayer 访问本地网络后重试。"
        #endif
        if let diagnostic {
            return detailedFailure(
                code: "network.localPermissionDenied",
                message: message,
                detail: diagnostic.summary,
                diagnosticCode: "network.localPermissionDenied"
            )
        }
        return PlaybackFailure(
            code: "network.localPermissionDenied",
            userMessage: message,
            diagnosticCode: "network.localPermissionDenied"
        )
    }

    static func resolvePipelineFailure(_ error: PlaybackCoreError, url: URL?) -> PlaybackCoreError {
        guard let url, NetworkFailureMapper.requiresLocalNetworkPermission(for: url) else {
            return error
        }
        switch error {
        case .demuxOpen(let status), .ffmpegFailure(.open, _, let status):
            if status == -Int32(EPERM) || status == -Int32(EACCES) {
                return .localNetworkPermissionDenied(
                    ErrorDiagnosticSnapshot(NSError(domain: NSPOSIXErrorDomain, code: Int(-status)))
                )
            }
            return error
        default:
            return error
        }
    }

    private static func videoDecoderFailure(for cause: VideoDecoderFailure) -> PlaybackFailure {
            let code: String
            let message: String
            switch cause {
            case .sessionCreate:
                code = "video.decoder.session-create"; message = "无法启动视频解码器，请重试。"
            case .badData:
                code = "video.decoder.bad-data"; message = "频道视频数据异常，无法解码，请尝试其他频道。"
            case .malfunction:
                code = "video.decoder.malfunction"; message = "视频解码器意外中断，请重试。"
            case .softwareDecoder:
                code = "video.hardware"; message = "当前设备硬件视频解码器暂不可用，请稍后重试。"
            case .backpressureTimeout:
                code = "video.decoder.backpressure"; message = "视频解码处理超时，请重试。"
            case .unexpected:
                code = "video.decoder.unexpected"; message = "视频解码器发生异常，请重试。"
            }
            let diagnostic: ErrorDiagnosticSnapshot
            if case .unexpected(let original) = cause { diagnostic = original }
            else { diagnostic = .init(cause) }
            return .init(code: code, userMessage: "\(message)\(PlaybackFailure.diagnosticSeparator)\(diagnostic.summary)",
                diagnosticCode: code, retryDisposition: PlaybackCoreError.videoDecoderFailure(cause).retryDisposition)
    }

    private static func detailedFailure(code: String, message: String, detail: String,
                                        diagnosticCode: String? = nil) -> PlaybackFailure {
        .init(code: code, userMessage: "\(message)\(PlaybackFailure.diagnosticSeparator)\(detail)", diagnosticCode: diagnosticCode ?? code)
    }

    private static func unexpectedFailureMessage(stage: String, diagnostic: ErrorDiagnosticSnapshot) -> String {
        let stagePrefix = "\(failureStageName(stage))失败"
        let summary = diagnostic.summary

        if diagnostic.typeName == "VPlayerPlayback.HLSSourceError" {
            if let reason = humanReadableHLSSourceReason(summary: summary) {
                return "\(stagePrefix)：\(reason)"
            }
        }
        if diagnostic.typeName == "VPlayerPlayback.HLSSelectedServiceRequired" {
            return "\(stagePrefix)：该多码率频道需要指定具体清晰度或音轨才能转码播放，请尝试其他频道。"
        }
        if diagnostic.typeName == "VPlayerPlayback.AVPlayerItemCoordinatorFailure" {
            if let reason = humanReadableCoordinatorReason(summary: summary) {
                return "\(stagePrefix)：\(reason)"
            }
        }
        if let reason = humanReadableSystemDiagnosticReason(summary: summary) {
            return "\(stagePrefix)：\(reason)"
        }
        return "\(stagePrefix)，请重试。"
    }

    private static func humanReadableHLSSourceReason(summary: String) -> String? {
        if summary.contains("byteLimit") {
            return "直播流列表或单个分片体积过大（超出安全上限），请更换线路或联系源提供方。"
        }
        if summary.contains("graphLimit") {
            return "直播流包含的分片或子列表数量过多（超出安全上限），请更换线路或联系源提供方。"
        }
        if summary.contains("incompleteEvidence") {
            return "直播源返回的数据不完整或传输中途断开，无法确认播放格式，请重试或更换线路。"
        }
        if summary.contains("malformedManifest") {
            return "直播源返回的 M3U8 列表格式无效，无法解析，请检查频道地址或更换线路。"
        }
        if summary.contains("unsupportedMedia") {
            if summary.contains("reason=http-encoding") {
                return "直播源使用了暂不支持的 HTTP 压缩或传输方式，请尝试其他频道。"
            }
            if summary.contains("reason=manifest-features") || summary.contains("reason=encrypted-range")
                || summary.contains("reason=key-length") || summary.contains("reason=aes-") {
                return "该频道使用了暂不支持的 HLS 扩展特性或加密方式，请尝试其他频道。"
            }
            if summary.contains("reason=no-tracks") {
                return "直播流中未检测到可播放的视频或音频轨道，请尝试其他频道。"
            }
            return "当前频道的音视频编码或封装格式暂不支持，请尝试其他频道。"
        }
        if let status = extractHTTPStatusCode(from: summary) {
            switch status {
            case 401, 403:
                return "直播源拒绝访问（HTTP \(status)），链接可能已过期或需要鉴权，请刷新播放列表后重试。"
            case 404, 410:
                return "找不到该频道的直播流（HTTP \(status)），频道可能已下线或地址已失效。"
            case 429:
                return "直播源请求过于频繁（HTTP 429），请稍后再试。"
            case 500...599:
                return "直播源服务器暂时故障（HTTP \(status)），请稍后重试。"
            default:
                return "直播源服务器返回异常状态（HTTP \(status)），请稍后重试。"
            }
        }
        if summary.contains("unauthorized") {
            return "直播源身份验证未通过，请刷新播放列表或检查源配置后重试。"
        }
        if summary.contains("deadline") {
            return "连接直播源或读取流信息超时，请检查当前网络后重试。"
        }
        if summary.contains("localNetworkPermissionDenied") {
            #if os(macOS)
            return "本地网络访问被系统拒绝，请在“系统设置 > 隐私与安全性 > 本地网络”中允许 VPlayer 访问本地网络后重试。"
            #else
            return "本地网络访问被系统拒绝，请在“设置”中允许 VPlayer 访问本地网络后重试。"
            #endif
        }
        if summary.contains("network") {
            return "无法连接到直播源服务器，请检查网络连接后重试。"
        }
        if summary.contains("redirectLimit") {
            return "直播源跳转次数过多，无法到达实际流地址，请检查频道地址。"
        }
        if summary.contains("invalidURL") {
            return "频道直播地址格式无效，请检查播放列表配置。"
        }
        if summary.contains("invalidHeader") {
            return "频道附加的 HTTP 请求头格式无效，请检查播放列表配置。"
        }
        if summary.contains("capacity") {
            return "直播流信息超出播放器安全内存限制，请尝试其他频道。"
        }
        if summary.contains("sourceGenerationChanged") || summary.contains("staleResolution")
            || summary.contains("retired") || summary.contains("unboundOwner") {
            return "频道源状态已更新，请重新尝试播放。"
        }
        return nil
    }

    private static func humanReadableCoordinatorReason(summary: String) -> String? {
        if summary.contains("readyTimeout") || summary.contains("loadedTimeout")
            || summary.contains("prerollTimeout") || summary.contains("pausedTimeout") {
            return "系统播放器加载或缓冲等待超时，请重试。"
        }
        if summary.contains("itemFailed") {
            return "系统播放器无法播放当前直播流，请重试或尝试其他频道。"
        }
        if summary.contains("prerollFailed") {
            return "播放器预缓冲未能就绪，请重试。"
        }
        if summary.contains("insufficientCoverage") || summary.contains("loadedRangeMismatch")
            || summary.contains("seekMismatch") || summary.contains("invalidTimeline") {
            return "直播流缓冲范围或时间轴异常，请重试。"
        }
        if summary.contains("systemAudioConnectionNotConfirmed") || summary.contains("directPauseNotConfirmed") {
            return "音频输出设备未及时响应，请检查音频输出后重试。"
        }
        if summary.contains("staleIdentity") || summary.contains("selectionChanged") || summary.contains("operationInFlight") {
            return "播放状态已切换，请重试。"
        }
        if summary.contains("capacityExceeded") || summary.contains("identitySpaceExhausted") {
            return "播放器内部状态超出容量上限，请重新选择频道。"
        }
        if summary.contains("noCurrentItem") {
            return "当前播放项目已失效，请重新选择频道。"
        }
        return nil
    }

    private static func humanReadableSystemDiagnosticReason(summary: String) -> String? {
        if summary.contains("NSURLErrorDomain(-1001)") {
            return "连接直播源超时，请稍后重试。"
        }
        if summary.contains("NSURLErrorDomain(-1003)") {
            return "找不到直播源服务器域名，请检查网络或 DNS 设置。"
        }
        if summary.contains("NSURLErrorDomain(-1004)") {
            return "无法连接到直播源服务器，服务器可能未启动或拒绝连接。"
        }
        if summary.contains("NSURLErrorDomain(-1005)") {
            return "与直播源的网络连接中途断开，请重试。"
        }
        if summary.contains("NSURLErrorDomain(-1009)") {
            return "当前设备未连接到网络，请检查网络设置。"
        }
        if summary.contains("NSURLErrorDomain(-1200)") || summary.contains("NSURLErrorDomain(-1201)")
            || summary.contains("NSURLErrorDomain(-1202)") || summary.contains("NSURLErrorDomain(-1203)")
            || summary.contains("NSURLErrorDomain(-1204)") || summary.contains("NSURLErrorDomain(-1206)") {
            return "直播源 HTTPS 安全证书校验失败，无法建立安全连接。"
        }
        if summary.contains("AVFoundationErrorDomain(-11819)") {
            return "系统媒体服务已重置，请重试。"
        }
        if summary.contains("AVFoundationErrorDomain(-11828)") {
            return "系统播放器无法打开该媒体格式，请尝试其他频道。"
        }
        if summary.contains("AVFoundationErrorDomain(-11850)") {
            return "直播源服务器配置不符合播放要求，请更换线路。"
        }
        return nil
    }

    private static func extractHTTPStatusCode(from summary: String) -> Int? {
        guard let marker = summary.range(of: "httpStatus(") else { return nil }
        let remainder = summary[marker.upperBound...]
        guard let close = remainder.firstIndex(of: ")") else { return nil }
        return Int(remainder[..<close])
    }

    private static func demuxFailure(status: Int32, opening: Bool) -> PlaybackFailure {
        switch status {
        case FFmpegDemuxer.doubleStartErrorCode:
            detailedFailure(code: "demux.duplicate-start", message: "频道读取任务重复启动，请重试。", detail: "内部返回码 \(status)")
        case FFmpegDemuxer.malformedEventErrorCode:
            detailedFailure(code: "demux.invalid-event", message: "频道数据解析结果无效，请重试。", detail: "内部返回码 \(status)")
        case FFmpegDemuxer.oversizedValueErrorCode:
            detailedFailure(code: "demux.capacity", message: "频道数据超出读取容量限制，请尝试其他频道。", detail: "内部返回码 \(status)")
        default:
            detailedFailure(code: opening ? "demux.open" : "demux.read",
                message: opening ? "无法打开频道流，请检查地址和网络后重试。" : "读取频道流失败，请检查网络后重试。",
                detail: "FFmpeg 返回码 \(status)", diagnosticCode: "demux.\(opening ? "open" : "read").status.\(status)")
        }
    }

    private static func ffmpegFailure(kind: FFmpegFailureKind, stage: FFmpegFailureStage, status: Int32) -> PlaybackFailure {
        let code: String
        let message: String
        switch kind {
        case .unsupportedVideo, .unsupportedAudio:
            code = kind == .unsupportedVideo ? "video.codec" : "audio.codec"
            let media = kind == .unsupportedVideo ? "视频" : "音频"
            message = "\(stage.displayName)时发现不支持的\(media)编码，请尝试其他频道。"
        case .open, .read, .timeout:
            code = kind == .timeout ? "network.timeout" : "demux.\(kind.rawValue)"
            message = "\(stage.displayName)\(kind == .timeout ? "超时" : "失败")，请重试。"
        }
        return detailedFailure(code: code, message: message, detail: "FFmpeg 返回码 \(status)",
            diagnosticCode: "ffmpeg.\(kind.rawValue).\(stage.rawValue).\(status)")
    }

    private static func videoDataFailure(status: OSStatus) -> PlaybackFailure {
        switch status {
        case AnnexBScanner.invalidDataErrorCode:
            PlaybackFailure(code: "video.decode",
                userMessage: "视频数据格式异常，无法解析码流，请尝试其他频道。",
                diagnosticCode: "video.annex-b.invalid-data")
        case CompressedVideoAssembler.recoveryExhaustedErrorCode:
            PlaybackFailure(code: "video.decode",
                userMessage: "视频数据持续异常或未收到有效关键帧，自动恢复失败，请重试。",
                diagnosticCode: "video.annex-b.recovery-exhausted")
        case SampleBufferBuilder.invalidDataErrorCode, LiveFFmpegParserHandle.malformedFrameErrorCode,
             CompressedVideoAssembler.invalidInputErrorCode, CompressedVideoAssembler.idExhaustedErrorCode:
            detailedFailure(
                code: "video.decode",
                message: "视频数据处理失败，请尝试其他频道。",
                detail: "内部错误码 \(status)",
                diagnosticCode: "video.processing.internal.\(status)"
            )
        default:
            detailedFailure(
                code: "video.decode",
                message: "视频解码失败，请尝试其他频道。",
                detail: "系统返回码 \(status)",
                diagnosticCode: "video.decode.status.\(status)"
            )
        }
    }

    private static func failureStageName(_ stage: String) -> String {
        switch stage {
        case "backend.factory": "播放器创建"
        case "backend.prepare": "播放器准备"
        case "hls.mediaGraph.runtime": "HLS 媒体生成"
        case "backend.reprepare": "播放器重新准备"
        case "backend.activation": "播放器输出激活"
        case "backend.suspend": "播放器输出暂停"
        case "startup.admission": "播放请求建立"
        case "startup.acquisition": "音频会话接管"
        case "startup.successor": "播放器输出切换"
        case "audio.renderer": "音频输出"
        case "audio.renderer.recovery": "音频输出恢复"
        case "audio.renderer.enqueue": "音频帧提交"
        case "video.renderer": "视频输出"
        case "video.sample-buffer": "视频帧处理"
        case "demux.start": "频道读取任务启动"
        case "pipeline.packet": "频道数据包处理"
        case "pipeline.format": "播放格式更新"
        case "video.assembly": "视频码流组装"
        case "video.decode", "video.decode.pending": "视频解码提交"
        case "video.deinterlace.setup": "视频去隔行处理初始化"
        case "video.scan-probe.setup": "视频扫描格式检测初始化"
        case "video.hlsTranscode": "HLS 视频转码"
        case "audio.anchor": "音频时间锚点准备"
        case "audio.pcm-output": "PCM 音频输出回调"
        case "audio.retention", "audio.replay-retention": "音频缓存管理"
        case "audio.renderer.configure": "音频渲染器配置"
        case "audio.renderer.reset", "audio.renderer.reset-pcm": "音频渲染器重置"
        case "audio.renderer.fallback": "音频 PCM 回退"
        case "audio.renderer.drive": "音频帧提交"
        case "audio.renderer.replay-prune", "audio.recovery.replay-prune": "音频重放缓存裁剪"
        case "audio.renderer.retry-replay", "audio.recovery.replay": "音频恢复重放"
        default: "播放处理 [\(stage)]"
        }
    }

    private static func safeRendererReason(_ reason: String) -> String {
        guard !reason.isEmpty, reason.utf8.count <= 128,
              reason.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.value {
                  case 45...46, 48...58, 65...90, 95, 97...122:
                      true
                  default:
                      false
                  }
              }) else { return "unknown" }
        return reason
    }
}
