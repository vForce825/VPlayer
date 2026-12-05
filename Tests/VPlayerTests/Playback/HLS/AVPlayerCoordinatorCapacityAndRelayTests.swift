// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreVideo
import Darwin
import VideoToolbox
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

@MainActor

final class AVPlayerCoordinatorCapacityAndRelayTests: AVPlayerItemCoordinatorTestCase {
    func testTVOS27QueuedLogWakeAndMetricsAliasRetainOriginalAdmission() async throws {
        for keepsMetricsAlias in [false, true] {
            let baseline = PlaybackResourceContextLedger.shared.chargedBytes
            var driver: SystemAVPlayerDriver? = try SystemAVPlayerDriver.make(player: AVPlayer())
            let originalDriver = WeakSystemAVPlayerDriverProbe(driver)
            XCTAssertNotNil(originalDriver.value)
            var metricsAlias: AVPlayerLogSnapshotCache? = driver!.logSnapshotCache
            let item = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_121),
                itemGeneration: 1)
            try driver!.install(url: URL(fileURLWithPath: "/tmp/VPlayer-log-wake-tail.m3u8"), identity: item)
            try driver!.installAccessLogURIObservation(item: item,
                classify: { _ in .unrelated }, handler: { _, _ in })
            driver!.replaceCurrentItemWithNil(item: item)
            driver = nil
            XCTAssertNil(originalDriver.value, "The wake must own escrow without retaining the retired driver")
            if !keepsMetricsAlias { metricsAlias = nil }
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline + 12 * 1_024)
            XCTAssertThrowsError(try SystemAVPlayerDriver.make(),
                "A queued initial log wake must retain the original physical admission")
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            if keepsMetricsAlias {
                XCTAssertNotNil(metricsAlias)
                XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline + 12 * 1_024)
                XCTAssertThrowsError(try SystemAVPlayerDriver.make(),
                    "A retained synchronous-metrics cache still owns its original allocation")
                metricsAlias = nil
            }
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)
            var successor: SystemAVPlayerDriver? = try SystemAVPlayerDriver.make()
            withExtendedLifetime(successor) {}
            successor = nil
        }
    }

    func testPlayerStateFitsCapacityAndStopReusesSuspendSlotWithoutExtraTaskTimerWaiter() async throws {
        XCTAssertLessThanOrEqual(MemoryLayout<AVPlayerItemCoordinatorState>.stride, 2 * 1_024)
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate(); _ = try await harness.stop()
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.coordinator.additionalTaskCount, 0)
        XCTAssertEqual(harness.coordinator.additionalTimerCount, 0)
        XCTAssertEqual(harness.coordinator.additionalWaiterCount, 0)
    }

    func testNativeRegistryRetirementWaitsForOriginalDelayedLogReadBeforeReleasingFixture() async throws {
        let reader = Task21HeldNativeLogReader()
        var fixture: Task21RealIntegrationFixture? = try await .make(
            startupPrefix: true, logReader: reader)
        let owner = Task21RealIntegrationFixture.Owner(try XCTUnwrap(fixture))
        addTeardownBlock {
            await reader.release()
            try await owner.tearDown()
        }
        _ = try await fixture?.prepare()
        let readDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !reader.isHoldingReturn, ContinuousClock.now < readDeadline { await Task.yield() }
        XCTAssertTrue(reader.isHoldingReturn, "The original SDK log read must reach its held return")
        fixture = nil
        let retirement = Task { try await owner.tearDown() }
        defer { reader.release(); retirement.cancel() }
        let confirmationDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !owner.fixtureIsReleased, ContinuousClock.now < confirmationDeadline { await Task.yield() }
        XCTAssertFalse(owner.fixtureIsReleased,
                       "Registry retirement must join the original SDK log callback before releasing its fixture")
        reader.release()
        try await retirement.value
        XCTAssertTrue(owner.cleanRetirementVerified)
    }

    func testStorageConcurrentRegistryStopJoinsOriginalRunnerWhileLeafRejectsReentry() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        _ = try await harness.activate()
        harness.driver.holdDirectPausedRead = true
        let first = Task { try await harness.stop() }
        await harness.driver.waitForPauseCall()
        defer { harness.driver.releaseDirectPausedRead(rate: 0, status: .paused) }
        let invocation = try XCTUnwrap(harness.backend.lastSuspendInvocation)
        let registry = harness.graph.registry
        let ticket = invocation.suspendTicket.task
        let owner = try XCTUnwrap(registry.outputResourceContextSnapshot()?.owner)
        XCTAssertFalse(registry.startOutputSuspendOperation(ticket, owner: owner))
        let joinedOriginalRunner = expectation(description: "第二caller已执行到原runner的await")
        let executor = Task21JoinExecutor(firstJobSuspended: joinedOriginalRunner)
        let second = task21JoinOriginal(registry: registry, ticket: ticket, executor: executor)
        await fulfillment(of: [joinedOriginalRunner], timeout: 2)
        XCTAssertNil(harness.backend.quiescenceReceipt,
            "第二caller已进入join时原runner必须仍未完成，不能只验证终态重放")
        await XCTAssertThrowsErrorAsync(try await harness.coordinator.stop(invocation),
            "执行叶的 in-flight 重入必须拒绝，不能 await 自己或创建私有 waiter")
        harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
        let receipt = try await first.value
        guard case .succeeded = await second.value else { return XCTFail("原join应读同一成功终态") }
        XCTAssertTrue(receipt.identity === harness.backend.quiescenceReceipt?.identity)
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        let replay = try await harness.coordinator.stop(invocation)
        XCTAssertTrue(replay.identity === receipt.identity)
    }

    func testPlayerAuthorizationStateHasCheckedIdentityAndBoundedHeapBackings() async throws {
        let driver = Task21FakeDriver()
        let authorityHarness = try await Task21Harness()
        let evidence = authorityHarness.evidence
        let coordinator = try AVPlayerItemCoordinator(driver: driver, evidenceSource: evidence)
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 21_999)
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: lifecycle,
                                                itemGeneration: 1)
        func request(participantCount: Int) -> AVPlayerItemPreparationRequest {
            .init(itemURL: URL(string: "http://127.0.0.1:49152/capacity.m3u8")!,
                item: item, publicationSequence: 7,
                audioParticipants: (0..<participantCount).map {
                    .init(renditionIdentity: .init(rawValue: UInt64($0 + 1)),
                          codec: .explicitlyNonAAC)
                }, directAudioOnlyRendition: nil)
        }
        // The old helper discarded its `boundaries` argument. Installation owns
        // the participant backing; authenticated timeline boundaries are checked later.
        XCTAssertEqual(AVPlayerItemCoordinator.renditionCapacity, 8)
        XCTAssertThrowsError(try coordinator.install(request(participantCount: 9))) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded)
        }
        XCTAssertNil(coordinator.currentItemIdentity)
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertFalse(driver.operations.contains(.install),
                       "overflow must reject before the physical installation side effect")
        XCTAssertNoThrow(try coordinator.install(request(participantCount: 8)))
        XCTAssertEqual(coordinator.currentItemIdentity, item)
        XCTAssertEqual(driver.currentItemIdentity, item)
        XCTAssertEqual(driver.operations.filter { $0 == .install }.count, 1)
        XCTAssertLessThanOrEqual(coordinator.retainedGraphCapacitySnapshot.applicationChargeableBytes,
                                AVPlayerRetainedGraphCapacityLedger.maximumBytes)
        try await authorityHarness.shutdown()
    }

    func testLoopbackTerminalRenditionConflictAutomaticallyStartsRegistrySingleFlightStopAndReprepare()
        async throws {
        // Both a quiescent suspend and a requiresRetirement result use the same
        // registered runner. Pin each immediately after retirement claim, before
        // its owner validation, so terminal takeover cannot depend on scheduling.
        for requiresRetirement in [false, true] {
            let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
            let applicationBaseline = PlaybackApplicationChargeLedger.shared.chargedBytes
            let owner: Task21OwnedTestHarness
            do {
                let harness = try await Task21Harness()
                owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
                let claimed = expectation(description: "Original replacement retirement claimed")
                let gate = Task21RetirementClaimGate(claimed: claimed)
                harness.backend.retirementClaimGate = gate
                harness.backend.requireRetirementAfterSuccessfulSuspend = requiresRetirement
                harness.backend.allowRetirementCompletion()
                addTeardownBlock { gate.release(); try await owner.tearDown() }
                _ = try await harness.prepare()
                _ = try await harness.activate()
                harness.evidence.completedRenditions.append(.init(rawValue: 202))

                await fulfillment(of: [claimed], timeout: 2)
                let original = try XCTUnwrap(gate.snapshot)
                let registry = harness.graph.registry
                let before = try XCTUnwrap(registry.outputResourceContextSnapshot())
                XCTAssertEqual(harness.coordinator.phase, .stopping)
                XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
                XCTAssertEqual(harness.backend.suspendCallCount, 1)
                XCTAssertEqual(harness.backend.retireCallCount, 0)
                XCTAssertEqual(before.owner, original.owner)
                XCTAssertEqual(before.retirement, original.task)
                XCTAssertEqual(registry.phase(of: original.task), .running)
                let terminal = try XCTUnwrap(harness.graph.coordinator.begin(
                    contextNonce: before.contextNonce, reason: .stop,
                    at: registry.clock.nowNanoseconds, teardown: true))
                XCTAssertNotEqual(terminal, original.owner)
                let adopted = try XCTUnwrap(registry.outputResourceContextSnapshot())
                XCTAssertEqual(adopted.reservation, before.reservation)
                XCTAssertEqual(adopted.retirement, before.retirement)
                XCTAssertEqual(adopted.suspend, before.suspend)
                gate.release()
                let joined = await registry.joinOutputBackendOperation(
                    try XCTUnwrap(before.suspend).task)
                switch joined {
                case .canceled where requiresRetirement: break
                case .failed(.backendPublicationReplacementRejected) where !requiresRetirement: break
                default: XCTFail("The superseded replacement must exit without preparing a successor")
                }
                let returned = try XCTUnwrap(registry.outputResourceContextSnapshot())
                XCTAssertEqual(returned.owner, terminal)
                XCTAssertEqual(returned.contextNonce, adopted.contextNonce)
                XCTAssertEqual(returned.reservation, adopted.reservation)
                XCTAssertEqual(returned.suspend, adopted.suspend)
                XCTAssertEqual(returned.budget, adopted.budget)
                XCTAssertEqual(returned.suspendTimedOut, adopted.suspendTimedOut)
                XCTAssertEqual(returned.suspendConfirmed, adopted.suspendConfirmed)
                XCTAssertEqual(returned.suspendRequiresRetirement, adopted.suspendRequiresRetirement)
                XCTAssertEqual(registry.phase(of: original.task), .queued,
                    "Only the never-invoked retirement claim returns to the terminal owner")
                XCTAssertEqual(harness.backend.retireCallCount, 0)
                let stale = OutputBackendCleanupInvocation(task: original.task,
                    owner: original.owner, contextNonce: original.contextNonce,
                    backend: harness.backend, lifecycle: original.lifecycle, suspendInvocation: nil)
                let rejectedBeforeTerminalClaim = await registry.performOutputRetirement(stale)
                XCTAssertEqual(rejectedBeforeTerminalClaim, .unconfirmed)
                XCTAssertEqual(harness.backend.retireCallCount, 0)
                XCTAssertEqual(registry.phase(of: original.task), .queued)
                let afterReplay = try XCTUnwrap(registry.outputResourceContextSnapshot())
                XCTAssertEqual(afterReplay.owner, returned.owner)
                XCTAssertEqual(afterReplay.contextNonce, returned.contextNonce)
                XCTAssertEqual(afterReplay.retirement, returned.retirement)
                XCTAssertEqual(afterReplay.reservation, returned.reservation)
                XCTAssertEqual(afterReplay.budget, returned.budget)
                XCTAssertEqual(afterReplay.suspend, returned.suspend)
                XCTAssertEqual(afterReplay.retirementConfirmed, returned.retirementConfirmed)
                let receiver = Task21FinalEOSCleanupReceiver(registry: registry,
                    audioLane: harness.graph.lane)
                XCTAssertTrue(registry.startOwnedTerminalCleanup(owner: terminal,
                    receiver: receiver, terminalState: .stopped))
                await registry.joinOwnedTerminalCleanup(session: before.sessionIdentity)
                try receiver.result()

                XCTAssertEqual(gate.claimCount, 1)
                XCTAssertEqual(harness.backend.suspendCallCount, 1)
                XCTAssertEqual(harness.backend.retireCallCount, 1)
                XCTAssertNil(registry.outputResourceContextSnapshot())
                XCTAssertNil(registry.ownedResourceSnapshot())
                XCTAssertNil(registry.cleanupReservationSnapshot())
                XCTAssertNil(harness.coordinator.currentItemIdentity)
                XCTAssertEqual(harness.coordinator.phase, .quiescent)
                let replay = await registry.performOutputRetirement(stale)
                XCTAssertEqual(replay, .unconfirmed)
                XCTAssertEqual(harness.backend.retireCallCount, 1,
                    "A late original invocation must not repeat physical retirement")
                gate.release()
                harness.backend.retirementClaimGate = nil
            }
            try await owner.tearDown()
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline)
            XCTAssertEqual(PlaybackApplicationChargeLedger.shared.chargedBytes, applicationBaseline)
        }
    }

    func testRetirementClaimGateCancellationAndLateReleaseDoNotRetainWaiters() async {
        for cancelBeforeEntry in [false, true] {
            let entered = expectation(description: "Test gate continuation installed")
            let gate = Task21RetirementClaimGate(claimed:
                XCTestExpectation(description: "No registry claim in gate cancellation test"))
            let task = Task {
                if cancelBeforeEntry { withUnsafeCurrentTask { $0?.cancel() } }
                await gate.waitForRelease { entered.fulfill() }
            }
            await fulfillment(of: [entered], timeout: 2)
            task.cancel()
            gate.release()
            gate.release()
            await task.value
            XCTAssertFalse(gate.hasWaiter)
        }
    }

    func testCurrentAuthorityMalformedAccessLogFailsClosedThroughDirectAndInstalledObserver() async throws {
        for installedObserver in [false, true] {
            let harness = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
            _ = try await harness.prepare()
            let invalid = try harness.malformedCurrentAuthorityURL()
            XCTAssertEqual(harness.classifyAccessLog(invalid), .invalidLocalResource,
                           "The negative URL must belong to the genuine current loopback authority")
            for (category, foreign) in try harness.foreignAuthorityURLs() {
                XCTAssertEqual(harness.classifyAccessLog(foreign), .unrelated, category)
                harness.coordinator.observeAccessLogURI(foreign, item: harness.item)
            }
            for (category, local) in try harness.sameOriginInvalidResourceURLs() {
                XCTAssertEqual(harness.classifyAccessLog(local), .invalidLocalResource, category)
            }
            harness.coordinator.observeAccessLogURI(invalid,
                item: Task21Fixtures.staleGenerationItem(from: harness.item))
            XCTAssertEqual(harness.coordinator.phase, .prepared,
                           "A foreign URI or stale item must not fault the current attempt")
            if installedObserver {
                XCTAssertEqual(harness.driver.emitAccessLogURI(invalid), .invalidLocalResource)
            } else {
                harness.coordinator.observeAccessLogURI(invalid, item: harness.item)
            }
            XCTAssertEqual(harness.coordinator.phase, .stopping,
                           "A malformed current-authority resource must revoke readiness")
            XCTAssertEqual(harness.driver.playCallCount, 0)
            harness.coordinator.observeAccessLogURI(invalid, item: harness.item)
            XCTAssertEqual(harness.coordinator.invalidationCount, 1,
                           "Repeated delivery cannot create a second terminal action")
            do {
                _ = try await harness.coordinator.prepareCurrentItem()
                XCTFail("The current item's fault cannot be cleared by preparing it again")
            } catch {
                XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .itemFailed)
            }
            XCTAssertEqual(harness.coordinator.phase, .stopping)
            try await harness.shutdown()
        }
    }

    func testMalformedCurrentAuthorityLogDuringPrepareReportsItemFailureBeforePreroll() async throws {
        let harness = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        let invalid = try harness.malformedCurrentAuthorityURL()
        XCTAssertEqual(harness.classifyAccessLog(invalid), .invalidLocalResource)
        harness.driver.accessLogURIAtFence = (.seek, invalid)
        do {
            _ = try await harness.prepare()
            XCTFail("A real local-resource fault cannot produce a prepared capability")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .itemFailed,
                           "Transport failure must not be reported as a rendition selection change")
        }
        XCTAssertEqual(harness.driver.prerollCallCount, 0)
        XCTAssertEqual(harness.driver.playCallCount, 0)
        try await harness.shutdown()
    }

    func testMalformedCurrentResourceUsesOriginalRuntimeRelayAndOneTerminalCleanupWithoutReprepare()
        async throws {
        try await checkRuntimeLogTerminal(producerFailureFirst: false)
    }

    func testProducerFailureWinsRaceWithMalformedResourceInOriginalAttemptRelay() async throws {
        try await checkRuntimeLogTerminal(producerFailureFirst: true)
    }

    func testProducerFirstWhilePreparingPreservesDiagnosticThroughFailedPrepareCleanup() async throws {
        let attempt = try await checkPreparingLogFirstCause(producerFailureFirst: true)
        attempt.builder.releaseObservedFailure()
        XCTAssertEqual(attempt.builder.metadataChargedBytes, 0)
    }

    func testURIFirstWhilePreparingPreservesDiagnosticThroughFailedPrepareCleanup() async throws {
        let attempt = try await checkPreparingLogFirstCause(producerFailureFirst: false)
        attempt.builder.releaseObservedFailure()
        XCTAssertEqual(attempt.builder.metadataChargedBytes, 0)
    }

    func testRepreparePreservesProducerFirstDiagnosticAfterOwnedReplacementRetirement() async throws {
        try await checkReprepareFirstCause(recordEarlierProducerFailure: true)
    }

    func testReprepareWithoutRecordedFailurePreservesOriginalThrownDiagnostic() async throws {
        try await checkReprepareFirstCause(recordEarlierProducerFailure: false)
    }

    func testClosedIndependentOwnerRelayAndOldItemCannotAffectCurrentPreparation() async throws {
        // Each Registry owns its entire allocator/configuration-generation domain.
        // This case covers closed-relay delivery and exact old-item rejection;
        // nonce-scoped events within one Registry have separate controller coverage.
        let prior = try await checkPreparingLogFirstCause(producerFailureFirst: false)
        defer { prior.builder.releaseObservedFailure() }
        let current = try await checkPreparingLogFirstCause(producerFailureFirst: false, prior: prior)
        XCTAssertNotEqual(prior.ticket, current.ticket)
        XCTAssertNotEqual(prior.item, current.item)
        XCTAssertEqual(prior.builder.eventCount, 0)
        XCTAssertEqual(prior.builder.retireCount, 1)
        prior.builder.releaseObservedFailure()
        current.builder.releaseObservedFailure()
        XCTAssertEqual(prior.builder.metadataChargedBytes, 0)
        XCTAssertEqual(current.builder.metadataChargedBytes, 0)
    }

    func testQueuedCurrentLogFaultBlocksOwnedNativePlayBeforeDeliveryButStaleFaultDoesNot() async throws {
        try await checkQueuedNativeLogAdmission(staleFault: false)
        try await checkQueuedNativeLogAdmission(staleFault: true)
    }

    func testAccessLogURIClassifierV1ClassifiesAndAppliesMatchingConflictingInvalidLocalResource()
        async throws {
        let matching = try await Task21AdvertisedAudioFixture.make()
        addTeardownBlock { try await matching.shutdown() }
        _ = try await matching.coordinator.prepareCurrentItem()
        XCTAssertEqual(matching.coordinator.selectedRenditions, [.init(rawValue: 2)])
        XCTAssertEqual(matching.classify(matching.selectedURL), .matching)
        XCTAssertEqual(matching.classify(matching.alternativeURL), .conflicting,
                       "Both URIs must resolve to real advertised participants in the same publication")
        matching.coordinator.observeAccessLogURI(matching.selectedURL, item: matching.item)
        XCTAssertEqual(matching.coordinator.invalidationCount, 0)
        matching.coordinator.observeAccessLogURI(matching.alternativeURL, item: matching.item)
        XCTAssertEqual(matching.coordinator.phase, .stopping,
                       "同 publication 的冲突 rendition 必须由 classifier 触发失效")
        let lateMalformed = matching.selectedURL.appendingPathComponent("invalid-resource")
        XCTAssertEqual(matching.classify(lateMalformed), .invalidLocalResource)
        matching.coordinator.observeAccessLogURI(lateMalformed, item: matching.item)
        XCTAssertEqual(matching.coordinator.invalidationCount, 1)
        do {
            _ = try await matching.coordinator.prepareCurrentItem()
            XCTFail("A terminal item cannot restart preparation")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .selectionChanged,
                           "After delivery, the first terminal cause is immutable")
        }
        try await matching.shutdown()

        let invalid = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        _ = try await invalid.prepare()
        let malformed = try invalid.malformedCurrentAuthorityURL()
        XCTAssertEqual(invalid.classifyAccessLog(malformed), .invalidLocalResource)
        invalid.coordinator.observeAccessLogURI(malformed, item: invalid.item)
        XCTAssertEqual(invalid.coordinator.phase, .stopping,
                       "无效本地资源必须失败闭合")
        try await invalid.shutdown()
    }

    func testAVParticipantCardinalityTimeoutTaxonomyAndCheckedCountersFailClosed()
        async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let duplicateOwner: Task21OwnedTestHarness
        do {
            let duplicateVideo = try await Task21Harness()
            duplicateOwner = Task21OwnedTestHarness(duplicateVideo, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await duplicateOwner.tearDown() }
            duplicateVideo.evidence.videoParticipantCount = 2
            await XCTAssertThrowsErrorAsync(try await duplicateVideo.prepare(),
                                            "A/V publication 必须恰好一个 video participant")
        }
        try await duplicateOwner.tearDown()

        var failures: [AVPlayerItemCoordinatorFailure?] = []
        for mutation in [Task21PrepareMutation.readyTimeout, .loadedTimeout, .prerollTimeout] {
            let owner: Task21OwnedTestHarness
            do {
                let harness = try await Task21Harness(prepareMutation: mutation)
                owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
                addTeardownBlock { try await owner.tearDown() }
                do { _ = try await harness.prepare(); failures.append(nil) }
                catch { failures.append(error as? AVPlayerItemCoordinatorFailure) }
            }
            try await owner.tearDown()
        }
        XCTAssertEqual(Set(failures.compactMap { $0 }.map(String.init(describing:))).count, 3,
                       "ready、loaded、preroll timeout 必须有准确且互异的分类")

        let exhaustedAllocator = PlaybackIdentityAllocator(
            initialIssuedValue: UInt64.max,
            initialNamespace: .nonce
        )
        let authorityOwner: Task21OwnedTestHarness
        do {
            let authorityHarness = try await Task21Harness(coordinatorAllocator: exhaustedAllocator)
            authorityOwner = Task21OwnedTestHarness(authorityHarness, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await authorityOwner.tearDown() }
            // Keep the genuine request and its original source together. The
            // prepare namespace remains available; only the later playhead
            // nonce allocation is at its checked boundary.
            XCTAssertFalse(exhaustedAllocator.isExhausted)
            await XCTAssertThrowsErrorAsync(try await authorityHarness.prepare()) { error in
                XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .identitySpaceExhausted)
            }
            XCTAssertTrue(exhaustedAllocator.isExhausted,
                          "The real nonce allocator must reach its checked overflow")
            XCTAssertEqual(authorityHarness.driver.readyConnectionStates, [false],
                           "The separate prepare ticket must admit the genuine request")
            XCTAssertNil(authorityHarness.driver.requestedSeekTime)
            XCTAssertEqual(authorityHarness.driver.prerollCallCount, 0)
            XCTAssertEqual(authorityHarness.driver.playCallCount, 0)
        }
        try await authorityOwner.tearDown()
    }

    func testCoordinatorFixedCapacityRejectsBeforeInstallationAndOwnsOneWaiterWithoutTimer()
        async throws {
        let authorityFixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_003),
            audioOnly: true)
        defer { authorityFixture.shutdown() }
        let item = authorityFixture.request.item
        let playhead = try await authorityFixture.makePreparedPlayhead()
        var driver: SystemAVPlayerDriver? = try SystemAVPlayerDriver.make(player: AVPlayer())
        let original = WeakSystemAVPlayerDriverProbe(driver)
        var coordinator: AVPlayerItemCoordinator? = try AVPlayerItemCoordinator(
            driver: XCTUnwrap(driver), evidenceSource: authorityFixture.source)
        defer { driver?.replaceCurrentItemWithNil(item: item) }
        XCTAssertLessThanOrEqual(malloc_size(Unmanaged.passUnretained(
            try XCTUnwrap(coordinator)).toOpaque()), 2_048)
        func request(participantCount: Int) -> AVPlayerItemPreparationRequest {
            .init(itemURL: authorityFixture.request.itemURL, item: item,
                publicationSequence: authorityFixture.request.publicationSequence,
                audioParticipants: (0..<participantCount).map { index in
                    .init(renditionIdentity: .init(rawValue: UInt64(index + 2)),
                          codec: .explicitlyNonAAC)
                }, directAudioOnlyRendition: nil)
        }
        XCTAssertNoThrow(try coordinator?.install(request(participantCount: 8)))
        let overflowDriver = Task21FakeDriver()
        let overflow = try AVPlayerItemCoordinator(driver: overflowDriver,
            evidenceSource: authorityFixture.source)
        XCTAssertThrowsError(try overflow.install(request(participantCount: 9))) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded)
        }
        XCTAssertNil(overflowDriver.currentItemIdentity,
                     "the ninth participant must reject before installing a physical item")
        XCTAssertEqual(coordinator?.additionalTaskCount, 0)
        XCTAssertEqual(coordinator?.additionalTimerCount, 0,
                       "the Registry owns deadlines; the native driver cannot add its own timer")
        XCTAssertThrowsError(try SystemAVPlayerDriver.make()) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded)
        }
        try await driver?.setDisconnectedFromSystemAudio(true, item: item)
        driver?.replaceCurrentItemWithNil(item: item)
        XCTAssertThrowsError(try SystemAVPlayerDriver.make(),
                             "physical retirement does not release a still-owned driver")
        coordinator = nil
        driver = nil
        let releaseDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (original.value != nil || AVPlayerSDKCallbackLease.occupiedCount != 0),
              ContinuousClock.now < releaseDeadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTAssertNil(original.value, "the original physical read and driver owners must finish")
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        let waiting = try SystemAVPlayerDriver.make(player: AVPlayer())
        try waiting.install(url: authorityFixture.request.itemURL, identity: item)
        defer { waiting.replaceCurrentItemWithNil(item: item) }
        // A range beyond this finite fixture cannot become covered before cancellation.
        let requested = try FMP4PresentationRange(start: Task21Fixtures.time(3_600),
                                                  duration: Task21Fixtures.time(3))
        let waiter = Task {
            try await waiting.waitForLoadedTimeRanges(item: item, playhead: playhead,
                                                      covering: ExactMediaInterval(requested))
        }
        let waiterDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while waiting.activeWaiterCount == 0, ContinuousClock.now < waiterDeadline {
            await Task.yield()
        }
        XCTAssertEqual(waiting.activeWaiterCount, 1)
        waiting.replaceCurrentItemWithNil(item: item)
        await XCTAssertThrowsErrorAsync(try await waiter.value) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(waiting.activeWaiterCount, 0)
    }

    func testTimeControlRelayCoalescesBurstIntoOnePendingMainDeliveryAndRevalidatesAuthority()
        async throws {
        let player = AVPlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_004),
            itemGeneration: 1
        )
        try driver.install(url: URL(string: "http://127.0.0.1:1/relay.m3u8")!, identity: item)
        let activation = ActivationEpoch(outputLifecycleEpoch: item.outputLifecycleEpoch,
            audioAdmissionFenceRevision: 1, activationNonce: 1)
        var deliveries = 0
        try driver.installTimeControlStatusRelay(item: item, activation: activation) { _, _, _ in
            deliveries += 1
        }
        Task21TriggerTimeControlKVO(player, count: 256)
        await Task.yield()
        XCTAssertLessThanOrEqual(deliveries, 1,
                                 "事件暴发至多允许一个待执行 MainActor closure")
    }

    func testPreparationTerminalStoresOnlyFixedFailuresAndReplaysOriginalKnownError() async throws {
        let slot = AVPlayerPrepareWaitSlot()
        let known: [AVPlayerFixedPreparationFailure] = [
            .coordinator(.loadedRangeMismatch), .aac(.identityMismatch),
            .timeline(.arithmeticOverflow), .completed(.capacityExceeded),
            .publication(.staleTicket), .cancelled
        ]
        for expected in known {
            let token = try slot.begin(.mapping)
            slot.resolve(.failure(expected.boundaryError), token: token)
            slot.resolve(.failure(AVPlayerItemCoordinatorFailure.itemFailed), token: token)
            do {
                _ = try await withCheckedThrowingContinuation { continuation in
                    slot.install(continuation, token: token)
                }
                XCTFail("固定失败不能变成成功")
            } catch {
                XCTAssertEqual(AVPlayerFixedPreparationFailure(error), expected)
                if expected == .cancelled { XCTAssertTrue(error is CancellationError) }
                XCTAssertFalse(error is AVPlayerFixedPreparationFailure,
                               "throw 边界必须恢复原 known 错误类型，不把内部表示暴露给消费者")
            }
            slot.retire(token)
        }
        let token = try slot.begin(.loaded)
        weak var retainedForeign: NSError?
        autoreleasepool {
            let foreign = NSError(domain: "task21.foreign", code: 7,
                userInfo: [NSLocalizedDescriptionKey: "音频输出首次准备失败",
                           "payload": String(repeating: "x", count: 4096)])
            retainedForeign = foreign
            slot.resolve(.failure(foreign), token: token)
        }
        XCTAssertNil(retainedForeign, "未消费 terminal 不得继续持任意 NSError/userInfo")
        retainedForeign = nil
        do {
            _ = try await withCheckedThrowingContinuation { continuation in
                slot.install(continuation, token: token)
            }
            XCTFail("未知错误必须 fail closed")
        } catch {
            let description = String(reflecting: error)
            XCTAssertTrue(description.contains("task21.foreign"), description)
            XCTAssertTrue(description.contains("7"), description)
            XCTAssertTrue(description.contains("音频输出首次准备失败"), description)
        }
        slot.retire(token)
    }

    func testQueuedHubTailKeepsOriginalDriverAdmissionUntilDeliveryExits() async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let invalid = AVPlayer(playerItem: AVPlayerItem(url: URL(string: "http://127.0.0.1:1/invalid-factory.m3u8")!))
        XCTAssertThrowsError(try SystemAVPlayerDriver.make(player: invalid)) {
            XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .staleIdentity)
        }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline,
                       "driver factory失败必须归还制造前core escrow")
        let player = AVPlayer()
        var driver: SystemAVPlayerDriver? = try SystemAVPlayerDriver.make(player: player)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes,
                       resourceBaseline + 12 * 1_024,
                       "System driver必须在制造AVPlayer/driver/hub/cache前取得12KiB core escrow")
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch:
            AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_399), itemGeneration: 1)
        try driver!.install(url: URL(string: "http://127.0.0.1:1/queued-hub-tail.m3u8")!, identity: item)
        try driver!.constrainPlaybackEnd(to: Task21Fixtures.time(1), item: item)
        for _ in 0..<256 {
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                object: player.currentItem)
        }
        driver!.replaceCurrentItemWithNil(item: item)
        driver = nil
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes,
                       resourceBaseline + 12 * 1_024,
                       "driver销毁后排队hub尾仍须强持同一core charge")
        XCTAssertThrowsError(try SystemAVPlayerDriver.make(),
            "同一MainActor turn尚未出队的原hub尾，不能在driver deinit时释放准入")
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline,
                       "hub最后排队alias退出才可归还core charge")
        let replacement = try SystemAVPlayerDriver.make()
        try replacement.install(url: URL(string: "http://127.0.0.1:1/reused-hub-tail.m3u8")!, identity: item)
        replacement.replaceCurrentItemWithNil(item: item)
        let successor = Task21Fixtures.staleGenerationItem(from: item)
        try replacement.install(url: URL(string: "http://127.0.0.1:1/same-driver-replace.m3u8")!, identity: successor)
        try replacement.constrainPlaybackEnd(to: Task21Fixtures.time(1), item: successor)
        replacement.replaceCurrentItemWithNil(item: successor)
    }

    func testRegistryCancelPropagatesToInstalledPrepareRunnerTask() async throws {
        let harness = try await Task21Harness()
        let gate = Task21PrepareCancellationGate()
        harness.driver.readyCancellationGate = gate
        let source = try XCTUnwrap(
            harness.graph.registry.outputResourceContextSnapshot()?.sourceTask)
        let prepare = Task { try await harness.prepare() }
        while !gate.started { await Task.yield() }

        XCTAssertEqual(harness.driver.readyConnectionStates, [false])
        XCTAssertFalse(harness.driver.systemAudioDisconnected)
        XCTAssertEqual(harness.driver.rate, 0)
        XCTAssertEqual(harness.driver.playCallCount, 0)

        XCTAssertTrue(harness.graph.registry.requestCancel(source))
        for _ in 0..<64 where !gate.cancellationObserved { await Task.yield() }
        let cancellationObserved = gate.cancellationObserved
        if !cancellationObserved { gate.releaseForFailedRED() }
        _ = try? await prepare.value
        let terminal = await harness.graph.registry.joinOutputBackendOperation(source)

        XCTAssertTrue(cancellationObserved,
                      "Registry cancelRequested 必须传播到已经登记的唯一 backend runner Task")
        if case .canceled = terminal {} else {
            XCTFail("被 Registry 取消的 runner join 必须返回 canceled 终态")
        }
        XCTAssertFalse(gate.hasWaiter)
        XCTAssertEqual(harness.driver.currentItemIdentity, harness.item,
                       "Cancellation must retain the installed owner until registered retirement")
        try await harness.shutdown()
        XCTAssertNil(harness.driver.currentItemIdentity)
        XCTAssertTrue(harness.driver.systemAudioDisconnected)
    }

    func testCapacityChargesRetainedGraphAndFifthDeadlineFailsClosed() async throws {
        try await withInstalledDriver(outputNonce: 23_300) { driver, item in
            let player = driver.player
            player.play()
            try driver.constrainPlaybackEnd(to: Task21Fixtures.time(1), item: item)
            for _ in 0..<4 {
                NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                                object: player.currentItem)
            }
            for _ in 0..<8 { await Task.yield() }
            let fifth = Task { try await driver.waitUntilPaused(item: item) }
            for _ in 0..<8 { await Task.yield() }

            XCTAssertEqual(driver.fixedTimerCount, 0)
            XCTAssertEqual(driver.activeWaiterCount, 0,
                           "deadline 第五项必须在返回伪 UUID 前显式 capacityExceeded")
            let failedClosed = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    do { try await fifth.value; return false }
                    catch { return error as? AVPlayerItemCoordinatorFailure == .directPauseNotConfirmed }
                }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(200))
                    return false
                }
                let first = await group.next() ?? false
                fifth.cancel()
                group.cancelAll()
                return first
            }
            XCTAssertTrue(failedClosed, "容量耗尽必须同步返回准确错误，不能留下永久 waiter")
            _ = try? await fifth.value

            let authorityHarness = try await Task21Harness()
            let coordinator = try AVPlayerItemCoordinator(
                driver: Task21FakeDriver(), evidenceSource: authorityHarness.evidence)
            let graphBytes = malloc_size(Unmanaged.passUnretained(coordinator).toOpaque())
            XCTAssertLessThanOrEqual(graphBytes, 2_048,
                                     "完整 retained graph 与所有 backing 必须统一计费")
            try await authorityHarness.shutdown()
        }
    }

    func testRelaySourceReplacementKeepsPhysicalWakeAndRejectsOldUUID() {
        let relay = AVPlayerCoordinatorEventRelay()
        let oldSource: UInt64 = 1
        let newSource: UInt64 = 2
        relay.activate(oldSource)
        XCTAssertTrue(relay.offerPublication(9, sourceIdentity: oldSource))
        relay.activate(newSource)
        XCTAssertEqual(relay.scheduledDeliveryCount, 1,
                       "换源不能抹除仍在队列中的旧物理唤醒")
        for _ in 0..<256 {
            XCTAssertFalse(relay.offerPublication(999, sourceIdentity: oldSource))
            XCTAssertFalse(relay.offerPublication(11, sourceIdentity: newSource),
                           "原唯一唤醒负责新 pending，不得再排第二个 block")
        }
        let delivered = relay.takePublication(resumingQueued: true)
        XCTAssertEqual(delivered?.sourceIdentity, newSource)
        XCTAssertEqual(delivered?.sequence, 11)
        XCTAssertEqual(relay.scheduledDeliveryCount, 0)
        XCTAssertTrue(relay.offerPublication(12, sourceIdentity: newSource))
        relay.activate(3)
        XCTAssertEqual(relay.scheduledDeliveryCount, 1)
        XCTAssertNil(relay.takePublication(resumingQueued: true))
        XCTAssertEqual(relay.scheduledDeliveryCount, 0,
                       "空 pending 出队仍须准确释放原 queued 授权")
    }

    func testRelaySelectionHandoffPreservesInFlightIdentityAndIndependentWake() async throws {
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 53_701),
            audioOnly: true)
        defer { fixture.shutdown() }
        let request = fixture.request
        let selection = try XCTUnwrap(fixture.source.currentAudioSelectionCapability(
            itemURL: request.itemURL, item: request.item,
            publicationSequence: request.publicationSequence))
        let relay = AVPlayerCoordinatorEventRelay()
        let oldSource: UInt64 = 1, newSource: UInt64 = 2
        relay.activate(oldSource)
        XCTAssertTrue(relay.offerSelection(selection, sourceIdentity: oldSource))
        XCTAssertTrue(relay.offerPublication(7, sourceIdentity: oldSource))
        let first = try XCTUnwrap(relay.takeSelection())
        XCTAssertTrue(first.capability === selection)
        XCTAssertEqual(first.sourceIdentity, oldSource)
        XCTAssertEqual(relay.scheduledDeliveryCount, 2,
                       "同步消费 selection 不释放两个独立物理唤醒")
        relay.activate(newSource)
        for _ in 0..<256 {
            XCTAssertFalse(relay.offerSelection(selection, sourceIdentity: oldSource))
            XCTAssertFalse(relay.offerSelection(selection, sourceIdentity: newSource))
        }
        XCTAssertNil(relay.takeSelection(), "旧 selection 在途时不得并行消费后继")
        relay.finishSelection(first.capability)
        let next = try XCTUnwrap(relay.takeSelection(resumingQueued: true))
        XCTAssertTrue(next.capability === selection)
        XCTAssertEqual(next.sourceIdentity, newSource)
        XCTAssertFalse(next.conflicted)
        relay.finishSelection(next.capability)
        XCTAssertEqual(relay.scheduledDeliveryCount, 1)
        XCTAssertNil(relay.takePublication(resumingQueued: true))
        XCTAssertEqual(relay.scheduledDeliveryCount, 0)
        XCTAssertTrue(relay.offerSelection(selection, sourceIdentity: newSource))
        relay.activate(3)
        XCTAssertNil(relay.takeSelection(resumingQueued: true))
        XCTAssertEqual(relay.scheduledDeliveryCount, 0)
    }

    func testQueuedCoordinatorWakeKeepsOriginalDriverAdmissionUntilExit() async throws {
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 53_702),
            audioOnly: true)
        defer { fixture.shutdown() }
        let evidence = Task21FakeEvidenceSource(source: fixture.source,
            publicationSequence: fixture.request.publicationSequence)
        var driver: SystemAVPlayerDriver? = try .make()
        var coordinator: AVPlayerItemCoordinator? = try .init(
            driver: try XCTUnwrap(driver), evidenceSource: evidence)
        weak let original = coordinator
        for _ in 0..<256 { evidence.completedRenditions = [.init(rawValue: 2)] }
        coordinator = nil
        driver = nil
        XCTAssertNotNil(original, "原 queued block 延长 coordinator/driver 域而非弱引用丢尾")
        XCTAssertThrowsError(try SystemAVPlayerDriver.make())
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertNil(original, "长期 source handler 仍 weak，队列退出后不得形成环")
        let successor = try SystemAVPlayerDriver.make()
        withExtendedLifetime(successor) {}
    }

    func testSynchronousPhaseDrainDoesNotReleasePhysicalQueuedWake() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        for ordinal in 0..<256 {
            harness.evidence.completedRenditions = [.init(rawValue: UInt64(202 + ordinal % 2))]
            _ = harness.coordinator.phase
            XCTAssertEqual(harness.coordinator.additionalTaskCount, 1,
                           "同步读取 phase 只消费事实，不得提前归还队列中的物理唤醒")
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(harness.coordinator.additionalTaskCount, 0)
        try await harness.shutdown()
    }

    func testEOSAndPublicationRelaysCoalesceBurstsWithOneOwnedRunner() async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let harness = try await Task21Harness()
        let owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
        addTeardownBlock { try await owner.tearDown() }
        _ = try await harness.prepare()
        for ordinal in 0..<256 {
            harness.evidence.completedRenditions = [
                .init(rawValue: UInt64(202 + ordinal % 2))
            ]
        }

        XCTAssertEqual(harness.coordinator.additionalTaskCount, 1,
                       "publication event 只能唤醒预拥有 drain runner，并准确计一个 pending delivery")
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(harness.coordinator.invalidationCount, 1)
        XCTAssertEqual(harness.coordinator.additionalTaskCount, 0)

        let player = AVPlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_400),
            itemGeneration: 1)
        try driver.install(url: URL(string: "http://127.0.0.1:1/review3-relay.m3u8")!, identity: item)
        try driver.constrainPlaybackEnd(to: Task21Fixtures.time(1), item: item)
        for _ in 0..<256 {
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                            object: player.currentItem)
        }
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(driver.fixedTimerCount, 0,
                       "EOS burst 只复用 Registry timer，driver 不得持有独立 timer")
        driver.replaceCurrentItemWithNil(item: item)
    }

    func testCoordinatorFailsClosedWhenDriverOmitsSafetyCriticalBehavior() async throws {
        let driver = Task21UnsafeDefaultDriver()
        let backend = Task21RegistryBackend()
        let graph = try OutputGraphFixture(backendObject: backend)
        let authorityFixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: graph.lifecycle, audioOnly: false)
        defer { authorityFixture.shutdown() }
        let evidence = Task21FakeEvidenceSource(
            source: authorityFixture.source,
            publicationSequence: authorityFixture.request.publicationSequence)
        let coordinator = try AVPlayerItemCoordinator(
            driver: driver, evidenceSource: evidence,
            backendPublicationReplacementAuthoritySlot:
                backend.backendPublicationReplacementAuthoritySlot)
        backend.attach(coordinator, physicalDriver: driver)
        let item = authorityFixture.request.item
        backend.configure(identity: graph.lifecycle.backendIdentity,
                          itemGeneration: item.itemGeneration)
        try coordinator.install(authorityFixture.request)
        let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(source) else {
            return XCTFail("准备夹具必须成功")
        }
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(
            contextNonce: context.contextNonce))
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))

        if case .succeeded = await graph.registry.joinOutputBackendOperation(activation) {
            XCTFail("缺省 no-op relay/fence/endpoint hook 必须失败闭合")
        }
        XCTAssertEqual(driver.playCallCount, 0)
    }

    func testRetainedGraphAndFourSlotSchedulerEnforceExactCapacityAndExplicitSafetyConformance()
        async throws {
        func objectBytes(_ type: AnyClass) -> Int {
            malloc_good_size(class_getInstanceSize(type))
        }
        XCTAssertEqual(AVPlayerCoordinatorEventRelay.retainedLockObjectBytes,
                       malloc_good_size(class_getInstanceSize(NSLock.self)),
                       "relay必须使用应用直接持有且可公开识别的NSLock对象")
        XCTAssertGreaterThanOrEqual(
            ControlTaskRegistry.ownedControlAllocationReservation.backendAndCleanupRunnerObjects,
            2 * objectBytes(OwnedPlaybackBackendOperation.self)
                + 2 * objectBytes(OwnedPlaybackCleanupTask.self)
                + 2 * objectBytes(ControlTaskRegistry.BackendPublicationReplacementAuthority.self),
            "Registry 原新 replacement authority 交叠必须有真实预留；消费同步复用原 Cell")
        do {
        let rootHarness = try await Task21Harness()
        let rootCoordinator = rootHarness.coordinator
        let rootRoundedBytes = malloc_good_size(
            class_getInstanceSize(type(of: rootCoordinator)))
        let productionReservation = rootCoordinator.retainedGraphCapacitySnapshot
        XCTAssertNil(productionReservation.coordinatorObjectIdentity,
                     "coordinator根已唯一归resource-context，不得重复塞回2KiB HLS state")
        XCTAssertEqual(productionReservation.coordinatorObjectBytes, 0)
        XCTAssertEqual(productionReservation.coordinatorReservationCount, 0)
        XCTAssertLessThanOrEqual(productionReservation.applicationChargeableBytes,
                                 AVPlayerRetainedGraphCapacityLedger.maximumBytes)
        let futureReservation = AVPlayerItemCoordinator
            .retainedGraphFutureReservationSnapshot
        XCTAssertEqual(futureReservation.installedMaximumBranchBytes,
            futureReservation.stopTaskBytes + max(
                futureReservation.positiveRateCapabilityBytes,
                futureReservation.receiptIdentityBytes
                    + futureReservation.retiredFenceBytes),
            "install 必须预留 stop 与真实互斥尾的最大分支，不得重复相加")
        XCTAssertEqual(productionReservation.applicationChargeableBytes,
                       futureReservation.installedMaximumBranchBytes)
        XCTAssertEqual(productionReservation.allocationIdentityCount, 2,
                       "HLS state只保留stop与互斥终态最大分支；资源根由独立context计费")
        let graphAttachment = XCTAttachment(string:
            "coordinatorResourceRoot=\(rootRoundedBytes), installedHLSState="
                + "\(productionReservation.applicationChargeableBytes), identities="
                + "\(productionReservation.allocationIdentityCount), capability="
                + "\(futureReservation.positiveRateCapabilityBytes), stop="
                + "\(futureReservation.stopTaskBytes), receipt="
                + "\(futureReservation.receiptIdentityBytes), fence="
                + "\(futureReservation.retiredFenceBytes), maxFuture="
                + "\(futureReservation.installedMaximumBranchBytes), replacementAuthority="
                + "\(objectBytes(ControlTaskRegistry.BackendPublicationReplacementAuthority.self)), slot="
                + "\(objectBytes(ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot.self)), owned="
                + "\(ControlTaskRegistry.ownedControlAllocationReservation.total)")
        graphAttachment.lifetime = .keepAlways
        add(graphAttachment)
        var rootLedger = AVPlayerRetainedGraphCapacityLedger()
        XCTAssertNoThrow(try rootLedger.reserve(
            allocationIdentity: .nativeBacking(91),
            allocatorRoundedBytes: rootRoundedBytes),
            "独立账本仍须按同一HLS allocation identity去重")
        XCTAssertNoThrow(try rootLedger.reserve(
            allocationIdentity: .nativeBacking(91),
            allocatorRoundedBytes: rootRoundedBytes),
            "同一HLS identity重复出现时必须恰好计费一次")
        XCTAssertEqual(rootLedger.applicationChargeableBytes, rootRoundedBytes)
        XCTAssertLessThanOrEqual(
            malloc_good_size(class_getInstanceSize(OutputPlayerStopTask.self)), 128,
            "stop single-flight 只能保存紧凑 identity 与一个 continuation，不能复制完整 receipt")

        let sideEffectDriver = Task21FakeDriver()
        let sideEffectCoordinator = try AVPlayerItemCoordinator(
            driver: sideEffectDriver, evidenceSource: rootHarness.evidence)
        let oversizedURL = try XCTUnwrap(URL(string:
            "http://127.0.0.1:49152/\(String(repeating: "x", count: 2_049)).m3u8"))
        let oversizedRequest = AVPlayerItemPreparationRequest(
            itemURL: oversizedURL, item: rootHarness.item, publicationSequence: 1,
            audioParticipants: [
                .init(renditionIdentity: .init(rawValue: 2), codec: .explicitlyNonAAC)
            ], directAudioOnlyRendition: nil)
        XCTAssertNoThrow(try sideEffectCoordinator.install(oversizedRequest),
                         "长URL属于resource-context包络，不得继续受2KiB HLS state误拒绝")
        XCTAssertFalse(sideEffectDriver.operations.isEmpty)

        let exactRounded = malloc_good_size(2_048)
        XCTAssertEqual(exactRounded, 2_048,
                       "当前 tvOS allocator 的 2KiB 边界必须精确可表示")
        var exactLedger = AVPlayerRetainedGraphCapacityLedger()
        XCTAssertNoThrow(try exactLedger.reserve(
            allocationIdentity: .nativeBacking(1),
            allocatorRoundedBytes: exactRounded))
        XCTAssertNoThrow(try exactLedger.reserve(
            allocationIdentity: .nativeBacking(1),
            allocatorRoundedBytes: exactRounded),
            "同一实际 backing alias 不得重复计费")
        XCTAssertEqual(exactLedger.applicationChargeableBytes, 2_048)

        let aboveRounded = malloc_good_size(2_049)
        XCTAssertGreaterThan(aboveRounded, 2_048)
        var aboveLedger = AVPlayerRetainedGraphCapacityLedger()
        XCTAssertThrowsError(try aboveLedger.reserve(
            allocationIdentity: .nativeBacking(2),
            allocatorRoundedBytes: aboveRounded)) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure,
                           .capacityExceeded,
                           "allocator-rounded cap+1 必须在 retained graph 准入时拒绝")
        }
        try await rootHarness.shutdown()
        }
        do {
            let harness = try await Task21Harness(
                liveEdge: 7,
                boundaries: (0..<128).map { Double($0) / 48_000.0 })
            _ = try await harness.prepare()
            _ = try await harness.activate()
            let positiveRateInvocation = try XCTUnwrap(
                harness.driver.lastPositiveRateInvocation)
            XCTAssertNotNil(positiveRateInvocation.currentSnapshot,
                            "开放 interval 时必须能从原 Registry 原子读取当前快照")
            _ = try await harness.stop()
            XCTAssertNil(positiveRateInvocation.currentSnapshot,
                         "interval 关闭后快照必须安全失败，不能返回已撤销完整身份或崩溃")
            XCTAssertFalse(positiveRateInvocation.revalidateCurrentAuthority(),
                           "冻结身份只供 stop 验真，不能在 Registry 关闭后复活正 rate 权威")
            let stoppedReservation = harness.coordinator.retainedGraphCapacitySnapshot
            add(XCTAttachment(string:
                "stoppedGraph=\(stoppedReservation.applicationChargeableBytes), identities="
                    + "\(stoppedReservation.allocationIdentityCount)"))
            XCTAssertLessThanOrEqual(
                stoppedReservation.applicationChargeableBytes,
                AVPlayerRetainedGraphCapacityLedger.maximumBytes,
                "stop terminal 与 receipt identity 加入同一本账后仍必须处于2KiB内")
            try await harness.shutdown()
        } catch {
            XCTFail("retained graph 夹具不应阻断后续 scheduler/runner 子场景：\(error)")
        }

        try await verifyFinalSchedulerAndPublicationRunnerCapacity()
    }
}
