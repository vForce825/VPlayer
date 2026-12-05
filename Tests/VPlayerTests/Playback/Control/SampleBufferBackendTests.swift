// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerPlayback

final class SampleBufferBackendTests: XCTestCase {
    func testPrepareStartActivateSuspendAndRetireDriveRealBackendAndPipeline() async throws {
        let pipeline = FakeControllerPipeline(metrics: PlaybackMetrics(channelID: "sb-lifecycle"))
        let factory = FakeControllerPipelineFactory([pipeline])
        let events = PlaybackStreamRecorder<PlaybackPipelineEvent>()
        let streamURL = URL(string: "http://127.0.0.1/sb-lifecycle.ts")!

        var createdBackend: SampleBufferPlaybackBackend?
        let graph = try OutputGraphFixture(backendFactory: { identity in
            let backend = SampleBufferPlaybackBackend(
                identity: identity,
                factory: factory,
                tuning: .default,
                channelID: "sb-lifecycle",
                url: streamURL,
                eventSink: { events.append($0) }
            )
            createdBackend = backend
            return backend
        })
        let backend = try XCTUnwrap(createdBackend)

        XCTAssertNil(backend.presentation, "未 prepare 前不得暴露 presentation")
        XCTAssertNil(backend.metricsSnapshot(window: .seconds(5)))
        XCTAssertNil(backend.terminalMetricsProvider)

        let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(source) else {
            return XCTFail("真实 SampleBufferPlaybackBackend.prepare 必须成功")
        }
        XCTAssertEqual(factory.makeCountSnapshot, 1)
        XCTAssertNotNil(backend.pipeline)
        if case .sampleBuffer(let context) = backend.presentation {
            XCTAssertTrue(context === pipeline.presentationContext)
        } else {
            XCTFail("prepare 完成后必须暴露 pipeline 的 sampleBuffer presentation")
        }
        XCTAssertNotNil(backend.metricsSnapshot(window: .seconds(5)))
        XCTAssertNotNil(backend.terminalMetricsProvider)

        // Pipeline events must forward through the installed event sink.
        pipeline.emit(.ready(readinessCycle: 7))
        XCTAssertEqual(events.snapshot.count, 1)

        // startPipeline(initiallyPaused: true) must start pipeline and force rate to 0.
        pipeline.setPlaybackRate(1.0)
        backend.startPipeline(readinessCycle: 7, initiallyPaused: true)
        XCTAssertEqual(pipeline.snapshot().starts, [streamURL])
        XCTAssertEqual(pipeline.snapshot().startReadinessCycles, [7])
        XCTAssertEqual(pipeline.playbackRate, 0.0)

        // activateOutput must apply rate 1.0 under an authoritative positive-rate invocation.
        let preparedContext = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(
            contextNonce: preparedContext.contextNonce))
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(activation) else {
            return XCTFail("有效 activation 必须成功设置播放速率")
        }
        XCTAssertEqual(pipeline.playbackRate, 1.0)

        // suspendOutput with installed issuer must quiesce rate to 0 and close interval.
        let activeContext = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(
            contextNonce: activeContext.contextNonce,
            reason: .pause,
            at: graph.registry.clock.nowNanoseconds))
        let suspendJoined = await graph.registry.joinOutputBackendOperations(owner: owner)
        XCTAssertTrue(suspendJoined)
        let suspendTicket = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.suspend)
        XCTAssertTrue(graph.registry.startOutputSuspendOperation(suspendTicket.task, owner: owner))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(suspendTicket.task) else {
            return XCTFail("已安装 issuer 的真实 SampleBufferPlaybackBackend 挂起必须成功")
        }
        XCTAssertEqual(pipeline.playbackRate, 0.0)
        XCTAssertNil(graph.registry.outputResourceContextSnapshot()?.interval)

        // retireOutput must stop pipeline, clear pipeline/presentation/metrics/issuer, and confirm stop.
        let teardown = await backend.retireOutput(epoch: graph.lifecycle)
        XCTAssertEqual(teardown, .confirmedLocalOutputStopped)
        XCTAssertEqual(pipeline.snapshot().stopCount, 1)
        XCTAssertEqual(pipeline.snapshot().completedStopCount, 1)
        XCTAssertNil(backend.pipeline)
        XCTAssertNil(backend.presentation)
        XCTAssertNil(backend.metricsSnapshot(window: .seconds(5)))
        XCTAssertNil(backend.terminalMetricsProvider)
    }

    func testStartPipelineUnpausedDoesNotForceZeroRateAndReprepareResetsRateToZero() async throws {
        let pipeline = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([pipeline])
        let streamURL = URL(string: "http://127.0.0.1/unpaused.ts")!

        // Safe no-op before prepare.
        let unprepared = SampleBufferPlaybackBackend(
            identity: .init(sessionIdentity: .init(sessionID: 10, requestID: UUID()), backendGeneration: 1),
            factory: factory,
            tuning: .default,
            channelID: "unpaused",
            url: streamURL
        )
        unprepared.startPipeline(readinessCycle: 1, initiallyPaused: true)
        XCTAssertTrue(pipeline.snapshot().starts.isEmpty)

        let adapter = SampleBufferReprepareDriver(
            factory: factory,
            channelID: "unpaused",
            url: streamURL
        )
        let graph = try OutputGraphFixture(backendObject: adapter)
        adapter.configure(identity: graph.lifecycle.backendIdentity)
        let backend = try XCTUnwrap(adapter.backend)

        let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(source) else {
            return XCTFail("prepare failed")
        }

        pipeline.setPlaybackRate(1.0)
        backend.startPipeline(readinessCycle: 3, initiallyPaused: false)
        XCTAssertEqual(pipeline.snapshot().starts, [streamURL])
        XCTAssertEqual(pipeline.snapshot().startReadinessCycles, [3])
        XCTAssertTrue(pipeline.snapshot().pauses.isEmpty)
        XCTAssertEqual(pipeline.playbackRate, 1.0, "initiallyPaused=false 不得强制写入 rate=0")

        // Transition to quiescent backend via suspend + retirement confirmation, renew cycle,
        // and drive real SampleBufferPlaybackBackend.reprepare(invocation:).
        let activeContext = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(
            contextNonce: activeContext.contextNonce,
            reason: .pause,
            at: graph.registry.clock.nowNanoseconds))
        let suspendJoined = await graph.registry.joinOutputBackendOperations(owner: owner)
        XCTAssertTrue(suspendJoined)
        let suspend = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.suspend)
        let suspendCleanup = try XCTUnwrap(graph.registry.claimOutputBackendCleanup(suspend.task, owner: owner))
        let suspendInvocation = try XCTUnwrap(suspendCleanup.suspendInvocation)
        XCTAssertTrue(graph.registry.completeOutputSuspend(.requiresRetirement, invocation: suspendInvocation, backend: adapter))
        let retirement = try XCTUnwrap(graph.coordinator.advance(owner: owner))
        XCTAssertNotNil(graph.registry.claimOutputBackendCleanup(retirement, owner: owner))
        XCTAssertTrue(graph.coordinator.completeRetirement(retirement, lifecycle: suspend.lifecycle))
        if graph.registry.phase(of: source) != nil {
            XCTAssertEqual(try graph.registry.retireOutputControlRecord(source), .retired(followUp: nil))
        }
        XCTAssertEqual(try graph.registry.retireOutputControlRecord(suspend.task), .retired(followUp: nil))
        XCTAssertEqual(try graph.registry.retireOutputControlRecord(retirement), .retired(followUp: nil))

        pipeline.setPlaybackRate(1.0)
        let retained = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        XCTAssertNotNil(try graph.registry.renewOutputCycle(contextNonce: retained.contextNonce))
        let rebase = try XCTUnwrap(graph.registry.rebaseRetainedOutput(
            contextNonce: retained.contextNonce,
            stableCommit: graph.stable.stable,
            owner: owner
        ))
        let reprepareTask = try XCTUnwrap(graph.registry.reprepareQuiescentOutput(rebase))
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(reprepareTask))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(reprepareTask) else {
            return XCTFail("reprepare failed")
        }
        XCTAssertEqual(adapter.reprepareCallCount, 1, "二次 prepare 必须实际驱动 SampleBufferPlaybackBackend.reprepare")
        XCTAssertEqual(pipeline.playbackRate, 0.0, "reprepare 必须把 pipeline 速率归零")
        XCTAssertEqual(factory.makeCountSnapshot, 1, "reprepare 必须复用已创建 pipeline 而不是重建")
    }

    func testPreparePropagatesFactoryErrorWithoutInstallingPipeline() async throws {
        let factory = FakeControllerPipelineFactory([])
        var createdBackend: SampleBufferPlaybackBackend?
        let graph = try OutputGraphFixture(backendFactory: { identity in
            let backend = SampleBufferPlaybackBackend(
                identity: identity,
                factory: factory,
                tuning: .default,
                channelID: "failing",
                url: URL(string: "http://127.0.0.1/fail.ts")!
            )
            createdBackend = backend
            return backend
        })
        let backend = try XCTUnwrap(createdBackend)

        let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        let outcome = await graph.registry.joinOutputBackendOperation(source)
        guard case .failed = outcome else {
            return XCTFail("factory 失败时 prepare 必须向上传播失败结果，实际=\(outcome)")
        }
        XCTAssertNil(backend.pipeline)
        XCTAssertNil(backend.presentation)
    }

    func testActivateOutputThrowsWhenPositiveRatePermitIsRevoked() async throws {
        let pipeline = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([pipeline])
        let adapter = RevokingActivationBackendAdapter(
            factory: factory,
            channelID: "revoked-activate",
            url: URL(string: "http://127.0.0.1/revoked.ts")!
        )
        let graph = try OutputGraphFixture(backendObject: adapter)
        adapter.configure(identity: graph.lifecycle.backendIdentity, registry: graph.registry)

        let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(source) else {
            return XCTFail("prepare failed")
        }

        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(contextNonce: context.contextNonce))
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
        let outcome = await graph.registry.joinOutputBackendOperation(activation)
        switch outcome {
        case .failed, .canceled:
            break
        case .succeeded:
            XCTFail("被安全事件撤权后的 positive-rate invocation 不得激活成功")
        }
        XCTAssertEqual(adapter.capturedError, .outputActivationRejected,
                       "被安全事件撤权后的 positive-rate invocation 必须抛出 outputActivationRejected")
        XCTAssertEqual(pipeline.playbackRate, 0.0, "被拒绝的 activateOutput 不得调用 setPlaybackRate(1.0)")
    }

    func testSuspendOutputRequiresRetirementWhenQuiescenceIssuerMissingOrPipelineCannotReadBackRate() async throws {
        let nonRateOwnerPipeline = NonRateOwnerPipeline()
        let nonRateOwnerFactory = SinglePipelineFactory(pipeline: nonRateOwnerPipeline)
        var createdBackend: SampleBufferPlaybackBackend?
        let graph = try OutputGraphFixture(backendFactory: { identity in
            let backend = SampleBufferPlaybackBackend(
                identity: identity,
                factory: nonRateOwnerFactory,
                tuning: .default,
                channelID: "non-rate-owner",
                url: URL(string: "http://127.0.0.1/non-rate-owner.ts")!
            )
            createdBackend = backend
            return backend
        })
        let backend = try XCTUnwrap(createdBackend)

        let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        _ = await graph.registry.joinOutputBackendOperation(source)
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(
            contextNonce: try XCTUnwrap(graph.registry.outputResourceContextSnapshot()).contextNonce))
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
        _ = await graph.registry.joinOutputBackendOperation(activation)

        let owner = try XCTUnwrap(graph.coordinator.begin(
            contextNonce: try XCTUnwrap(graph.registry.outputResourceContextSnapshot()).contextNonce,
            reason: .pause,
            at: graph.registry.clock.nowNanoseconds))
        let suspendJoined = await graph.registry.joinOutputBackendOperations(owner: owner)
        XCTAssertTrue(suspendJoined)
        let suspend = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.suspend)
        let cleanup = try XCTUnwrap(graph.registry.claimOutputBackendCleanup(suspend.task, owner: owner))
        let invocation = try XCTUnwrap(cleanup.suspendInvocation)

        let result = await backend.suspendOutput(invocation: invocation)
        guard case .requiresRetirement = result else {
            return XCTFail("非 SampleBufferPlaybackRateOwner pipeline 必须返回 requiresRetirement")
        }

        // Backend without installed quiescence issuer must return requiresRetirement.
        let unissuedBackend = SampleBufferPlaybackBackend(
            identity: graph.lifecycle.backendIdentity,
            factory: FakeControllerPipelineFactory([FakeControllerPipeline()]),
            tuning: .default,
            channelID: "no-issuer",
            url: URL(string: "http://127.0.0.1/no-issuer.ts")!
        )
        let unissuedResult = await unissuedBackend.suspendOutput(invocation: invocation)
        guard case .requiresRetirement = unissuedResult else {
            return XCTFail("未安装 quiescenceIssuer 时必须返回 requiresRetirement")
        }

        // Custom non-SampleBuffer/non-HLS backend returns nil metricsSnapshot & terminalMetricsProvider.
        let customBackend = FinalWrongIncarnationBackend(identity: graph.lifecycle.backendIdentity)
        XCTAssertNil(customBackend.metricsSnapshot(window: .seconds(5)))
        XCTAssertNil(customBackend.terminalMetricsProvider)
    }

    func testSampleBufferRateZeroRequiresPrivateIssuerAndRejectsBooleanReplayAndWrongIncarnation()
        async throws {
        let sticky = try await FinalSampleBufferBackendProbe.make(honorsRateZero: false)
        let stickyOwner = try await sticky.beginSuspend()
        let stickyCleanup = try XCTUnwrap(sticky.graph.registry.claimOutputBackendCleanup(
            stickyOwner.suspend.task, owner: stickyOwner.owner))
        let stickyInvocation = try XCTUnwrap(stickyCleanup.suspendInvocation)
        XCTAssertFalse(sticky.graph.coordinator.completeSuspend(.init(
            suspendTicket: stickyOwner.suspend, closeClaim: stickyInvocation.closeClaim,
            directlyConfirmedRateZero: true, preparedPreserved: true)),
            "caller Boolean 即使匹配准确 close claim 也不能关闭 interval")
        let stickyResult = await sticky.backend.suspendOutput(invocation: stickyInvocation)
        guard case .requiresRetirement = stickyResult else {
            return XCTFail("pipeline 忽略 rate=0 时不能签发静止证明，必须要求 retirement")
        }
        XCTAssertTrue(sticky.graph.registry.completeOutputSuspend(stickyResult,
            invocation: stickyInvocation, backend: sticky.backend))
        XCTAssertEqual(sticky.backend.physicalRate, 1,
                       "拒绝路径必须保持真实 SampleBuffer pipeline 物理时钟非零")
        XCTAssertNotNil(sticky.graph.registry.outputResourceContextSnapshot()?.interval)
        XCTAssertNil(sticky.backend.lastProof,
                     "未静止的 pipeline 不得为了兼容 caller bool 而签发 opaque proof")

        let consumed = try await FinalSampleBufferBackendProbe.make(
            honorsRateZero: true, holdQuiescenceProof: true)
        let consumedOwner = try await consumed.beginSuspend()
        XCTAssertTrue(consumed.graph.registry.startOutputSuspendOperation(
            consumedOwner.suspend.task, owner: consumedOwner.owner))
        await consumed.backend.waitForHeldProof()
        let consumedInvocation = try XCTUnwrap(consumed.backend.lastInvocation)
        let consumedProof = try XCTUnwrap(consumed.backend.lastProof)
        XCTAssertTrue(consumed.graph.registry.completeOutputSuspend(
            .quiescent(consumedProof), invocation: consumedInvocation,
            backend: consumed.backend),
            "真实 rate-zero pipeline 私有 issuer 的 proof 首次消费必须关闭 interval")
        XCTAssertFalse(consumed.graph.registry.completeOutputSuspend(
            .quiescent(consumedProof), invocation: consumedInvocation,
            backend: consumed.backend),
            "同一 opaque proof 重放必须失败")

        let wrongIncarnation = try await FinalSampleBufferBackendProbe.make(
            honorsRateZero: true, holdQuiescenceProof: true)
        let wrongOwner = try await wrongIncarnation.beginSuspend()
        XCTAssertTrue(wrongIncarnation.graph.registry.startOutputSuspendOperation(
            wrongOwner.suspend.task, owner: wrongOwner.owner))
        await wrongIncarnation.backend.waitForHeldProof()
        let wrongInvocation = try XCTUnwrap(wrongIncarnation.backend.lastInvocation)
        let unconsumedProof = try XCTUnwrap(wrongIncarnation.backend.lastProof)
        let wrong = FinalWrongIncarnationBackend(identity: .init(
            sessionIdentity: wrongIncarnation.backend.identity.sessionIdentity,
            backendGeneration: wrongIncarnation.backend.identity.backendGeneration + 1))
        XCTAssertFalse(wrongIncarnation.graph.registry.completeOutputSuspend(
            .quiescent(unconsumedProof), invocation: wrongInvocation, backend: wrong),
            "错 backend incarnation 不得抢先消费尚未使用的真实静止证明")
        XCTAssertTrue(wrongIncarnation.graph.registry.completeOutputSuspend(
            .quiescent(unconsumedProof), invocation: wrongInvocation,
            backend: wrongIncarnation.backend),
            "错 incarnation 拒绝后，同一未消费 proof 仍须可由正确 backend 首次消费")

        await consumed.backend.releaseHeldProof()
        await wrongIncarnation.backend.releaseHeldProof()
        _ = await consumed.graph.registry.joinOutputBackendOperation(
            consumedOwner.suspend.task)
        _ = await wrongIncarnation.graph.registry.joinOutputBackendOperation(
            wrongOwner.suspend.task)
    }
}

private final class SampleBufferReprepareDriver: PlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let factory: PlaybackPipelineFactory
    private let channelID: String
    private let url: URL
    private var configuredIdentity = PlaybackBackendIdentity(
        sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0
    )
    private var inner: SampleBufferPlaybackBackend?
    private var preparedOnce = false
    private var reprepareCount = 0

    var identity: PlaybackBackendIdentity { lock.withLock { configuredIdentity } }
    var presentation: PlaybackPresentation? { lock.withLock { inner?.presentation } }
    var backend: SampleBufferPlaybackBackend? { lock.withLock { inner } }
    var reprepareCallCount: Int { lock.withLock { reprepareCount } }

    init(factory: PlaybackPipelineFactory, channelID: String, url: URL) {
        self.factory = factory
        self.channelID = channelID
        self.url = url
    }

    func configure(identity: PlaybackBackendIdentity) {
        lock.withLock {
            configuredIdentity = identity
            inner = SampleBufferPlaybackBackend(
                identity: identity,
                factory: factory,
                tuning: .default,
                channelID: channelID,
                url: url
            )
        }
    }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        let (inner, isReprepare) = lock.withLock { () -> (SampleBufferPlaybackBackend?, Bool) in
            let second = preparedOnce
            preparedOnce = true
            if second { reprepareCount += 1 }
            return (self.inner, second)
        }
        guard let inner else { throw PlaybackCoreError.demuxOpen(-1) }
        if isReprepare {
            try await inner.reprepare(invocation: invocation)
        } else {
            try await inner.prepare(invocation: invocation)
        }
    }

    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        guard let inner = lock.withLock({ inner }) else { throw PlaybackCoreError.demuxOpen(-1) }
        lock.withLock { reprepareCount += 1 }
        try await inner.reprepare(invocation: invocation)
    }

    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        guard let inner = lock.withLock({ inner }) else { throw PlaybackCoreError.demuxOpen(-1) }
        try await inner.activateOutput(invocation: invocation)
    }

    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async -> BackendSuspendResult {
        guard let inner = lock.withLock({ inner }) else { return .requiresRetirement }
        return await inner.suspendOutput(invocation: invocation)
    }

    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        guard let inner = lock.withLock({ inner }) else { return .confirmedLocalOutputStopped }
        return await inner.retireOutput(epoch: epoch)
    }
}

private final class RevokingActivationBackendAdapter: PlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let factory: PlaybackPipelineFactory
    private let channelID: String
    private let url: URL
    private var configuredIdentity = PlaybackBackendIdentity(
        sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0
    )
    private var inner: SampleBufferPlaybackBackend?
    private weak var registry: ControlTaskRegistry?
    private var storedError: PlaybackCoreError?

    var identity: PlaybackBackendIdentity { lock.withLock { configuredIdentity } }
    var presentation: PlaybackPresentation? { lock.withLock { inner?.presentation } }
    var capturedError: PlaybackCoreError? { lock.withLock { storedError } }

    init(factory: PlaybackPipelineFactory, channelID: String, url: URL) {
        self.factory = factory
        self.channelID = channelID
        self.url = url
    }

    func configure(identity: PlaybackBackendIdentity, registry: ControlTaskRegistry) {
        lock.withLock {
            configuredIdentity = identity
            self.registry = registry
            inner = SampleBufferPlaybackBackend(
                identity: identity,
                factory: factory,
                tuning: .default,
                channelID: channelID,
                url: url
            )
        }
    }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        guard let inner = lock.withLock({ inner }) else { throw PlaybackCoreError.demuxOpen(-1) }
        try await inner.prepare(invocation: invocation)
    }

    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        guard let inner = lock.withLock({ inner }) else { throw PlaybackCoreError.demuxOpen(-1) }
        try await inner.reprepare(invocation: invocation)
    }

    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        let (inner, registry) = lock.withLock { (self.inner, self.registry) }
        guard let inner else { throw PlaybackCoreError.demuxOpen(-1) }
        registry?.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        do {
            try await inner.activateOutput(invocation: invocation)
        } catch let error as PlaybackCoreError {
            lock.withLock { storedError = error }
            throw error
        }
    }

    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async -> BackendSuspendResult {
        guard let inner = lock.withLock({ inner }) else { return .requiresRetirement }
        return await inner.suspendOutput(invocation: invocation)
    }

    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        guard let inner = lock.withLock({ inner }) else { return .confirmedLocalOutputStopped }
        return await inner.retireOutput(epoch: epoch)
    }
}

private final class SinglePipelineFactory: PlaybackPipelineFactory, @unchecked Sendable {
    let pipeline: any PlaybackPipelineProtocol
    init(pipeline: any PlaybackPipelineProtocol) { self.pipeline = pipeline }
    func makePipeline(
        tuning _: PlaybackTuning,
        channelID _: String,
        eventSink _: @escaping @Sendable (PlaybackPipelineEvent) -> Void
    ) async throws -> any PlaybackPipelineProtocol {
        pipeline
    }
}

private final class NonRateOwnerPipeline: PlaybackPipelineProtocol, @unchecked Sendable {
    var presentationContext: PlaybackPresentationContext? { nil }
    var terminalMetricsProvider: (any PlaybackTerminalMetricsProviding)? { nil }
    func metricsSnapshot(window _: Duration) -> PlaybackMetricsSnapshot? { nil }
    func start(url _: URL, readinessCycle _: UInt64, initiallyPaused _: Bool) {}
    func setPaused(_: Bool, readinessCycle _: UInt64) {}
    func setPlaybackRate(_: Float) {}
    func recoverFromAudioSessionReset(readinessCycle _: UInt64) {}
    func setTuning(_: PlaybackTuning) {}
    func stop() async {}
}

private final class FinalSampleBufferBackendProbe: PlaybackBackend,
    SampleBufferQuiescenceIssuerInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private let pipeline: FinalRatePipeline
    private let proofGate: FinalQuiescenceProofGate?
    private var configuredIdentity = PlaybackBackendIdentity(
        sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0)
    private var inner: SampleBufferPlaybackBackend?
    private var pendingIssuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer?
    private(set) var lastProof: ControlTaskRegistry.BackendQuiescenceProof?
    private(set) var lastInvocation: ControlTaskRegistry.BackendSuspendInvocation?

    var identity: PlaybackBackendIdentity { lock.withLock { configuredIdentity } }
    var presentation: PlaybackPresentation? { inner?.presentation }
    var physicalRate: Float { pipeline.rate }

    init(honorsRateZero: Bool, holdQuiescenceProof: Bool = false) {
        pipeline = FinalRatePipeline(honorsRateZero: honorsRateZero)
        proofGate = holdQuiescenceProof ? FinalQuiescenceProofGate() : nil
    }

    func configure(identity: PlaybackBackendIdentity) {
        lock.withLock { configuredIdentity = identity }
        inner = SampleBufferPlaybackBackend(identity: identity,
            factory: FinalRatePipelineFactory(pipeline: pipeline),
            tuning: .default, channelID: "final-sample-buffer",
            url: URL(string: "http://127.0.0.1/final-sample-buffer")!)
        if let pendingIssuer {
            inner?.installSampleBufferQuiescenceIssuer(pendingIssuer)
        }
    }

    func installSampleBufferQuiescenceIssuer(
        _ issuer: ControlTaskRegistry.SampleBufferQuiescenceIssuer
    ) {
        pendingIssuer = issuer
        inner?.installSampleBufferQuiescenceIssuer(issuer)
    }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        guard let inner else { throw PlaybackCoreError.demuxOpen(-1) }
        try await inner.prepare(invocation: invocation)
        inner.startPipeline(readinessCycle: 1, initiallyPaused: true)
    }
    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        try await inner?.reprepare(invocation: invocation)
    }
    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        try await inner?.activateOutput(invocation: invocation)
    }
    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async
        -> BackendSuspendResult {
        guard let inner else { return .requiresRetirement }
        let result = await inner.suspendOutput(invocation: invocation)
        lastInvocation = invocation
        if case .quiescent(let proof) = result {
            lastProof = proof
            await proofGate?.hold()
        }
        return result
    }
    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        await inner?.retireOutput(epoch: epoch) ?? .confirmedLocalOutputStopped
    }

    func waitForHeldProof() async { await proofGate?.waitUntilHeld() }
    func releaseHeldProof() async { await proofGate?.release() }
}

private final class FinalRatePipelineFactory: PlaybackPipelineFactory, @unchecked Sendable {
    let pipeline: FinalRatePipeline
    init(pipeline: FinalRatePipeline) { self.pipeline = pipeline }
    func makePipeline(tuning: PlaybackTuning, channelID: String,
                      eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void) async throws
        -> any PlaybackPipelineProtocol { pipeline }
}

private final class FinalRatePipeline: PlaybackPipelineProtocol,
    SampleBufferPlaybackRateOwner, @unchecked Sendable {
    private let lock = NSLock()
    private let honorsRateZero: Bool
    private var storedRate: Float = 0
    init(honorsRateZero: Bool) { self.honorsRateZero = honorsRateZero }
    var rate: Float { lock.withLock { storedRate } }
    var presentationContext: PlaybackPresentationContext? { PlaybackPresentationContext() }
    var terminalMetricsProvider: (any PlaybackTerminalMetricsProviding)? { nil }
    func metricsSnapshot(window: Duration) -> PlaybackMetricsSnapshot? { nil }
    func start(url: URL, readinessCycle: UInt64, initiallyPaused: Bool) {}
    func setPaused(_ paused: Bool, readinessCycle: UInt64) {}
    func setPlaybackRate(_ rate: Float) {
        lock.withLock {
            if rate > 0 || honorsRateZero { storedRate = rate }
        }
    }
    func setRateZeroAndReadBack() async -> Float? {
        setPlaybackRate(0)
        return rate
    }
    func recoverFromAudioSessionReset(readinessCycle: UInt64) {}
    func setTuning(_ tuning: PlaybackTuning) {}
    func stop() async {}
}

private actor FinalQuiescenceProofGate {
    private var held = false
    private var holdContinuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func hold() async {
        held = true
        waiter?.resume()
        waiter = nil
        await withCheckedContinuation { holdContinuation = $0 }
    }

    func waitUntilHeld() async {
        if held { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        holdContinuation?.resume()
        holdContinuation = nil
    }
}

private extension FinalSampleBufferBackendProbe {
    struct Harness {
        let backend: FinalSampleBufferBackendProbe
        let graph: OutputGraphFixture

        func beginSuspend() async throws -> (
            owner: OutputTransitionOwnerTicket, suspend: OutputSuspendTicket
        ) {
            let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(graph.coordinator.begin(
                contextNonce: context.contextNonce, reason: .pause,
                at: graph.registry.clock.nowNanoseconds))
            guard await graph.registry.joinOutputBackendOperations(owner: owner) else {
                throw PlaybackCoreError.demuxOpen(-1)
            }
            let suspend = try XCTUnwrap(
                graph.registry.outputResourceContextSnapshot()?.suspend)
            return (owner, suspend)
        }
    }

    static func make(honorsRateZero: Bool, holdQuiescenceProof: Bool = false)
        async throws -> Harness {
        let backend = FinalSampleBufferBackendProbe(
            honorsRateZero: honorsRateZero,
            holdQuiescenceProof: holdQuiescenceProof)
        let graph = try OutputGraphFixture(backendObject: backend)
        backend.configure(identity: graph.lifecycle.backendIdentity)
        let source = try XCTUnwrap(
            graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(source) else {
            throw PlaybackCoreError.demuxOpen(-1)
        }
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(
            contextNonce: context.contextNonce))
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(activation) else {
            throw PlaybackCoreError.demuxOpen(-1)
        }
        return Harness(backend: backend, graph: graph)
    }
}

private final class FinalWrongIncarnationBackend: PlaybackBackend, @unchecked Sendable {
    let identity: PlaybackBackendIdentity
    init(identity: PlaybackBackendIdentity) { self.identity = identity }
    var presentation: PlaybackPresentation? { nil }
    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {}
    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        _ = invocation.ticket
    }
    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {}
    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async
        -> BackendSuspendResult { .requiresRetirement }
    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        .confirmedLocalOutputStopped
    }
}
