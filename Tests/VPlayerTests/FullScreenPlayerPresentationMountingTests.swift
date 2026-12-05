// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AVKit
import CoreMedia
import Foundation
import XCTest
@testable import VPlayer
@testable import VPlayerPlayback

@MainActor
final class FullScreenPlayerPresentationMountingTests: XCTestCase, FullScreenPlayerTestHelpers {
    func testPresentationNewestReplacementDetachesMountedAThenAttachesB() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let relay = PlaybackPresentationRelay(allocator: PlaybackIdentityAllocator())
        let mount = ViewModelPresentationMountSpy()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { try relay.presentations() },
            presentationMount: mount,
            settings: makeSettings()
        )
        let a = identifiedPresentation(nonce: 101, kind: .sampleBuffer)
        let b = identifiedPresentation(nonce: 102, kind: .avPlayer)

        model.start()
        try await eventually { relay.activeSubscriptionGeneration != nil }
        try relay.replace(with: a)
        try await eventually { model.presentation?.identity == a.identity }

        try relay.replace(with: nil)
        try relay.replace(with: b)
        try await eventually { model.presentation?.identity == b.identity }

        XCTAssertEqual(mount.events, [
            .attach(a.identity),
            .detach(a.identity),
            .attach(b.identity),
        ])
        await model.stop()
    }

    func testNewSubscriptionTakesOwnershipOfSameIdentityAndOldDeferCannotDetachIt() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let allocator = PlaybackIdentityAllocator()
        let firstRelay = PlaybackPresentationRelay(allocator: allocator)
        let secondRelay = PlaybackPresentationRelay(allocator: allocator)
        let provider = ViewModelPresentationStreamSequence(relays: [firstRelay, secondRelay])
        let mount = ViewModelPresentationMountSpy()
        let a = identifiedPresentation(nonce: 201, kind: .sampleBuffer)
        try firstRelay.replace(with: a)
        try secondRelay.replace(with: a)
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { try provider.next() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { model.presentation?.identity == a.identity }
        let firstOwner = try XCTUnwrap(model.presentationMountOwnership)
        await engine.emit(state: .failed(retryableFailure()))
        try await eventually {
            if case .failed = model.state { return true }
            return false
        }
        model.retry()
        firstRelay.finish()
        try await eventually {
            model.presentationMountOwnership?.subscriptionGeneration !=
                firstOwner.subscriptionGeneration
        }
        let secondOwner = try XCTUnwrap(model.presentationMountOwnership)

        model.detachPresentationIfOwned(firstOwner)

        XCTAssertEqual(model.presentation?.identity, a.identity)
        XCTAssertEqual(model.presentationMountOwnership, secondOwner)
        XCTAssertEqual(
            mount.events,
            [.attach(a.identity)],
            "相同context/identity的G2接管只更新owner CAS，不得制造detach→attach黑帧"
        )
        await model.stop()
    }

    func testPendingG2KeepsSamePresentationMountedWhileProviderIgnoresCancellation() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let presentation = identifiedPresentation(nonce: 211, kind: .sampleBuffer)
        let provider = ViewModelDelayedSamePresentationProvider(presentation: presentation)
        let mount = ViewModelPresentationMountSpy()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { await provider.next() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { model.presentation?.identity == presentation.identity }
        await engine.emit(state: .failed(retryableFailure()))
        try await eventually {
            if case .failed = model.state { return true }
            return false
        }
        model.retry()
        await provider.finishFirstStream()
        try await eventually { await provider.secondCallIsBlocked }

        XCTAssertEqual(model.presentation?.identity, presentation.identity)
        XCTAssertEqual(
            mount.events,
            [.attach(presentation.identity)],
            "pending G2尚未取得同一presentation时，G1 defer不得先拆宿主"
        )

        await provider.releaseSecondCall()
        try await eventually { await provider.callCount == 2 }
        XCTAssertEqual(model.presentation?.identity, presentation.identity)
        XCTAssertEqual(mount.events, [.attach(presentation.identity)])
        await model.stop()
    }

    func testRetryRejectsLateG1ClaimBeforeSameContextG2TransfersOnlyOwnership() async throws {
        let claimGate = ViewModelBlockingGate()
        let engine = ControlledViewModelPlaybackEngine(
            suspendedClaimCall: 2,
            claimGate: claimGate
        )
        let allocator = PlaybackIdentityAllocator()
        let firstRelay = PlaybackPresentationRelay(allocator: allocator)
        let secondRelay = PlaybackPresentationRelay(allocator: allocator)
        let provider = ViewModelPresentationStreamSequence(relays: [firstRelay, secondRelay])
        let mount = ViewModelPresentationMountSpy()
        let current = identifiedPresentation(nonce: 221, kind: .sampleBuffer)
        let stale = identifiedPresentation(nonce: 222, kind: .avPlayer)
        try firstRelay.replace(with: current)
        try secondRelay.replace(with: current)
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { try provider.next() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { model.presentation?.identity == current.identity }
        let firstOwner = try XCTUnwrap(model.presentationMountOwnership)
        await engine.emit(state: .failed(retryableFailure()))
        try await eventually { if case .failed = model.state { return true }; return false }
        DispatchQueue.global().async { try? firstRelay.replace(with: stale) }
        try await eventually { claimGate.hasEntered }
        model.retry()
        firstRelay.finish()
        claimGate.open()

        try await eventually {
            model.presentationMountOwnership?.subscriptionGeneration !=
                firstOwner.subscriptionGeneration
        }
        XCTAssertEqual(model.presentation?.identity, current.identity)
        XCTAssertEqual(
            mount.events,
            [.attach(current.identity)],
            "retry后的G1迟到claim不得写入host；同context G2只能转移owner"
        )
        await model.stop()
    }

    func testRetryRejectsLateG1ClaimBeforeDifferentContextG2ReplacesOnce() async throws {
        let claimGate = ViewModelBlockingGate()
        let engine = ControlledViewModelPlaybackEngine(
            suspendedClaimCall: 2,
            claimGate: claimGate
        )
        let allocator = PlaybackIdentityAllocator()
        let firstRelay = PlaybackPresentationRelay(allocator: allocator)
        let secondRelay = PlaybackPresentationRelay(allocator: allocator)
        let provider = ViewModelPresentationStreamSequence(relays: [firstRelay, secondRelay])
        let mount = ViewModelPresentationMountSpy()
        let current = identifiedPresentation(nonce: 231, kind: .sampleBuffer)
        let stale = identifiedPresentation(nonce: 232, kind: .avPlayer)
        let successor = identifiedPresentation(nonce: 233, kind: .avPlayer)
        try firstRelay.replace(with: current)
        try secondRelay.replace(with: successor)
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { try provider.next() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { model.presentation?.identity == current.identity }
        await engine.emit(state: .failed(retryableFailure()))
        try await eventually { if case .failed = model.state { return true }; return false }
        DispatchQueue.global().async { try? firstRelay.replace(with: stale) }
        try await eventually { claimGate.hasEntered }
        model.retry()
        firstRelay.finish()
        claimGate.open()

        try await eventually { model.presentation?.identity == successor.identity }
        XCTAssertEqual(mount.events, [
            .attach(current.identity),
            .detach(current.identity),
            .attach(successor.identity),
        ], "retry后的G1迟到claim不得制造额外detach/attach")
        await model.stop()
    }

    func testStaleRevisionAndABAIdentityCannotOverwriteLatestMount() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let source = ViewModelManualPresentationStream()
        let mount = ViewModelPresentationMountSpy()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { source.stream },
            presentationMount: mount,
            settings: makeSettings()
        )
        let a1 = identifiedPresentation(nonce: 301, kind: .sampleBuffer)
        let b = identifiedPresentation(nonce: 302, kind: .avPlayer)
        let a2 = identifiedPresentation(nonce: 303, kind: .sampleBuffer)

        model.start()
        try await eventually { await engine.playCount == 1 }
        source.yield(generation: 7, revision: 1, desired: a1)
        source.yield(generation: 7, revision: 2, desired: b)
        source.yield(generation: 7, revision: 3, desired: a2)
        source.yield(generation: 7, revision: 2, desired: a1)
        try await eventually { model.presentation?.identity == a2.identity }

        XCTAssertEqual(mount.events.suffix(5), [
            .attach(a1.identity),
            .detach(a1.identity),
            .attach(b.identity),
            .detach(b.identity),
            .attach(a2.identity),
        ])
        await model.stop()
    }

    func testStreamRejectsGenerationChangeAfterFirstEnvelope() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let source = ViewModelManualPresentationStream()
        let mount = ViewModelPresentationMountSpy()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { source.stream },
            presentationMount: mount,
            settings: makeSettings()
        )
        let a = identifiedPresentation(nonce: 351, kind: .sampleBuffer)
        let staleB = identifiedPresentation(nonce: 352, kind: .avPlayer)
        let currentB = identifiedPresentation(nonce: 353, kind: .avPlayer)

        model.start()
        try await eventually { await engine.playCount == 1 }
        source.yield(generation: 7, revision: 1, desired: a)
        try await eventually { model.presentation?.identity == a.identity }
        source.yield(generation: 8, revision: 2, desired: staleB)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.presentation?.identity, a.identity)

        source.yield(generation: 7, revision: 2, desired: currentB)
        try await eventually { model.presentation?.identity == currentB.identity }
        XCTAssertEqual(mount.events, [
            .attach(a.identity),
            .detach(a.identity),
            .attach(currentB.identity),
        ])
        await model.stop()
    }

    func testMountNonceOverflowIsDecidedBeforeReplacementUISideEffects() async throws {
        let engine = ControlledViewModelPlaybackEngine(initialPresentationMountNonce: UInt64.max - 1)
        let source = ViewModelManualPresentationStream()
        let mount = ViewModelPresentationMountSpy()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { source.stream },
            presentationMount: mount,
            settings: makeSettings()
        )
        let a = identifiedPresentation(nonce: 371, kind: .sampleBuffer)
        let rejectedB = identifiedPresentation(nonce: 372, kind: .avPlayer)

        model.start()
        try await eventually { await engine.playCount == 1 }
        source.yield(generation: 9, revision: 1, desired: a)
        try await eventually { model.presentation?.identity == a.identity }

        source.yield(generation: 9, revision: 2, desired: rejectedB)
        try await eventually { model.presentation == nil }

        XCTAssertEqual(mount.events, [
            .attach(a.identity),
            .detach(a.identity),
        ])
        XCTAssertNil(model.presentationMountOwnership)
        let failureCount = await engine.presentationControlFailureCount
        XCTAssertEqual(failureCount, 1)
        await model.stop()
    }

    func testNonCooperativePresentationProviderFoldsRepeatedRetriesToOnePendingIntent() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let provider = ViewModelNonCooperativePresentationProvider()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { await provider.stream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await provider.callCount == 1 }

        for expectedPlayCount in 2...17 {
            await engine.emit(state: .failed(retryableFailure()))
            try await eventually {
                if case .failed = model.state { return true }
                return false
            }
            model.retry()
            try await eventually { await engine.playCount == expectedPlayCount }
        }

        let blockedCallCount = await provider.callCount
        let blockedPeakConcurrentCalls = await provider.peakConcurrentCalls
        XCTAssertEqual(blockedCallCount, 1)
        XCTAssertEqual(blockedPeakConcurrentCalls, 1)
        await provider.releaseFirstCall()
        try await eventually { await provider.callCount == 2 }
        try await eventually { model.presentation?.identity.presentationNonce == 2 }
        let completedPeakConcurrentCalls = await provider.peakConcurrentCalls
        XCTAssertEqual(completedPeakConcurrentCalls, 1)
        await model.stop()
    }

    func testPresentationConsumerGenerationOverflowFailsClosedBeforeStartingProvider() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let provider = ViewModelNonCooperativePresentationProvider()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { await provider.stream() },
            settings: makeSettings(),
            initialPresentationConsumerGeneration: UInt64.max
        )

        model.start()
        try await eventually { await engine.playCount == 1 }
        try await eventually { await engine.presentationControlFailureCount == 1 }

        let providerCallCount = await provider.callCount
        XCTAssertEqual(providerCallCount, 0)
        XCTAssertNil(model.presentation)
        XCTAssertNil(model.presentationMountOwnership)
        await model.stop()
    }

    func testRealHostRemovesCoalescedSampleBufferBeforeAttachingAVPlayer() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let relay = PlaybackPresentationRelay(allocator: PlaybackIdentityAllocator())
        let mount = PlaybackPresentationHostMount()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { try relay.presentations() },
            presentationMount: mount,
            settings: makeSettings()
        )
        let host = PlaybackPresentationHostController()
        XCTAssertTrue(model.presentationHostMount === mount, "生产View与ViewModel必须共用同一host mount")
        model.presentationHostMount.connect(to: host)
        let a = identifiedPresentation(nonce: 381, kind: .sampleBuffer)
        let b = identifiedPresentation(nonce: 382, kind: .avPlayer)
        guard case let .sampleBuffer(aContext) = a.presentation else {
            return XCTFail("fixture不是SampleBuffer presentation")
        }
        let aView = aContext.makeVideoView()

        model.start()
        try await eventually { relay.activeSubscriptionGeneration != nil }
        try relay.replace(with: a)
        try await eventually { aView.isDescendant(of: host.view) }
        try relay.replace(with: nil)
        try relay.replace(with: b)
        try await eventually { host.mountedIdentity == b.identity }

        XCTAssertFalse(aView.isDescendant(of: host.view))
        XCTAssertEqual(host.children.count, 1)
        await model.stop()
    }

    func testRealViewModelHostReplacesDifferentContextEvenWhenIdentityIsEqual() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let source = ViewModelManualPresentationStream()
        let mount = PlaybackPresentationHostMount()
        let identity = identifiedPresentation(nonce: 391, kind: .sampleBuffer).identity
        let firstContext = PlaybackPresentationContext()
        let firstView = firstContext.makeVideoView()
        let firstController = AVPlayerViewController()
        var factoryCalls = 0
        let host = PlaybackPresentationHostController(avPlayerControllerFactory: {
            XCTAssertNil(firstView.superview, "构造B wrapper前必须先移除A view")
            defer { factoryCalls += 1 }
            return firstController
        })
        host.loadViewIfNeeded()
        mount.connect(to: host)
        let first = IdentifiedPlaybackPresentation(
            identity: identity,
            presentation: .sampleBuffer(firstContext)
        )
        let secondContext = AVPlayerPresentationContext(player: AVPlayer())
        let second = IdentifiedPlaybackPresentation(
            identity: identity,
            presentation: .avPlayer(secondContext)
        )
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { source.stream },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { await engine.playCount == 1 }
        source.yield(generation: 17, revision: 1, desired: first)
        try await eventually { firstView.isDescendant(of: host.view) }
        source.yield(generation: 17, revision: 2, desired: second)
        try await eventually { host.children.first === firstController }

        XCTAssertFalse(firstView.isDescendant(of: host.view), "B attach前必须先detach A context")
        XCTAssertEqual(factoryCalls, 1)
        XCTAssertTrue(firstController.player === secondContext.player)
        XCTAssertEqual(host.mountedIdentity, identity)
        await model.stop()
    }

    func testResetWinningBeforeRealMountClaimRejectsOldControllerEnvelope() async throws {
        let fixture = try PlaybackControllerTestFixture()
        let gate = ViewModelBlockingGate()
        await fixture.controller.setBeforePresentationMountClaimForTesting { gate.wait() }
        let mount = ViewModelPresentationMountSpy()
        let model = FullScreenPlayerViewModel(
            request: fixture.request,
            engine: fixture.controller,
            presentationStreamProvider: { try await fixture.controller.presentations() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { gate.hasEntered }
        fixture.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        gate.open()
        for _ in 0..<20 { await Task.yield() }

        XCTAssertNil(model.presentation, "reset已赢最终mount fence时，旧envelope不得写入VM")
        XCTAssertNil(model.presentationMountOwnership)
        XCTAssertTrue(mount.events.isEmpty)
        await fixture.controller.setBeforePresentationMountClaimForTesting(nil)
        await model.stop()
        await fixture.controller.stop()
    }

    func testRealControllerG2ClaimsSameContextWithoutReplacingProductionHost() async throws {
        let fixture = try PlaybackControllerTestFixture()
        await fixture.start()
        let retryGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(
            suspendedPlayCall: 2,
            playGate: retryGate
        )
        let mount = PlaybackPresentationHostMount()
        let host = PlaybackPresentationHostController()
        host.loadViewIfNeeded()
        mount.connect(to: host)
        let model = FullScreenPlayerViewModel(
            request: fixture.request,
            engine: engine,
            presentationController: fixture.controller,
            presentationStreamProvider: { try await fixture.controller.presentations() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { host.children.count == 1 }
        let originalChild = try XCTUnwrap(host.children.first)
        let originalPresentation = try XCTUnwrap(model.presentation)
        let originalOwner = try XCTUnwrap(model.presentationMountOwnership)
        await engine.emit(state: .failed(retryableFailure()))
        try await eventually {
            if case .failed = model.state { return true }
            return false
        }
        model.retry()
        try await eventually { await retryGate.hasWaiter }

        // 取消真实G1 stream会进入Relay的onTermination，但pending G2不得先拆host。
        model.cancelPresentationConsumerForTesting()
        try await eventually { !model.presentationConsumerIsActiveForTesting }
        XCTAssertTrue(host.children.first === originalChild)
        XCTAssertEqual(model.presentation?.identity, originalPresentation.identity)

        await retryGate.open()
        try await eventually {
            model.presentationMountOwnership?.subscriptionGeneration !=
                originalOwner.subscriptionGeneration
        }
        XCTAssertTrue(host.children.first === originalChild)
        XCTAssertEqual(model.presentation?.identity, originalPresentation.identity)

        await model.stop()
        await fixture.controller.stop()
    }

    func testRealControllerG1ToDifferentContextDetachesBeforeG2AttachesProductionHost() async throws {
        let fixture = try PlaybackControllerTestFixture()
        let mount = PlaybackPresentationHostMount()
        let host = PlaybackPresentationHostController()
        host.loadViewIfNeeded()
        mount.connect(to: host)
        let model = FullScreenPlayerViewModel(
            request: fixture.request,
            engine: fixture.controller,
            presentationController: fixture.controller,
            presentationStreamProvider: { try await fixture.controller.presentations() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { host.children.count == 1 }
        let originalChild = try XCTUnwrap(host.children.first)
        let originalIdentity = try XCTUnwrap(model.presentation?.identity)
        let originalBackend = try XCTUnwrap(fixture.factory.createdBackends.first)
        originalBackend.setHoldStop(true)
        fixture.registry.publishState(.failed(retryableFailure()))
        try await eventually {
            if case .failed = model.state { return true }
            return false
        }
        model.retry()
        await originalBackend.waitForRetireEntered()
        XCTAssertTrue(
            host.children.first === originalChild,
            "G2目标尚未到达时不能预先拆掉可能复用的G1 host"
        )

        originalBackend.confirmStop()
        try await eventually {
            host.children.count == 1 && model.presentation?.identity != originalIdentity
        }
        XCTAssertFalse(host.children.first === originalChild)
        XCTAssertNil(originalChild.parent)
        XCTAssertTrue(host.children.first?.parent === host)

        await model.stop()
        await fixture.controller.stop()
    }

    func testConsumerIdentityExhaustionUsesSharedRegistryFailClosedBeforeReturning() async throws {
        let fixture = try PlaybackControllerTestFixture()
        await fixture.start()
        let backend = try XCTUnwrap(fixture.factory.createdBackends.first)
        backend.setHoldStop(true)
        let original = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let engine = RegistryMountClaimViewModelEngine(registry: fixture.registry)
        let model = FullScreenPlayerViewModel(
            request: fixture.request,
            engine: engine,
            presentationStreamProvider: {
                XCTFail("consumer generation耗尽不得调用provider")
                return AsyncStream { $0.finish() }
            },
            settings: makeSettings(),
            initialPresentationConsumerGeneration: .max
        )

        model.start()
        try await eventually { await engine.failReturnCount == 1 }

        let safety = fixture.registry.executor.safetyIngress.snapshot
        XCTAssertEqual(safety.failure, .identitySpaceExhausted)
        XCTAssertFalse(safety.outputPermitPresent)
        XCTAssertFalse(safety.readinessOpen)
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.poisoned)
        XCTAssertEqual(context.disposition, .releaseAfterTeardown)
        XCTAssertEqual(context.owner?.identity, original.terminalOwner)
        XCTAssertEqual(fixture.registry.cleanupReservationSnapshot()?.ticket, original.ticket)
        try await eventually { backend.retirementSnapshot.count == 1 }
        XCTAssertEqual(backend.retirementSnapshot.count, 1)

        backend.confirmStop()
        await model.stop()
    }

    func testLateSubscriptionAfterFirstPlayAudioFailureRetiresPresentationConsumerAtEOF() async throws {
        let fixture = try PlaybackControllerTestFixture()
        fixture.sdk.activateError = NSError(
            domain: "FullScreenPlayerViewModelTests.AudioSession",
            code: -10
        )
        let providerGate = ViewModelAsyncGate()
        let model = FullScreenPlayerViewModel(
            request: fixture.request,
            engine: fixture.controller,
            presentationController: fixture.controller,
            presentationStreamProvider: {
                await providerGate.wait()
                return try await fixture.controller.presentations()
            },
            settings: makeSettings()
        )

        model.start()
        try await eventually {
            if case .failed = model.state { return true }
            return false
        }
        try await eventually { await providerGate.hasWaiter }
        // 让 producer 的失败终态确定先于首次 presentation subscription。
        for _ in 0..<50 { await Task.yield() }
        await providerGate.open()

        try await eventually {
            !model.presentationConsumerIsActiveForTesting
        }
        XCTAssertNil(model.presentation)
        XCTAssertNil(model.presentationMountOwnership)
        await model.stop()
    }

    func testStopReleasesViewModelAndMountWhenPresentationProviderNeverReturns() async throws {
        let provider = ViewModelNonCooperativePresentationProvider()
        let engine = ControlledViewModelPlaybackEngine()
        var mount: PlaybackPresentationHostMount? = PlaybackPresentationHostMount()
        var model: FullScreenPlayerViewModel? = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { await provider.stream() },
            presentationMount: mount,
            settings: makeSettings()
        )
        weak let weakModel = model
        weak let weakMount = mount

        model?.start()
        try await eventually { await provider.callCount == 1 }
        await model?.stop()
        let callCountAtStop = await provider.callCount
        let activeCallsAtStop = await provider.activeCalls
        let peakCallsAtStop = await provider.peakConcurrentCalls
        XCTAssertEqual(callCountAtStop, 1, "stop 不得为非合作 provider 再建第二条尾部")
        XCTAssertEqual(activeCallsAtStop, 1, "最多只允许原 provider 调用尾仍在等待")
        XCTAssertEqual(peakCallsAtStop, 1)

        model = nil
        mount = nil
        for _ in 0..<50 { await Task.yield() }

        XCTAssertNil(weakModel, "被取消的 provider 尾不得继续强持有 ViewModel")
        XCTAssertNil(weakMount, "ViewModel 释放后不得由 consumer 尾继续强持有 mount")

        // 失败断言之后也要释放测试 continuation，避免污染同进程后续用例。
        await provider.releaseFirstCall()
    }

    func testStopStartsEngineCleanupWithoutWaitingForPresentationStreamToFinish() async throws {
        let stopGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(stopGate: stopGate)
        let source = ViewModelManualPresentationStream()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { source.stream },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.playCount == 1 }

        let stop = Task { await model.stop() }
        try await eventually { await stopGate.hasWaiter }

        XCTAssertFalse(source.isFinished)
        await stopGate.open()
        await stop.value
    }

    func testRetryRetiresPredecessorSubscriptionBeforePublishingOrSubscribingSuccessor() async throws {
        let allocator = PlaybackIdentityAllocator()
        let relay = PlaybackPresentationRelay(allocator: allocator)
        let first = identifiedPresentation(nonce: 21, kind: .sampleBuffer)
        let second = identifiedPresentation(nonce: 22, kind: .avPlayer)
        try relay.replace(with: first)
        let engine = PresentationRetirementOrderingEngine(relay: relay, successor: second)
        let mount = PlaybackPresentationHostMount()
        let host = PlaybackPresentationHostController()
        host.loadViewIfNeeded()
        mount.connect(to: host)
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { try await engine.presentations() },
            presentationMount: mount,
            settings: makeSettings()
        )

        model.start()
        try await eventually { host.mountedIdentity == first.identity }
        let firstOwner = try XCTUnwrap(model.presentationMountOwnership)
        await engine.emit(.failed(retryableFailure()))
        try await eventually {
            if case .failed = model.state { return true }
            return false
        }
        model.retry()
        try await eventually {
            host.mountedIdentity == second.identity &&
                model.presentationMountOwnership?.subscriptionGeneration !=
                    firstOwner.subscriptionGeneration
        }
        let retiredBeforePublish = await engine.predecessorSubscriptionRetiredBeforeSuccessorPublish
        let retiredBeforeSubscribe = await engine.predecessorSubscriptionRetiredBeforeSuccessorSubscription
        XCTAssertTrue(retiredBeforePublish, "G1 active subscription必须先退休，才允许发布G2目标")
        XCTAssertTrue(retiredBeforeSubscribe, "G1 continuation/buffer authority必须先退出，才允许取得G2 stream")
        await model.stop()
    }
}
