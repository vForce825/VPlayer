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

final class AVPlayerNaturalEndVerificationTests: AVPlayerItemCoordinatorTestCase {
    func testPendingNaturalEndCancelsProgressPollingWithoutReplacement() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let live = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
            progressClock: clock)
        let owner = Task21OwnedTestHarness(live, resourceBaseline: baseline)
        addTeardownBlock { try await owner.tearDown() }
        live.driver.observedPlaybackTime = Task21Fixtures.time(0)
        _ = try await live.prepare()
        _ = try await live.activate()
        live.driver.observedPlaybackTime = Task21Fixtures.time(1)
        let firstReads = live.driver.playbackTimeReadCount
        clock.advance(nanoseconds: 250_000_000)
        try await awaitWatchdogSample(live, after: firstReads)
        live.driver.pendingNaturalEndVerification = true
        live.driver.emitTimeControlStatus(.paused)
        let scheduler = try XCTUnwrap(live.progressScheduler)
        let identity = try XCTUnwrap(scheduler.hlsProgressIdentitySnapshot())
        live.coordinator.hlsProgressDeadlineFired(identity: identity)
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(live.coordinator.stopTaskCount, 0,
            "Native endpoint verification owns completion; it must not become a stall replacement")
        XCTAssertNil(scheduler.hlsProgressIdentitySnapshot())
    }

    func testAACEndpointReceiptRequiresSameWriterProofPlaylistHTTPBackingAndEffectiveEnd()
        async throws {
        let fixture = try await Task21RealIntegrationFixture.make()
        let owner = Task21RealIntegrationFixture.Owner(fixture)
        addTeardownBlock { try await owner.tearDown() }
        try await fixture.validateEndpointThroughCompletedSocketBodies()
        XCTAssertThrowsError(try fixture.validateEndpoint(),
                             "writer terminal authority 只能消费一次")
    }

    /// Validates native HLS transport EOS and the original one-shot authority.
    /// Exact AAC output extent/content and served-trim mutation sensitivity remain
    /// separate, unverified acceptance requirements; item clocks cannot prove them.
    func testRealAVPlayerLoopbackReachesNaturalEOSWithOriginalEndpointAuthorityAndRejectsReplay() async throws {
        try await withFinalEOSFixture { fixture in
            let prepared = try await fixture.prepare()
            let physicalItem = try XCTUnwrap(fixture.player.currentItem)
            let originalWriter = fixture.writerBinding
            let originalAuthority = fixture.endpointAuthorityIdentity
            let expectedItemEndpoint = try fixture.endpointItemTime
            let result = try await fixture.playToEnd()
            let observation = try XCTUnwrap(fixture.naturalEndObservation)
            let stableItemClock = try XCTUnwrap(observation.stableCurrentTime)

            XCTAssertTrue(result.didReachStableEnd,
                          "The original AVPlayer item must reach genuine EOS with stable native clock reads")
            XCTAssertTrue(fixture.player.currentItem === physicalItem)
            XCTAssertEqual(observation.item, prepared.item)
            XCTAssertEqual(fixture.writerBinding, originalWriter)
            XCTAssertEqual(fixture.endpointAuthorityIdentity, originalAuthority)
            XCTAssertEqual(observation.expectedEndpoint, expectedItemEndpoint)
            XCTAssertEqual(observation.constrainedEndpoint, expectedItemEndpoint)
            XCTAssertEqual(try ExactMediaTime(physicalItem.forwardPlaybackEndTime), expectedItemEndpoint,
                           "The installed transport constraint must remain the exact original mapped endpoint")
            XCTAssertEqual(observation.firstCurrentTime, stableItemClock)
            XCTAssertEqual(fixture.player.rate, 0)
            XCTAssertEqual(fixture.player.timeControlStatus, .paused)
            XCTAssertGreaterThan(fixture.acceptedGETs.playlistCount, 0)
            XCTAssertGreaterThan(fixture.acceptedGETs.initializationCount, 0)
            XCTAssertGreaterThan(fixture.acceptedGETs.mediaCount, 0)
            // PlaybackResult.presentedEnd is a legacy name for the sampled item
            // clock. Retain both values as diagnostics, never compare them as PCM.
            print("HLS_TRANSPORT_EOS stableItemClock=\(result.presentedEnd) "
                + "expectedItemEndpoint=\(result.endpointEnd) "
                + "exactAACOutputVerified=false servedTrimMutationsVerified=false")
            XCTAssertThrowsError(try fixture.validateEndpoint(),
                                 "The original production-consumed endpoint authority must reject replay") { error in
                XCTAssertEqual(error as? AVPlayerAACEndpointValidationFailure, .authorityAlreadyConsumed)
            }
        }
    }

    func testRealAVPlayerEOSStabilizesAtAACEffectiveEndpoint() async throws {
        try await withFinalEOSFixture { fixture in
            let result = try await fixture.playToEnd()
            XCTAssertTrue(result.didReachStableEnd,
                          "crossing currentTime 不能替代 AVPlayer EOS 与稳定最终时间")
            XCTAssertGreaterThanOrEqual(result.presentedEnd, result.endpointEnd,
                                        "系统可在有效 N 之后、物理 Q 附近才报告自然结束")
            XCTAssertEqual(fixture.naturalEndObservation?.constrainedEndpoint,
                           try fixture.endpointItemTime,
                           "精确 endpoint 必须来自同一 item 冻结的 forwardPlaybackEndTime")
        }
    }

    func testAACParticipantsRequireWriterEndpointAuthorityWhileExplicitNonAACMayProceed()
        async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let missingOwner: Task21OwnedTestHarness
        do {
            let missingAACAuthority = try await Task21Harness(requiresAACEndpointAuthority: true)
            missingOwner = Task21OwnedTestHarness(missingAACAuthority, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await missingOwner.tearDown() }
            await XCTAssertThrowsErrorAsync(try await missingAACAuthority.prepare(),
                                            "每个 AAC participant 都必须绑定 Task17 endpoint authority")
            XCTAssertEqual(missingAACAuthority.driver.prerollCallCount, 0)
        }
        try await missingOwner.tearDown()

        let multipleOwner: Task21OwnedTestHarness
        do {
            let multiple = try await Task21Harness(additionalUnboundAACRendition: .init(rawValue: 202))
            multipleOwner = Task21OwnedTestHarness(multiple, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await multipleOwner.tearDown() }
            await XCTAssertThrowsErrorAsync(try await multiple.prepare(),
                "任一 AAC participant 缺少强类型 writer terminal binding 都必须在 install/prepare 前拒绝")
            XCTAssertEqual(multiple.driver.prerollCallCount, 0)
        }
        try await multipleOwner.tearDown()

        let liveOwner: Task21OwnedTestHarness
        do {
            let live = try await Task21Harness()
            liveOwner = Task21OwnedTestHarness(live, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await liveOwner.tearDown() }
            _ = try await live.prepare()
            XCTAssertEqual(live.coordinator.phase, .prepared,
                           "live writer 尚未 finished 时应凭 issuer binding 启动，不能提前索取 final receipt")
        }
        try await liveOwner.tearDown()

        let nonAACOwner: Task21OwnedTestHarness
        do {
            let explicitlyNonAAC = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
            nonAACOwner = Task21OwnedTestHarness(explicitlyNonAAC, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await nonAACOwner.tearDown() }
            _ = try await explicitlyNonAAC.prepare()
            XCTAssertEqual(explicitlyNonAAC.coordinator.phase, .prepared,
                           "只有声明为非 AAC 的 participant 才可省略 AAC authority")
        }
        try await nonAACOwner.tearDown()
    }

    func testNaturalEOSRecordsStableCurrentTimeWithoutSeekingAndValidatesServedTrimMutationTable()
        async throws {
        let callbackBaseline = AVPlayerSDKCallbackLease.occupiedCount
        let player = AVPlayer()
        let driver = try SystemAVPlayerDriver.make(player: player)
        let identity = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_001),
            itemGeneration: 1
        )
        try driver.install(url: URL(string: "http://127.0.0.1:1/eos.m3u8")!,
                           identity: identity)
        defer {
            driver.replaceCurrentItemWithNil(item: identity)
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline,
                "the test must unregister the actual endpoint callback before its next native owner")
        }
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 48_000),
                          toleranceBefore: .zero, toleranceAfter: .zero)
        let before = CMTimeGetSeconds(player.currentTime())
        try driver.constrainPlaybackEnd(to: Task21Fixtures.time(2), item: identity)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: player.currentItem)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let after = CMTimeGetSeconds(player.currentTime())

        XCTAssertEqual(after, before, accuracy: Task21Fixtures.oneSample,
                       "自然 EOS 观察只能记录稳定 currentTime，不能 seek 到预期端点")
        XCTAssertNotEqual(after, 2, accuracy: Task21Fixtures.oneSample,
                          "served trim 的期望值不能改写 AVPlayer timebase")
    }

    func testNaturalEOSUsesStableDirectReadsWithoutSeekAndRejectsServedTrimMutations()
        async throws {
        for (ordinal, expected) in [
            Task21Fixtures.time(1),
            ExactMediaTime(value: 47_999, timescale: 48_000),
            ExactMediaTime(value: 48_001, timescale: 48_000),
        ].enumerated() {
            let player = AVPlayer()
            let scheduler = FinalManualAVPlayerDeadlineScheduler()
            let driver = try SystemAVPlayerDriver.make(player: player, deadlineScheduler: scheduler)
            let item = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                    outputNonce: UInt64(23_100 + ordinal)),
                itemGeneration: 1)
            try driver.install(url: URL(string: "http://127.0.0.1:1/review3-eos.m3u8")!,
                               identity: item)
            let before = player.currentTime()
            try driver.constrainPlaybackEnd(to: expected, item: item)
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                            object: player.currentItem)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            _ = scheduler.fireNext()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }

            XCTAssertEqual(player.currentTime(), before,
                           "EOS 验真只能做同 item direct read，不能 seek 或改写 currentTime")
            XCTAssertNil(driver.naturalEndObservation?.stableCurrentTime,
                         "trim 删除、±1 sample 或提前非最终 buffer 与 authority 不符时必须失败闭合")
            driver.replaceCurrentItemWithNil(item: item)
        }
    }

    func testStorageOwnedEOSDeadlineSharesTimerAndStopRevokesPendingDelivery() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        _ = try await harness.activate()
        let invocation = try XCTUnwrap(harness.driver.lastPositiveRateInvocation)
        let clock = try XCTUnwrap(harness.graph.registry.clock as? ManualPlaybackClock)
        let scheduler = PlaybackDeadlineScheduler(registry: harness.graph.registry)
        let receiver = FinalNaturalEndDeadlineReceiver()
        let installationCount = clock.deadlineTimerHandlerInstallationCount
        let first = UUID()
        XCTAssertTrue(scheduler.armNaturalEnd(invocation: invocation, item: harness.item,
            identity: first, receiver: receiver))
        XCTAssertFalse(scheduler.armNaturalEnd(invocation: invocation, item: harness.item,
            identity: UUID(), receiver: receiver))
        clock.advance(nanoseconds: 100_000_000)
        harness.graph.registry.executor.sync {}
        XCTAssertEqual(receiver.identities, [first])
        scheduler.cancelNaturalEnd(first)
        let canceled = UUID()
        XCTAssertTrue(scheduler.armNaturalEnd(invocation: invocation, item: harness.item,
            identity: canceled, receiver: receiver))
        _ = try await harness.stop()
        clock.advance(nanoseconds: 100_000_000)
        harness.graph.registry.executor.sync {}
        XCTAssertEqual(receiver.identities, [first], "stop已撤销的原interval不能投递EOS")
        XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, installationCount)
    }

    func testStorageEOSAndOriginalPlaybackDeadlineAtSameInstantRespectBothOrders() async throws {
        for deadlineFirst in [false, true] {
            let harness = try await Task21Harness()
            _ = try await harness.prepare()
            _ = try await harness.activate()
            let registry = harness.graph.registry
            let invocation = try XCTUnwrap(harness.driver.lastPositiveRateInvocation)
            let clock = try XCTUnwrap(registry.clock as? ManualPlaybackClock)
            let parentTicket = try XCTUnwrap(registry.outputResourceContextSnapshot()?.parentDeadline)
            let parent: PlaybackProgressBudgetTicket
            switch parentTicket {
            case .coldStart(let value), .outputRecovery(let value): parent = value
            }
            let running = try XCTUnwrap(parent.runningSince)
            let arm = try XCTUnwrap(registry.playbackOperationDeadlineArmSnapshot())
            let deadline = running + parent.cap - parent.accumulatedEffectiveTime
            let scheduler = PlaybackDeadlineScheduler(registry: registry)
            scheduler.armPlaybackOperation(arm)
            clock.set(deadline - 100_000_000)
            registry.executor.sync {}
            let receiver = FinalNaturalEndDeadlineReceiver()
            let identity = UUID()
            let timerCount = clock.deadlineTimerHandlerInstallationCount
            XCTAssertTrue(scheduler.armNaturalEnd(invocation: invocation, item: harness.item,
                identity: identity, receiver: receiver))
            XCTAssertEqual(scheduler.playbackOperationArmSnapshot(), arm,
                "EOS不得覆盖原playbackOperation票及绝对deadline")
            registry.executor.sync {
                clock.set(deadline)
                if deadlineFirst {
                    _ = registry.executor.performPlaybackBudget(.playbackOperationTimer(arm))
                }
            }
            // 每次timer事件只出队一票；两个队列屏障覆盖同刻两张票的实际投递。
            registry.executor.sync {}
            registry.executor.sync {}
            XCTAssertEqual(receiver.identities, deadlineFirst ? [] : [identity])
            XCTAssertTrue(registry.outputResourceContextSnapshot()?.poisoned == true)
            XCTAssertFalse(invocation.revalidateCurrentAuthority())
            XCTAssertFalse(scheduler.armNaturalEnd(invocation: invocation, item: harness.item,
                identity: UUID(), receiver: receiver))
            XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, timerCount)
            XCTAssertEqual(harness.driver.playCallCount, 1, "EOS没有新增正rate授权")
        }
    }

    func testStorageSystemEOSPublicationAndStopRaceNeverPublishAfterClose() async throws {
        AVPlayerSDKCallbackLease.setDiagnosticsEnabled(true)
        defer { AVPlayerSDKCallbackLease.setDiagnosticsEnabled(false) }
        for stopFirst in [true, false] {
            try await withFinalEOSFixture { fixture in
                try await fixture.verifyStopRacingNaturalEndPublication(stopFirst: stopFirst)
            }
        }
    }

    func testNativeEndpointFirstReadSurvivesLaterPausedRelayAndRejectsChangedSecondRead()
        async throws {
        try await withFinalEOSFixture { fixture in
            try await fixture.verifyEndpointReadAcrossLaterPausedRelay()
        }
    }

    func testNativeEndpointFirstReadSurvivesCoalescedPausedRelayAndRejectsChangedSecondRead()
        async throws {
        try await withFinalEOSFixture { fixture in
            try await fixture.verifyEndpointReadAcrossLaterPausedRelay(coalescedPause: true)
        }
    }

    func testNativeCoalescedCurrentAccessFaultWinsOverEndpointAndPausedRelay() async throws {
        try await withFinalEOSFixture { fixture in
            try await fixture.verifyCoalescedAccessFaultBeforeEndpoint()
        }
    }

    func testNativeUnexpectedPauseWithoutEndpointNotificationStillRetires() async throws {
        try await withFinalEOSFixture { fixture in
            try await fixture.verifyUnexpectedPauseWithoutEndpointNotification()
        }
    }

    func testNativeCurrentItemAccessFaultCancelsPendingEndpointVerification() async throws {
        let callbackBaseline = AVPlayerSDKCallbackLease.occupiedCount
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let applicationBaseline = HLSDeliveryApplicationChargeLedger.shared.chargedBytes
        try await withFinalEOSFixture { fixture in
            try await fixture.verifyAccessFaultWhileEndpointReadIsPending()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline
               || PlaybackResourceContextLedger.shared.chargedBytes != resourceBaseline
               || HLSDeliveryApplicationChargeLedger.shared.chargedBytes != applicationBaseline),
              ContinuousClock.now < deadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline)
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, resourceBaseline)
        XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, applicationBaseline)
    }

    func testLiveAACRequiresWriterIssuedRetainedTerminalBindingAndInstallsEOSConstraintAfterFinish()
        async throws {
        let driver = Task21FakeDriver()
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                outputNonce: 41_200),
            itemGeneration: 19)
        let pending = try await Task21RealAACSeed.makePending(
            outputLifecycleEpoch: item.outputLifecycleEpoch)
        let terminalBinding = try pending.terminalBinding
        XCTAssertNil(terminalBinding.endpointAuthority,
                     "真实 writer finish 前固定 terminal 槽必须保持 pending")
        let http = try await FinalWriterTerminalHTTPFixture.start(
            pending: pending, item: item)
        defer { http.shutdown() }
        XCTAssertEqual(http.bundle.request.publicationSequence,
                       try XCTUnwrap(http.publication.publisher.visible).publicationSequence + 1)
        XCTAssertNil(http.bundle.request.audioParticipants.first?.renditionBinding)
        XCTAssertNil(try http.server.completedDirectPreparationRequest(
            replacing: http.bundle.request, source: http.bundle.evidenceSource),
            "The authenticated future terminal reservation must wait, not throw staleIdentity or adopt a prefix")
        let coordinator = try AVPlayerItemCoordinator(
            driver: driver, evidenceSource: http.bundle.evidenceSource)
        try coordinator.install(http.bundle.request)
        let completion = FinalLockedFlag()
        let outcome = FinalLockedValue<Result<Void, Error>>()
        let preparation = Task { @MainActor in
            defer { completion.set() }
            do {
                let prepared = try await coordinator.prepareCurrentItem()
                outcome.value = .success(())
                return prepared
            } catch {
                outcome.value = .failure(error)
                throw error
            }
        }
        defer { preparation.cancel() }
        let primingDeadline = ContinuousClock.now.advanced(by: .milliseconds(550))
        while driver.primeMediaCallCount == 0, !completion.value,
              ContinuousClock.now < primingDeadline {
            await Task.yield()
        }
        XCTAssertEqual(driver.primeMediaCallCount, 1)
        XCTAssertFalse(completion.value,
                       "pending writer 的 prepare 必须继续等待，不能提前成功或失败；outcome=\(String(describing: outcome.value))")
        XCTAssertEqual(driver.prerollCallCount, 0,
                       "writer 未 finish/HTTP 未复核前不得进入 preroll")
        XCTAssertNil(driver.constrainedPlaybackEnd,
                     "pending writer 可以 prepare，但未 terminal 前不能安装 EOS constraint")

        let finished = try await http.finishWriter()
        XCTAssertNil(terminalBinding.endpointAuthority,
                     "writer terminal 与 endpoint authority 封存必须是两个可验证阶段")
        let seed = try finished.sealEndpoint()
        try await http.publishNaturalEnd(seed: seed)
        let endpoint = seed.endpoint
        XCTAssertEqual(endpoint.sampleRate, 48_000)
        XCTAssertEqual(endpoint.totalDecodedFrames, 387_072,
                       "Q 必须来自真实 encoder 解码帧总数")
        XCTAssertEqual(endpoint.leadingFrames, 2_112)
        XCTAssertEqual(endpoint.realSampleCount, 384_000)
        XCTAssertEqual(endpoint.trailingFrames, 960)
        XCTAssertEqual(endpoint.totalDecodedFrames,
                       endpoint.leadingFrames + endpoint.realSampleCount
                           + endpoint.trailingFrames,
                       "writer authority 必须精确冻结 Q=L+N+P")
        XCTAssertEqual(endpoint.inputPhysicalBase,
                       ExactMediaTime(value: 480_000 - 2_112, timescale: 48_000))
        XCTAssertEqual(endpoint.inputEffectiveBase,
                       ExactMediaTime(value: 10, timescale: 1))
        XCTAssertEqual(endpoint.writtenPhysicalBase, endpoint.inputPhysicalBase)
        XCTAssertEqual(endpoint.writtenEffectiveBase,
                       ExactMediaTime(value: 10, timescale: 1))
        XCTAssertEqual(endpoint.lastEffectiveEnd,
                       ExactMediaTime(value: 18, timescale: 1))
        XCTAssertEqual(endpoint.terminalPhysicalEnd,
                       ExactMediaTime(value: 18 * 48_000 + 960, timescale: 48_000))
        XCTAssertEqual(endpoint.firstMedia, seed.endpointAuthority.media.first)
        XCTAssertEqual(endpoint.terminalMedia, seed.endpointAuthority.media.last)
        XCTAssertEqual(endpoint.terminalLogicalSequence,
                       endpoint.terminalMedia.key.logicalSequence)
        XCTAssertTrue(terminalBinding.endpointAuthority === seed.endpointAuthority,
                      "私有 writer issuer 必须只封存同一固定槽 authority")
        XCTAssertFalse(completion.value,
                       "writer terminal 已到但 HTTP terminal tail 未验真时 prepare 仍必须等待；outcome=\(String(describing: outcome.value))")
        try await http.serveCompletedPublication()
        _ = try await coordinatorAwaitCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
            completion.value
        }
        XCTAssertTrue(completion.value,
                      "固定槽 terminal 通知、HTTP 复核与 endpoint 安装后 prepare 才能恢复")
        guard completion.value else {
            let history = http.server.preparationHistoryFactCounts
            let selection = http.server.currentAudioSelectionCapability(
                itemGeneration: item.itemGeneration,
                publicationSequence: http.publicationSequence)
            print("TASK21_FINAL_AAC_PREPARE_FAILURE phase=\(coordinator.phase) "
                + "publication=\(http.publicationSequence) selection=\(selection != nil) "
                + "authorities=\(history.authorities) resources=\(history.resources) "
                + "selections=\(history.selections) "
                + "history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
            preparation.cancel()
            _ = try? await preparation.value
            return
        }
        let prepared = try await preparation.value
        XCTAssertEqual(prepared.item, item,
                       "恢复的 prepare 必须返回同一个 item 的 PreparedPlayheadIdentity")
        let expectedItemEnd = try prepared.identity.timelineMappingAuthority
            .playerItemTime(for: seed.endpoint.lastEffectiveEnd)
        XCTAssertEqual(driver.constrainedPlaybackEnd, expectedItemEnd,
                       "HTTP backing 验真后 coordinator 才能安装真实 AAC EOS constraint")

        http.shutdown()
        // 单独使用一份真实 writer/server authority 证明：server 已有 selection 时，
        // nil expected identity 必须在 endpoint consume 之前立即 invalid。
        let rejectedItem = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                outputNonce: 41_201),
            itemGeneration: 19)
        let rejectedPending = try await Task21RealAACSeed.makePending(
            outputLifecycleEpoch: rejectedItem.outputLifecycleEpoch)
        let rejectedHTTP = try await FinalWriterTerminalHTTPFixture.start(
            pending: rejectedPending, item: rejectedItem)
        defer { rejectedHTTP.shutdown() }
        let rejectedPublishedRequest = try rejectedHTTP.server.makeAVPlayerPreparationRequest(
            item: rejectedItem, source: rejectedHTTP.bundle.evidenceSource)
        XCTAssertLessThan(rejectedPublishedRequest.publicationSequence,
                          rejectedHTTP.bundle.request.publicationSequence)
        let cancellationDriver = Task21FakeDriver()
        let cancellationCoordinator = try AVPlayerItemCoordinator(
            driver: cancellationDriver, evidenceSource: rejectedHTTP.bundle.evidenceSource)
        try cancellationCoordinator.install(rejectedHTTP.bundle.request)
        let canceledPreparation = Task { @MainActor in
            try await cancellationCoordinator.prepareCurrentItem()
        }
        let cancellationPrimingDeadline = ContinuousClock.now.advanced(by: .milliseconds(550))
        while cancellationDriver.primeMediaCallCount == 0,
              ContinuousClock.now < cancellationPrimingDeadline {
            await Task.yield()
        }
        XCTAssertEqual(cancellationDriver.primeMediaCallCount, 1)
        canceledPreparation.cancel()
        do {
            _ = try await canceledPreparation.value
            XCTFail("Canceling a pending terminal reservation must not produce a prepared item")
        } catch {
            XCTAssertTrue(error is CancellationError,
                          "Pending publication cancellation must join as cancellation, not \(error)")
        }
        XCTAssertEqual(cancellationDriver.prerollCallCount, 0)
        XCTAssertNil(cancellationDriver.constrainedPlaybackEnd)
        let rejectedFinished = try await rejectedHTTP.finishWriter()
        let rejectedSeed = try rejectedFinished.sealEndpoint()
        try await rejectedHTTP.publishNaturalEnd(seed: rejectedSeed)
        try await rejectedHTTP.serveCompletedPublication()
        XCTAssertNotNil(rejectedHTTP.server.currentAudioSelectionCapability(
            itemGeneration: rejectedItem.itemGeneration,
            publicationSequence: rejectedHTTP.publicationSequence))
        XCTAssertNil(try rejectedHTTP.server.completedDirectPreparationRequest(
            replacing: rejectedPublishedRequest, source: rejectedHTTP.bundle.evidenceSource),
            "An already-published terminal-only request must not adopt the completed newer terminal version")
        XCTAssertFalse(rejectedHTTP.bundle.evidenceSource.preparationOwner.completionIsFrozen)
        let rejectedCapability = try XCTUnwrap(
            rejectedHTTP.server.completedPublicationCapability(
                itemURL: rejectedHTTP.bundle.request.itemURL,
                itemGeneration: rejectedItem.itemGeneration,
                publicationSequence: rejectedHTTP.publicationSequence))
        let rejectedEvidence = try XCTUnwrap(
            rejectedHTTP.server.consumeCompletedPublicationCapability(rejectedCapability))
        switch try rejectedHTTP.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: rejectedSeed.endpointAuthority,
            completedPublication: rejectedEvidence,
            itemURL: rejectedHTTP.bundle.request.itemURL,
            item: rejectedItem,
            publicationSequence: rejectedHTTP.publicationSequence,
            expectedSelection: nil) {
        case .invalid:
            break
        case .waitingForSelection, .ready:
            XCTFail("nil-existing selection 必须立即 invalid")
        }
        XCTAssertTrue(rejectedSeed.endpointAuthority.consume(),
                      "invalid selection admission 绝不能提前消费 endpoint authority")
        rejectedHTTP.shutdown()
        // Join any physical main-queue publication/selection deliveries before
        // releasing the canceled coordinator and moving to the next fixture.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testEOSRequiresTwoStableDirectReadsAndRetiresOnTrimMutationTimeoutOrEndpointMismatch()
        async throws {
        // 并发阶段只预热不可变的压缩 bytes/format/timing。Registry graph、writer
        // binding、finish、endpoint seal、publisher、server 与 player 都在每个场景
        // 内 JIT 创建，且每个 writer 从模板重建独立 CMSampleBuffer。
        try await Task21RealAACSeed.warmEncodingTemplate()
        XCTAssertEqual(
            try ExactMediaTime(value: 1, timescale: 1_200_000_000).adding(
                ExactMediaTime(value: 1, timescale: 2_000_000_000)),
            ExactMediaTime(value: 1, timescale: 750_000_000),
            "中间 LCM 超过 Int32、最终可约分的精确时间仍必须可表示")
        XCTAssertEqual(
            try ExactMediaTime(value: Int64.max, timescale: 2).adding(
                ExactMediaTime(value: Int64.max, timescale: 2)),
            ExactMediaTime(value: Int64.max, timescale: 1),
            "中间分子超过 Int64、最终可约分的结果仍必须可表示")
        XCTAssertEqual(
            try ExactMediaTime(value: -1, timescale: 3).adding(
                ExactMediaTime(value: 1, timescale: 6)),
            ExactMediaTime(value: -1, timescale: 6))
        XCTAssertEqual(
            try ExactMediaTime(value: Int64.min, timescale: 1).adding(
                ExactMediaTime(value: 0, timescale: 1)),
            ExactMediaTime(value: Int64.min, timescale: 1))
        XCTAssertEqual(
            try ExactMediaTime(value: -Int64.max, timescale: 2).adding(
                ExactMediaTime(value: -Int64.max, timescale: 2)),
            ExactMediaTime(value: -Int64.max, timescale: 1),
            "负分子的 full-width carry 也必须在最终约分后收窄")
        XCTAssertEqual(
            try ExactMediaTime(value: Int64.min + 1, timescale: 1).subtracting(
                ExactMediaTime(value: 1, timescale: 1)),
            ExactMediaTime(value: Int64.min, timescale: 1))
        XCTAssertEqual(
            try ExactMediaTime(value: 1, timescale: Int32.max).adding(
                ExactMediaTime(value: 1, timescale: Int32.max)),
            ExactMediaTime(value: 2, timescale: Int32.max),
            "相同最大 timescale 不得被误判为 overflow")
        XCTAssertThrowsError(
            try ExactMediaTime(value: Int64.max, timescale: 1).adding(
                ExactMediaTime(value: 1, timescale: 1))
        ) { error in
            XCTAssertEqual(error as? HLSTimelineError, .arithmeticOverflow,
                           "最终分子不可表示时必须继续 fail-closed")
        }
        XCTAssertThrowsError(
            try ExactMediaTime(value: 0, timescale: 1).subtracting(
                ExactMediaTime(value: Int64.min, timescale: 1))
        ) { error in
            XCTAssertEqual(error as? HLSTimelineError, .arithmeticOverflow)
        }
        XCTAssertThrowsError(
            try ExactMediaTime(value: Int64.min, timescale: 1).subtracting(
                ExactMediaTime(value: 1, timescale: 1))
        ) { error in
            XCTAssertEqual(error as? HLSTimelineError, .arithmeticOverflow)
        }
        XCTAssertThrowsError(
            try ExactMediaTime(value: 1, timescale: Int32.max).adding(
                ExactMediaTime(value: 1, timescale: Int32.max - 1))
        ) { error in
            XCTAssertEqual(error as? HLSTimelineError, .arithmeticOverflow,
                           "最终分母仍超过 Int32 时必须继续 fail-closed")
        }
        var writerBindings = Set<FMP4WriterBinding>()
        var endpointIdentities = Set<ObjectIdentifier>()
        func assertIndependentAuthority(_ fixture: Task21RealIntegrationFixture) {
            XCTAssertTrue(writerBindings.insert(fixture.writerBinding).inserted,
                          "六个 EOS 场景必须各自签发独立 writer binding")
            XCTAssertTrue(endpointIdentities.insert(fixture.endpointAuthorityIdentity).inserted,
                          "六个 EOS 场景必须各自签发独立 endpoint authority")
            XCTAssertTrue(fixture.endpointAuthorityRejectsReplay,
                          "prepare 消费 endpoint 后，同一 authority 必须拒绝第二次消费")
        }

        // 此 selector 验证 Driver 的自然 EOS 两次 direct read；夹具不应先被
        // publication naturalEnd 的独立 identity 合同截断。
        do {
            print("FINAL_EOS_SCENARIO begin=success")
            try await withFinalEOSFixture { success in
                assertIndependentAuthority(success)
                let playback = try await success.playToEnd()
                XCTAssertTrue(playback.didReachStableEnd,
                              "正路径必须由真实 AVPlayer 播放到自然 EOS，且通知后播放头保持稳定")
                XCTAssertGreaterThanOrEqual(playback.presentedEnd, playback.endpointEnd,
                                            "系统 currentTime 可稳定越过有效 N，但不能早于 N")
                XCTAssertEqual(success.naturalEndObservation?.expectedEndpoint,
                               try success.endpointItemTime,
                               "driver terminal 必须绑定 writer 映射后的精确 item endpoint")
                XCTAssertEqual(success.naturalEndObservation?.constrainedEndpoint,
                               try success.endpointItemTime,
                               "两次 direct read 中精确不变的是已安装的 forwardPlaybackEndTime")
                XCTAssertNotNil(success.naturalEndObservation?.stableCurrentTime,
                                "系统 EOS 事件后必须完成两次稳定 currentTime direct read")
            }
        }
        // 这里是对已安装 item end constraint 的 ±1 sample 故障注入，用来验证
        // driver fail-closed；Task18 writer trim 本身由 endpoint receipt 的整数合同证明。
        let endpointMutations: [(String, Int64)] = [
            ("endpoint -1 sample", -1),
            ("endpoint +1 sample", 1),
        ]
        for (label, sampleDelta) in endpointMutations {
            print("FINAL_EOS_SCENARIO begin=\(label)")
            try await withFinalEOSFixture { fixture in
                assertIndependentAuthority(fixture)
                try await fixture.activateForFinalEOSProbe()
                let delta = ExactMediaTime(value: sampleDelta, timescale: 48_000)
                let sourceTime = try fixture.endpointSourceTime.adding(delta)
                try await fixture.emitConstrainedEndpointMutation(sourceTime: sourceTime)
                let didRetire = await fixture.waitForRegisteredSuspend()
                XCTAssertTrue(didRetire,
                              "\(label) 必须撤销 permit/publication 并登记 Registry stop")
                XCTAssertEqual(fixture.backendRetireCount, 1,
                               "\(label) 必须由 Registry 单飞 retirement 收敛")
                XCTAssertEqual(fixture.coordinatorPhase, .stopping)
            }
        }

        print("FINAL_EOS_SCENARIO begin=early")
        try await withFinalEOSFixture { early in
            assertIndependentAuthority(early)
            try await early.activateForFinalEOSProbe()
            try await early.emitPrematureFinalEOS(
                sourceTime: early.endpointSourceTime.subtracting(Task21Fixtures.time(0.25)))
            let didRetireEarly = await early.waitForRegisteredSuspend()
            XCTAssertTrue(didRetireEarly,
                          "提前非最终 buffer 必须撤销 permit/publication 并登记 Registry stop")
            XCTAssertEqual(early.backendRetireCount, 1)
            XCTAssertEqual(early.coordinatorPhase, .stopping)
        }

        print("FINAL_EOS_SCENARIO begin=unstable")
        try await withFinalEOSFixture { unstable in
            assertIndependentAuthority(unstable)
            try await unstable.activateForFinalEOSProbe()
            try await unstable.emitUnstableFinalEOS(
                firstSourceTime: unstable.endpointSourceTime.subtracting(
                    Task21Fixtures.time(0.25)),
                secondSourceTime: unstable.endpointSourceTime.subtracting(
                    Task21Fixtures.time(0.125)))
            let didRetireUnstable = await unstable.waitForRegisteredSuspend()
            XCTAssertTrue(didRetireUnstable,
                          "两次 direct read 变化必须撤 publication/permit 并登记 Registry stop")
            XCTAssertEqual(unstable.backendRetireCount, 1)
            XCTAssertEqual(unstable.coordinatorPhase, .stopping)
        }

        print("FINAL_EOS_SCENARIO begin=timedOut")
        try await withFinalEOSFixture { timedOut in
            assertIndependentAuthority(timedOut)
            try await timedOut.activateForFinalEOSProbe()
            try await timedOut.emitTimedOutFinalEOS(sourceTime: timedOut.endpointSourceTime)
            let didRetireTimedOut = await timedOut.waitForRegisteredSuspend()
            XCTAssertTrue(didRetireTimedOut,
                          "稳定读取 deadline 到期仍无同值 second read 时必须撤 publication/permit 并 stop")
            XCTAssertEqual(timedOut.backendRetireCount, 1)
            XCTAssertEqual(timedOut.coordinatorPhase, .stopping)
        }
        XCTAssertEqual(writerBindings.count, 6)
        XCTAssertEqual(endpointIdentities.count, 6)
    }
}
