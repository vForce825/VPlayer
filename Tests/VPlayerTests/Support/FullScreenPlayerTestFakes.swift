// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import VPlayer
@testable import VPlayerPlayback

enum PresentationFixtureKind {
    case sampleBuffer
    case avPlayer
}

@MainActor
protocol FullScreenPlayerTestHelpers: AnyObject {}

@MainActor
extension FullScreenPlayerTestHelpers {
    func identifiedPresentation(
        nonce: UInt64,
        kind: PresentationFixtureKind
    ) -> IdentifiedPlaybackPresentation {
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let backend = PlaybackBackendIdentity(
            sessionIdentity: session,
            backendGeneration: nonce
        )
        let presentation: PlaybackPresentation = switch kind {
        case .sampleBuffer:
            .sampleBuffer(PlaybackPresentationContext())
        case .avPlayer:
            .avPlayer(AVPlayerPresentationContext(player: AVPlayer()))
        }
        return IdentifiedPlaybackPresentation(
            identity: PresentationIdentity(
                sessionIdentity: session,
                backendIdentity: backend,
                outputLifecycleEpoch: OutputLifecycleEpoch(
                    backendIdentity: backend,
                    outputNonce: nonce
                ),
                itemGeneration: nil,
                presentationNonce: nonce
            ),
            presentation: presentation
        )
    }

    func makeSettings() -> PlaybackSettingsStore {
        let suite = "FullScreenPlayerViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return PlaybackSettingsStore(defaults: defaults)
    }

    nonisolated static func finishedPresentationStream() -> AsyncStream<PlaybackPresentationReplacement> {
        AsyncStream { continuation in continuation.finish() }
    }

    nonisolated static func presentationStream(
        context: PlaybackPresentationContext,
        nonce: UInt64
    ) -> AsyncStream<PlaybackPresentationReplacement> {
        let session = PlaybackSessionIdentity(sessionID: nonce, requestID: UUID())
        let backend = PlaybackBackendIdentity(
            sessionIdentity: session,
            backendGeneration: nonce
        )
        return AsyncStream { continuation in
            continuation.yield(.init(
                subscriptionGeneration: nonce,
                revision: 1,
                desired: .init(
                    identity: .init(
                        sessionIdentity: session,
                        backendIdentity: backend,
                        outputLifecycleEpoch: .init(
                            backendIdentity: backend,
                            outputNonce: nonce
                        ),
                        itemGeneration: nil,
                        presentationNonce: nonce
                    ),
                    presentation: .sampleBuffer(context)
                )
            ))
            continuation.finish()
        }
    }

    func makeRequest() -> PlaybackRequest {
        PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "fixture",
            streamURL: URL(string: "https://fixture.invalid/live")
                ?? URL(fileURLWithPath: "/fixture.invalid/live"),
            title: "Fixture"
        )
    }

    func retryableFailure() -> PlaybackFailure {
        PlaybackFailure(
            code: "fixture.retryable",
            userMessage: "播放失败。",
            retryDisposition: .retrySameRequest
        )
    }

    func mediaInformation(width: Int32) -> PlaybackMediaInformation {
        PlaybackMediaInformation(
            width: width,
            height: 1_080,
            scanMode: .progressive,
            sourceFrameRate: MediaRational(num: 25, den: 1),
            outputFrameRate: 25,
            isSmoothMotionEnhanced: false
        )
    }

    func eventually(file: StaticString = #filePath, line: UInt = #line,
                            _ predicate: @escaping () async -> Bool) async throws {
        for _ in 0..<200 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition not reached", file: file, line: line)
    }

    func waitUntil(
        _ predicate: @escaping () async -> Bool
    ) async -> Bool {
        for _ in 0..<100 {
            if await predicate() { return true }
            await Task.yield()
        }
        return false
    }
}

@MainActor
final class ViewModelPresentationMountSpy: PlaybackPresentationMounting {
    enum Event: Equatable {
        case attach(PresentationIdentity)
        case detach(PresentationIdentity)
    }

    private(set) var events: [Event] = []

    func attach(_ presentation: IdentifiedPlaybackPresentation) {
        events.append(.attach(presentation.identity))
    }

    func detach(_ presentation: IdentifiedPlaybackPresentation) {
        events.append(.detach(presentation.identity))
    }
}

final class ViewModelPresentationStreamSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var relays: [PlaybackPresentationRelay]

    init(relays: [PlaybackPresentationRelay]) {
        self.relays = relays
    }

    func next() throws -> AsyncStream<PlaybackPresentationReplacement> {
        let relay = try lock.withLock { () throws -> PlaybackPresentationRelay in
            guard !relays.isEmpty else { throw PlaybackPresentationRelayError.terminal }
            return relays.removeFirst()
        }
        return try relay.presentations()
    }
}

final class ViewModelManualPresentationStream: @unchecked Sendable {
    private let lock = NSLock()
    private let pair = AsyncStream.makeStream(
        of: PlaybackPresentationReplacement.self,
        bufferingPolicy: .unbounded
    )
    private var finished = false

    var stream: AsyncStream<PlaybackPresentationReplacement> { pair.stream }
    var isFinished: Bool { lock.withLock { finished } }

    func yield(
        generation: UInt64,
        revision: UInt64,
        desired: IdentifiedPlaybackPresentation?
    ) {
        _ = pair.continuation.yield(.init(
            subscriptionGeneration: generation,
            revision: revision,
            desired: desired
        ))
    }

    func finish() {
        lock.withLock { finished = true }
        pair.continuation.finish()
    }
}

final class ViewModelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = false
    var value: Bool { lock.withLock { storedValue } }
    func set() { lock.withLock { storedValue = true } }
}

final class ViewModelPresentationProviderSequence: @unchecked Sendable {
    private let lock = NSLock()
    private let context: PlaybackPresentationContext
    private var storedCallCount = 0
    private var firstCallContinuation: CheckedContinuation<Void, Never>?
    private var streamContinuations: [
        AsyncStream<PlaybackPresentationReplacement>.Continuation
    ] = []

    init(context: PlaybackPresentationContext) {
        self.context = context
    }

    var callCount: Int {
        lock.withLock { storedCallCount }
    }

    var firstCallHasWaiter: Bool {
        lock.withLock { firstCallContinuation != nil }
    }

    func next() async -> AsyncStream<PlaybackPresentationReplacement> {
        let call = lock.withLock {
            storedCallCount += 1
            return storedCallCount
        }
        if call == 1 {
            await withCheckedContinuation { continuation in
                lock.withLock { firstCallContinuation = continuation }
            }
        }
        let nonce = UInt64(call)
        let session = PlaybackSessionIdentity(sessionID: nonce, requestID: UUID())
        let backend = PlaybackBackendIdentity(
            sessionIdentity: session,
            backendGeneration: nonce
        )
        let pair = AsyncStream.makeStream(of: PlaybackPresentationReplacement.self)
        lock.withLock { streamContinuations.append(pair.continuation) }
        pair.continuation.yield(.init(
                subscriptionGeneration: nonce,
                revision: 1,
                desired: .init(
                    identity: .init(
                        sessionIdentity: session,
                        backendIdentity: backend,
                        outputLifecycleEpoch: .init(
                            backendIdentity: backend,
                            outputNonce: nonce
                        ),
                        itemGeneration: nil,
                        presentationNonce: nonce
                    ),
                    presentation: .sampleBuffer(context)
                )
            ))
        return pair.stream
    }

    func releaseFirstCall() {
        let continuation = lock.withLock {
            let continuation = firstCallContinuation
            firstCallContinuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

final class ViewModelBlockingGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var isOpen = false

    var hasEntered: Bool {
        condition.withLock { entered }
    }

    func wait() {
        condition.lock()
        entered = true
        condition.broadcast()
        while !isOpen { condition.wait() }
        condition.unlock()
    }

    func open() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }
}

actor ViewModelAsyncGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private(set) var waiterCount = 0
    var hasWaiter: Bool { waiterCount > 0 }

    func wait() async {
        waiterCount += 1
        guard !isOpen else { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

actor PreparingMediaViewModelPlaybackEngine: PlaybackMediaInformationPreparing {
    let media: ViewModelMediaGenerationFeed
    let clearGates: [ViewModelAsyncGate]
    let readyGates: [ViewModelAsyncGate]
    private var continuations: [AsyncStream<PlaybackState>.Continuation] = []
    private var playCount = 0
    private(set) var completedPlays = 0
    init(media: ViewModelMediaGenerationFeed, clearGates: [ViewModelAsyncGate], readyGates: [ViewModelAsyncGate]) {
        self.media = media; self.clearGates = clearGates; self.readyGates = readyGates
    }
    func events() -> AsyncStream<PlaybackState> {
        let pair = AsyncStream.makeStream(of: PlaybackState.self)
        continuations.append(pair.continuation)
        return pair.stream
    }
    func emit(_ state: PlaybackState) { continuations.forEach { $0.yield(state) } }
    func play(_ request: PlaybackRequest) async { await play(request, afterMediaInformationReset: {}) }
    func play(_ request: PlaybackRequest, afterMediaInformationReset: @escaping @Sendable () async -> Void) async {
        let index = playCount; playCount += 1
        await clearGates[index].wait()
        await media.markPlayCompleted()
        emit(.preparing(request))
        // Deliberately cancellation-insensitive to exercise the viewmodel fence.
        await afterMediaInformationReset()
        await readyGates[index].wait()
        completedPlays += 1
    }
    func setPaused(_ paused: Bool) {}
    func stop() {}
}

actor ControlledViewModelPlaybackEngine: PlaybackEngine, PlaybackPresentationControlling {
    private let eventsGate: ViewModelBlockingGate?
    private let stopGate: ViewModelAsyncGate?
    private let suspendedPlayCall: Int?
    private let playGate: ViewModelAsyncGate?
    private let playGates: [Int: ViewModelAsyncGate]
    private let playCompletion: (@Sendable () async -> Void)?
    private let suspendedTuningCall: Int?
    private let tuningGate: ViewModelAsyncGate?
    private let pauseGate: ViewModelAsyncGate?
    private let pauseGates: [Int: ViewModelAsyncGate]
    private let suspendedClaimCall: Int?
    private let claimGate: ViewModelBlockingGate?
    private var eventContinuations: [UUID: AsyncStream<PlaybackState>.Continuation] = [:]
    private(set) var playCount = 0
    private(set) var stopCount = 0
    private(set) var completedTunings: [PlaybackTuning] = []
    private(set) var operations: [String] = []
    private var tuningCallCount = 0
    private var pauseCallCount = 0
    private(set) var completedPauseCancellationStates: [Bool] = []
    private var presentationMountNonce: UInt64
    private var claimCallCount = 0
    private(set) var presentationControlFailureCount = 0

    var subscriberCount: Int { eventContinuations.count }

    init(
        eventsGate: ViewModelBlockingGate? = nil,
        stopGate: ViewModelAsyncGate? = nil,
        suspendedPlayCall: Int? = nil,
        playGate: ViewModelAsyncGate? = nil,
        playGates: [Int: ViewModelAsyncGate] = [:],
        playCompletion: (@Sendable () async -> Void)? = nil,
        suspendedTuningCall: Int? = nil,
        tuningGate: ViewModelAsyncGate? = nil,
        pauseGate: ViewModelAsyncGate? = nil,
        pauseGates: [Int: ViewModelAsyncGate] = [:],
        suspendedClaimCall: Int? = nil,
        claimGate: ViewModelBlockingGate? = nil,
        initialPresentationMountNonce: UInt64 = 0
    ) {
        self.eventsGate = eventsGate
        self.stopGate = stopGate
        self.suspendedPlayCall = suspendedPlayCall
        self.playGate = playGate
        self.playGates = playGates
        self.playCompletion = playCompletion
        self.suspendedTuningCall = suspendedTuningCall
        self.tuningGate = tuningGate
        self.pauseGate = pauseGate
        self.pauseGates = pauseGates
        self.suspendedClaimCall = suspendedClaimCall
        self.claimGate = claimGate
        presentationMountNonce = initialPresentationMountNonce
    }

    func events() -> AsyncStream<PlaybackState> {
        eventsGate?.wait()
        let id = UUID()
        let pair = AsyncStream.makeStream(of: PlaybackState.self)
        eventContinuations[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeEventContinuation(id) }
        }
        return pair.stream
    }

    func play(_ request: PlaybackRequest) async {
        _ = request
        playCount += 1
        let call = playCount
        operations.append("play:\(call):start")
        let gate = playGates[call] ?? (suspendedPlayCall == call ? playGate : nil)
        if let gate { await gate.wait() }
        if let playCompletion { await playCompletion() }
        operations.append("play:\(call):end")
    }

    func setPaused(_ paused: Bool) async {
        pauseCallCount += 1
        let call = pauseCallCount
        operations.append("pause:\(paused):start")
        if let gate = pauseGates[call] ?? pauseGate { await gate.wait() }
        completedPauseCancellationStates.append(Task.isCancelled)
        operations.append("pause:\(paused):end")
    }

    func emit(state: PlaybackState) {
        for continuation in eventContinuations.values { continuation.yield(state) }
    }

    func stop() async {
        stopCount += 1
        operations.append("stop:start")
        if let stopGate { await stopGate.wait() }
        operations.append("stop:end")
    }

    func setTuning(_ tuning: PlaybackTuning) async {
        tuningCallCount += 1
        let call = tuningCallCount
        if suspendedTuningCall == call, let tuningGate { await tuningGate.wait() }
        completedTunings.append(tuning)
    }

    func presentations() throws -> AsyncStream<PlaybackPresentationReplacement> {
        AsyncStream { continuation in continuation.finish() }
    }

    func claimPresentationMountOwnership(
        for replacement: PlaybackPresentationReplacement
    ) -> PlaybackPresentationMountClaimResult {
        claimCallCount += 1
        if suspendedClaimCall == claimCallCount { claimGate?.wait() }
        let (next, overflow) = presentationMountNonce.addingReportingOverflow(1)
        guard !overflow else { return .exhausted }
        presentationMountNonce = next
        return .claimed(.init(
            subscriptionGeneration: replacement.subscriptionGeneration,
            presentationIdentity: replacement.desired?.identity,
            mountNonce: next
        ))
    }

    func failPresentationControl() {
        presentationControlFailureCount += 1
    }

    private func removeEventContinuation(_ id: UUID) {
        eventContinuations[id] = nil
    }

}

actor ViewModelNonCooperativePresentationProvider {
    private var firstCallContinuation: CheckedContinuation<Void, Never>?
    private var streamContinuations: [AsyncStream<PlaybackPresentationReplacement>.Continuation] = []
    private(set) var callCount = 0
    private(set) var activeCalls = 0
    private(set) var peakConcurrentCalls = 0

    func stream() async -> AsyncStream<PlaybackPresentationReplacement> {
        callCount += 1
        activeCalls += 1
        peakConcurrentCalls = max(peakConcurrentCalls, activeCalls)
        let call = callCount
        if call == 1 {
            await withCheckedContinuation { firstCallContinuation = $0 }
        }
        activeCalls -= 1
        let session = PlaybackSessionIdentity(sessionID: UInt64(call), requestID: UUID())
        let backend = PlaybackBackendIdentity(
            sessionIdentity: session,
            backendGeneration: UInt64(call)
        )
        let pair = AsyncStream.makeStream(of: PlaybackPresentationReplacement.self)
        streamContinuations.append(pair.continuation)
        pair.continuation.yield(.init(
            subscriptionGeneration: UInt64(call),
            revision: 1,
            desired: .init(
                identity: .init(
                    sessionIdentity: session,
                    backendIdentity: backend,
                    outputLifecycleEpoch: .init(
                        backendIdentity: backend,
                        outputNonce: UInt64(call)
                    ),
                    itemGeneration: nil,
                    presentationNonce: UInt64(call)
                ),
                presentation: .sampleBuffer(PlaybackPresentationContext())
            )
        ))
        return pair.stream
    }

    func releaseFirstCall() {
        let continuation = firstCallContinuation
        firstCallContinuation = nil
        continuation?.resume()
    }
}

actor ViewModelDelayedSamePresentationProvider {
    private let presentation: IdentifiedPlaybackPresentation
    private var secondCallContinuation: CheckedContinuation<Void, Never>?
    private var streamContinuations: [AsyncStream<PlaybackPresentationReplacement>.Continuation] = []
    private(set) var callCount = 0
    private(set) var secondCallIsBlocked = false

    init(presentation: IdentifiedPlaybackPresentation) {
        self.presentation = presentation
    }

    func next() async -> AsyncStream<PlaybackPresentationReplacement> {
        callCount += 1
        let call = callCount
        if call == 2 {
            secondCallIsBlocked = true
            await withCheckedContinuation { secondCallContinuation = $0 }
            secondCallIsBlocked = false
        }
        let pair = AsyncStream.makeStream(
            of: PlaybackPresentationReplacement.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        streamContinuations.append(pair.continuation)
        pair.continuation.yield(.init(
            subscriptionGeneration: UInt64(call),
            revision: 1,
            desired: presentation
        ))
        return pair.stream
    }

    func releaseSecondCall() {
        let continuation = secondCallContinuation
        secondCallContinuation = nil
        continuation?.resume()
    }

    func finishFirstStream() {
        streamContinuations.first?.finish()
    }
}

actor RegistryMountClaimViewModelEngine: PlaybackEngine, PlaybackPresentationControlling {
    private let registry: ControlTaskRegistry
    private let claimGate: ViewModelBlockingGate?
    private(set) var claimReturnCount = 0
    private(set) var failReturnCount = 0

    init(registry: ControlTaskRegistry, claimGate: ViewModelBlockingGate? = nil) {
        self.registry = registry
        self.claimGate = claimGate
    }

    func events() -> AsyncStream<PlaybackState> {
        AsyncStream { $0.finish() }
    }

    func play(_: PlaybackRequest) async {}
    func setPaused(_: Bool) async {}
    func stop() async {}
    func setTuning(_: PlaybackTuning) async {}

    func presentations() throws -> AsyncStream<PlaybackPresentationReplacement> {
        AsyncStream { continuation in continuation.finish() }
    }

    func claimPresentationMountOwnership(
        for replacement: PlaybackPresentationReplacement
    ) -> PlaybackPresentationMountClaimResult {
        claimGate?.wait()
        // 该兼容夹具不再用于跨capability生产接线；保留给旧测试的显式stale结果。
        claimReturnCount += 1
        _ = replacement
        return .stale
    }

    func failPresentationControl() {
        registry.failPresentationControl()
        failReturnCount += 1
    }
}

final class ViewModelOperationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [String] = []
    var values: [String] { lock.withLock { storedValues } }
    func append(_ value: String) { lock.withLock { storedValues.append(value) } }
}

actor ViewModelMediaInformationFeed {
    private let pair = AsyncStream.makeStream(of: PlaybackMediaInformation?.self)

    func stream() -> AsyncStream<PlaybackMediaInformation?> {
        pair.stream
    }

    func emit(_ information: PlaybackMediaInformation?) {
        pair.continuation.yield(information)
    }
}

actor ViewModelMediaGenerationFeed {
    private let previous: PlaybackMediaInformation
    private var pair: (stream: AsyncStream<PlaybackMediaInformation?>,
                       continuation: AsyncStream<PlaybackMediaInformation?>.Continuation)?
    private var playCompleted = false
    private(set) var subscriptionCount = 0

    init(previous: PlaybackMediaInformation) {
        self.previous = previous
    }

    var hasSubscriber: Bool { pair != nil }

    func stream() -> AsyncStream<PlaybackMediaInformation?> {
        subscriptionCount += 1
        let next = AsyncStream.makeStream(of: PlaybackMediaInformation?.self)
        pair = next
        if playCompleted {
            next.continuation.yield(nil)
        } else {
            next.continuation.yield(previous)
        }
        return next.stream
    }

    func markPlayCompleted() {
        playCompleted = true
        pair?.continuation.yield(nil)
    }

    func prepareNextPlay() {
        playCompleted = false
        pair = nil
    }

    func emit(_ information: PlaybackMediaInformation?) {
        pair?.continuation.yield(information)
    }
}

actor ViewModelNonCooperativeMediaInformationProvider {
    private var continuation: CheckedContinuation<AsyncStream<PlaybackMediaInformation?>, Never>?

    var hasWaiter: Bool { continuation != nil }

    func stream() async -> AsyncStream<PlaybackMediaInformation?> {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func release() {
        let pair = AsyncStream.makeStream(of: PlaybackMediaInformation?.self)
        continuation?.resume(returning: pair.stream)
        continuation = nil
    }
}

actor ViewModelPlaybackEngine: PlaybackEngine, PlaybackPresentationControlling {
    private let log: ViewModelOperationLog
    private var stateContinuation: AsyncStream<PlaybackState>.Continuation?
    private(set) var playCount = 0
    private(set) var stopCount = 0
    private(set) var pauses: [Bool] = []
    private var presentationMountNonce: UInt64 = 0

    init(log: ViewModelOperationLog) {
        self.log = log
    }

    func events() -> AsyncStream<PlaybackState> {
        let pair = AsyncStream.makeStream(of: PlaybackState.self)
        stateContinuation = pair.continuation
        log.append("events")
        return pair.stream
    }

    func play(_ request: PlaybackRequest) async {
        playCount += 1
        log.append("play")
    }

    func setPaused(_ paused: Bool) async {
        pauses.append(paused)
    }

    func stop() async {
        stopCount += 1
        log.append("stop")
    }

    func setTuning(_ tuning: PlaybackTuning) async {
        log.append("tuning:\(tuning.videoBufferSeconds)")
    }

    func presentations() throws -> AsyncStream<PlaybackPresentationReplacement> {
        AsyncStream { continuation in continuation.finish() }
    }

    func claimPresentationMountOwnership(
        for replacement: PlaybackPresentationReplacement
    ) -> PlaybackPresentationMountClaimResult {
        let (next, overflow) = presentationMountNonce.addingReportingOverflow(1)
        guard !overflow else { return .exhausted }
        presentationMountNonce = next
        return .claimed(.init(
            subscriptionGeneration: replacement.subscriptionGeneration,
            presentationIdentity: replacement.desired?.identity,
            mountNonce: next
        ))
    }

    func failPresentationControl() {
        stateContinuation?.yield(.failed(.init(
            code: "presentation.identity.exhausted",
            userMessage: "播放器呈现身份已耗尽。",
            retryDisposition: .doNotRetry
        )))
    }

    func emit(state: PlaybackState) {
        stateContinuation?.yield(state)
    }

}

/// 独立控制命令回执和状态快照，覆盖状态去重及晚回执的交叠顺序。
actor AcknowledgedViewModelPlaybackEngine: PlaybackPauseCommandAcknowledging {
    let base: ControlledViewModelPlaybackEngine
    let firstResult: PlaybackPauseCommandResult
    private(set) var targets: [Bool] = []
    private var continuation: AsyncStream<PlaybackState>.Continuation?
    var hasSubscriber: Bool { continuation != nil }

    init(gate: ViewModelAsyncGate, firstResult: PlaybackPauseCommandResult = .rejected(.audioInterruption)) {
        base = .init(pauseGates: [1: gate]); self.firstResult = firstResult
    }
    func events() -> AsyncStream<PlaybackState> {
        let pair = AsyncStream.makeStream(of: PlaybackState.self, bufferingPolicy: .bufferingNewest(1))
        continuation = pair.continuation
        return pair.stream
    }
    func emit(state: PlaybackState) { continuation?.yield(state) }
    func play(_ request: PlaybackRequest) async { await base.play(request) }
    func stop() async { continuation?.finish(); continuation = nil; await base.stop() }
    func stop(requestID: UUID) async { await stop() }
    func setPaused(_ paused: Bool) async { await base.setPaused(paused) }
    func setPaused(_ paused: Bool, requestID: UUID) async { await setPaused(paused) }
    func setPausedAcknowledged(_ paused: Bool, requestID: UUID) async -> PlaybackPauseCommandResult {
        targets.append(paused)
        let first = targets.count == 1
        await base.setPaused(paused)
        return first ? firstResult : .accepted
    }
}

/// 模拟等待手动复位的采集；取消不释放 continuation，撤销或替换请求才释放。
actor ResetGatedViewModelPlaybackEngine: RequestScopedPlaybackControlling {
    private var parked: CheckedContinuation<Void, Never>?
    private(set) var currentRequestID: UUID?
    private(set) var scopedStopRequests: [UUID] = []
    private(set) var stoppedRequests: [UUID] = []
    private(set) var operations: [String] = []
    var hasParkedPlay: Bool { parked != nil }

    func events() -> AsyncStream<PlaybackState> { AsyncStream { $0.finish() } }
    func play(_ request: PlaybackRequest) async {
        currentRequestID = request.id
        operations.append("play:parked")
        await withCheckedContinuation { parked = $0 }
        operations.append("play:finished")
    }
    func setPaused(_ paused: Bool) async {}
    func setPaused(_ paused: Bool, requestID: UUID) async {}
    func stop() async { XCTFail("A scoped engine must never receive an unscoped close") }
    func stop(requestID: UUID) async {
        scopedStopRequests.append(requestID)
        guard currentRequestID == requestID else { return }
        operations.append("stop:scoped")
        stoppedRequests.append(requestID)
        currentRequestID = nil
        parked?.resume()
        parked = nil
    }
    func replaceCurrentRequest(with requestID: UUID) {
        currentRequestID = requestID
        parked?.resume()
        parked = nil
    }
}

actor ReplayingFailurePlaybackEngine: PlaybackEngine {
    private var state: PlaybackState
    private let playGate: ViewModelAsyncGate
    private var continuations: [AsyncStream<PlaybackState>.Continuation] = []
    private(set) var playCount = 0

    init(initialState: PlaybackState, playGate: ViewModelAsyncGate) {
        self.state = initialState
        self.playGate = playGate
    }

    func events() -> AsyncStream<PlaybackState> {
        let pair = AsyncStream.makeStream(of: PlaybackState.self)
        continuations.append(pair.continuation)
        pair.continuation.yield(state)
        return pair.stream
    }

    func emit(_ newState: PlaybackState) {
        state = newState
        for continuation in continuations { continuation.yield(newState) }
    }

    func play(_ request: PlaybackRequest) async {
        _ = request
        await playGate.wait()
        playCount += 1
    }

    func setPaused(_ paused: Bool) async { _ = paused }
    func stop() async { emit(.stopped) }
}

actor AcknowledgingPauseTestPlaybackEngine: PlaybackEngine, PlaybackPauseCommandAcknowledging {
    private var continuations: [AsyncStream<PlaybackState>.Continuation] = []
    private(set) var playCount = 0
    private var nextResult: PlaybackPauseCommandResult = .accepted

    func setNextResult(_ result: PlaybackPauseCommandResult) {
        nextResult = result
    }

    func events() -> AsyncStream<PlaybackState> {
        let pair = AsyncStream.makeStream(of: PlaybackState.self)
        continuations.append(pair.continuation)
        return pair.stream
    }

    func emit(_ newState: PlaybackState) {
        for continuation in continuations { continuation.yield(newState) }
    }

    func play(_ request: PlaybackRequest) async {
        _ = request
        playCount += 1
    }

    func setPaused(_ paused: Bool) async { _ = paused }
    func setPaused(_ paused: Bool, requestID: UUID) async { _ = paused; _ = requestID }
    func setPausedAcknowledged(_ paused: Bool, requestID: UUID) async -> PlaybackPauseCommandResult {
        _ = paused
        _ = requestID
        return nextResult
    }
    func stop() async { emit(.stopped) }
    func stop(requestID: UUID) async { _ = requestID; emit(.stopped) }
}

actor PresentationRetirementOrderingEngine: PlaybackEngine, PlaybackPresentationControlling {
    private var continuations: [UUID: AsyncStream<PlaybackState>.Continuation] = [:]
    private var mountNonce: UInt64 = 0
    private let relay: PlaybackPresentationRelay
    private let successor: IdentifiedPlaybackPresentation
    private var playCount = 0
    private(set) var predecessorSubscriptionRetiredBeforeSuccessorPublish = false
    private(set) var predecessorSubscriptionRetiredBeforeSuccessorSubscription = false

    init(relay: PlaybackPresentationRelay, successor: IdentifiedPlaybackPresentation) {
        self.relay = relay
        self.successor = successor
    }

    func events() -> AsyncStream<PlaybackState> {
        let id = UUID()
        let pair = AsyncStream.makeStream(of: PlaybackState.self)
        continuations[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.remove(id) }
        }
        return pair.stream
    }

    func play(_: PlaybackRequest) async {
        playCount += 1
        guard playCount == 2 else { return }
        relay.finish()
        predecessorSubscriptionRetiredBeforeSuccessorPublish =
            relay.activeSubscriptionGeneration == nil
        try? relay.replace(with: successor)
    }

    func setPaused(_: Bool) async {}
    func stop() async {}
    func setTuning(_: PlaybackTuning) async {}

    func presentations() throws -> AsyncStream<PlaybackPresentationReplacement> {
        if playCount >= 2 {
            predecessorSubscriptionRetiredBeforeSuccessorSubscription =
                relay.activeSubscriptionGeneration == nil
        }
        return try relay.presentations()
    }

    func claimPresentationMountOwnership(
        for replacement: PlaybackPresentationReplacement
    ) -> PlaybackPresentationMountClaimResult {
        mountNonce += 1
        return .claimed(.init(
            subscriptionGeneration: replacement.subscriptionGeneration,
            presentationIdentity: replacement.desired?.identity,
            mountNonce: mountNonce
        ))
    }

    func failPresentationControl() {}

    func emit(_ state: PlaybackState) {
        for continuation in continuations.values { continuation.yield(state) }
    }

    private func remove(_ id: UUID) {
        continuations[id] = nil
    }
}
