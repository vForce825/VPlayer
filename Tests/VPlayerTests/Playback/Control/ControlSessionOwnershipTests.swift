// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFAudio
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class ControlSessionOwnershipTests: XCTestCase {
    func testOldPrepareFailureCleanupCannotPublishIntoNewAdmittedContext() async throws {
        let retirement = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(retirementGate: retirement,
            firstPrepareFailure: .demuxOpen(-717)))
        let first = Task { await fixture.controller.play(fixture.request()) }
        await retirement.waitUntilEntered()
        let original = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot()?.ticket)
        let activationEntered = expectation(description: "新session已建立真实acquisition并进入SDK")
        let activationGate = DispatchSemaphore(value: 0)
        fixture.sdk.lock.withLock {
            fixture.sdk.onActivate = { activationEntered.fulfill(); activationGate.wait() }
        }
        let request = fixture.request()
        let replacement = Task { await fixture.controller.play(request) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if case .coldStart(let value) = fixture.registry.playbackRequestAdmissionSnapshot(),
               value.identity.sessionIdentity.requestID == request.id { return true }
            return false
        }
        XCTAssertEqual(fixture.registry.cleanupReservationSnapshot()?.ticket, original,
            "旧owned cleanup退出前新admission只能等，不能重建第二资源图")
        await retirement.release()
        await fulfillment(of: [activationEntered], timeout: 2)
        await first.value
        let state = await fixture.controller.currentStateForTesting
        XCTAssertEqual(state, .preparing(request), "旧prepare失败不能在await之后覆盖新请求的preparing")
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.sessionIdentity.requestID, request.id)
        XCTAssertNotEqual(fixture.registry.cleanupReservationSnapshot()?.ticket.ownerGroup, original.ownerGroup)
        XCTAssertEqual(fixture.factory.backends.count, 1, "新SDK返回前不允许factory后继")
        fixture.sdk.lock.withLock { fixture.sdk.onActivate = nil }
        activationGate.signal()
        await replacement.value
        XCTAssertEqual(fixture.factory.backends.count, 2)
        XCTAssertEqual(fixture.factory.backends.first?.retirementEpochs.count, 1)
        XCTAssertEqual(fixture.factory.backends.last?.activationCount, 1)
        XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 1)
        await fixture.controller.stop()
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot())
    }

    func testInstalledPauseSuspensionIsHeldByOriginalRecordUntilExternalJoin() async throws {
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(suspensionGate: gate))
        let request = fixture.request()
        await fixture.controller.play(request)
        let finished = PlaybackStreamRecorder<Bool>()
        let pause = Task { await fixture.controller.setPaused(true); finished.append(true) }
        await gate.waitUntilEntered()
        let stop = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
        let record = try XCTUnwrap(controlOwnedRecords(fixture.registry).first { $0.controlTaskTicket == stop.task })
        XCTAssertTrue(controlOwnedRecordHasActiveTask(record), "暂停真实suspend必须在原record内持有Task")
        XCTAssertTrue(finished.snapshot.isEmpty)
        await gate.release()
        await pause.value
        let state = await fixture.controller.currentStateForTesting
        XCTAssertEqual(state, .paused(request))
        XCTAssertNil(fixture.registry.phase(of: stop.task), "外部join确认原Task退出后才能退休暂停record")
        XCTAssertEqual(fixture.factory.outputConcurrency.current, 0)
        await fixture.controller.stop()
    }

    func testPauseCancelsAndJoinsInflightActivationBeforeOneSuspension() async throws {
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(activationCompletionGate: gate))
        let request = fixture.request()
        let play = Task { await fixture.controller.play(request) }
        await gate.waitUntilEntered()
        let activation = try XCTUnwrap(controlOwnedRecords(fixture.registry).first { $0.slot == .activation })
        let backend = try XCTUnwrap(fixture.factory.backends.first)
        XCTAssertEqual(backend.activationCount, 1, "The held async return must follow an actual positive-rate side effect")
        XCTAssertEqual(fixture.factory.outputConcurrency.current, 1)
        let finished = PlaybackStreamRecorder<Bool>()
        let pause = Task { await fixture.controller.setPaused(true); finished.append(true) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if fixture.registry.outputResourceContextSnapshot()?.owner?.reason == .pause { return true }
            return false
        }
        XCTAssertEqual(fixture.registry.phase(of: activation.controlTaskTicket), .cancelRequested,
            "pause先撤销原activation，但不得在真实调用返回前伪造terminal")
        XCTAssertTrue(backend.suspensionEpochs.isEmpty, "原activation返回前不能先suspend再被迟到activate反转")
        XCTAssertTrue(finished.snapshot.isEmpty)
        await gate.release()
        await play.value
        await pause.value
        XCTAssertEqual(backend.activationCount, 1)
        XCTAssertEqual(backend.suspensionEpochs.count, 1)
        XCTAssertEqual(fixture.factory.outputConcurrency.current, 0)
        XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 1)
        let state = await fixture.controller.currentStateForTesting
        XCTAssertEqual(state, .paused(request))
        await fixture.controller.stop()
    }

    func testPauseBeforePositiveRateClaimPreventsActivationAndJoinsBeforeSuspension() async throws {
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(activationGate: gate))
        let request = fixture.request()
        let play = Task { await fixture.controller.play(request) }
        await gate.waitUntilEntered()
        let activation = try XCTUnwrap(controlOwnedRecords(fixture.registry).first { $0.slot == .activation })
        let backend = try XCTUnwrap(fixture.factory.backends.first)
        XCTAssertEqual(backend.activationCount, 0, "This gate is before the physical positive-rate capability is consumed")
        let finished = PlaybackStreamRecorder<Bool>()
        let pause = Task { await fixture.controller.setPaused(true); finished.append(true) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if fixture.registry.outputResourceContextSnapshot()?.owner?.reason == .pause { return true }
            return false
        }
        XCTAssertEqual(fixture.registry.phase(of: activation.controlTaskTicket), .cancelRequested,
            "pause先撤销原activation，但不得在真实调用返回前伪造terminal")
        XCTAssertTrue(backend.suspensionEpochs.isEmpty, "原activation返回前不能先suspend再被迟到activate反转")
        XCTAssertTrue(finished.snapshot.isEmpty)
        await gate.release()
        await play.value
        await pause.value
        XCTAssertEqual(backend.activationCount, 0,
            "The canceled invocation must not execute its later positive-rate side effect")
        XCTAssertEqual(backend.suspensionEpochs.count, 1)
        XCTAssertEqual(fixture.factory.outputConcurrency.current, 0)
        XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 0)
        let state = await fixture.controller.currentStateForTesting
        XCTAssertEqual(state, .paused(request))
        await fixture.controller.stop()
    }

    func testStopAndReplacementJoinTheOriginalPauseSuspensionTail() async throws {
        try await checkStopAndReplacementJoinPauseSuspensionTail(alreadyStarted: false)
    }

    func testStopAndReplacementSupersedeControllerJoiningAlreadyStartedPause() async throws {
        try await checkStopAndReplacementJoinPauseSuspensionTail(alreadyStarted: true)
    }

    private func checkStopAndReplacementJoinPauseSuspensionTail(alreadyStarted: Bool) async throws {
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(suspensionGate: gate))
        await fixture.controller.play(fixture.request())
        if alreadyStarted {
            let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
            let owner = try XCTUnwrap(fixture.registry.beginOutputTransition(
                contextNonce: context.contextNonce, reason: .pause,
                anchorInstant: fixture.registry.clock.nowNanoseconds, teardown: false))
            let suspend = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
            XCTAssertTrue(fixture.registry.startOutputSuspendOperation(suspend.task, owner: owner))
            await gate.waitUntilEntered()
        }
        let pause = Task { await fixture.controller.setPaused(true) }
        await gate.waitUntilEntered()
        if alreadyStarted {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !fixture.registry.executor.safetyIngress.snapshot.userPaused,
                  ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.userPaused,
                "The controller must adopt the pre-existing runner before stronger cleanup arrives")
            // The actor read runs only after the pause call's synchronous prefix
            // yields. It does not manufacture an interleaving within that prefix.
            _ = await fixture.controller.currentStateForTesting
        }
        let original = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.suspend)
        let finished = PlaybackStreamRecorder<Bool>()
        let stop = Task { await fixture.controller.stop(); finished.append(true) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if fixture.registry.outputResourceContextSnapshot()?.owner?.reason == .stop { return true }
            return false
        }
        let request = fixture.request()
        let replacement = Task { await fixture.controller.play(request) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if case .coldStart(let value) = fixture.registry.playbackRequestAdmissionSnapshot(),
               value.identity.sessionIdentity.requestID == request.id { return true }
            return false
        }
        XCTAssertTrue(finished.snapshot.isEmpty, "stop必须等待原pause实际退出")
        XCTAssertEqual(fixture.factory.backends.count, 1)
        XCTAssertTrue(controlOwnedRecords(fixture.registry).contains {
            $0.controlTaskTicket == original.task && controlOwnedRecordHasActiveTask($0)
        }, "换owner不可丢掉已经开始的原suspend尾部")
        await gate.release()
        await pause.value
        await stop.value
        await replacement.value
        if fixture.factory.backends.count != 2 {
            let state = await fixture.controller.currentStateForTesting
            let attachment = XCTAttachment(string: "暂停尾部后继诊断：state=\(state)；admission=\(String(describing: fixture.registry.playbackRequestAdmissionSnapshot()))；context=\(String(describing: fixture.registry.outputResourceContextSnapshot()))；reservation=\(String(describing: fixture.registry.cleanupReservationSnapshot()))；safety=\(fixture.registry.executor.safetyIngress.snapshot)")
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(fixture.factory.backends.count, 2)
        XCTAssertEqual(fixture.factory.backends.first?.retirementEpochs.count, 1)
        XCTAssertEqual(fixture.factory.backends.last?.activationCount, 1)
        XCTAssertEqual(fixture.registry.outputResourceContextSnapshot()?.sessionIdentity.requestID, request.id,
            "The old pause waiter must not settle the successor's output context")
        XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 1)
        await fixture.controller.stop()
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot())
    }

    func testFactoryCanceledAfterRunnerInstallationBeforeClaimSettlesOriginalNoObject() async throws {
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "preclaim",
            streamURL: URL(string: "http://localhost/preclaim.m3u8")!, title: "调用前取消")
        let fixture = try StableOutputFixture(requestID: request.id)
        let registry = fixture.registry
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let rebase = try XCTUnwrap(registry.rebaseRetainedOutput(contextNonce: context.contextNonce,
            stableCommit: fixture.stable, owner: nil))
        let ticket = try XCTUnwrap(registry.claimOutputSuccessor(try XCTUnwrap(rebase.successorClaim)))
        let creation = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let identity = try XCTUnwrap(creation.candidateBackendIdentity)
        let kind = try XCTUnwrap(creation.desiredBackendKind)
        let factory = ControlPreparedFactory()
        let relay = PlaybackSessionEventRelay(identity: .init(sessionID: context.sessionIdentity.sessionID,
            requestID: request.id)) { _, _ in }
        let group = try registry.createGroup(resource: .backend(identity), parent: creation.reservation.workGroup)
        let drain = try registry.enqueue(group: group, slot: .accounting, policy: .routeNeutral)
        XCTAssertTrue(registry.bindEventRelay(relay, to: drain))
        // 原executor串行屏障保证Task已换手，但body尚不能claim；不加生产gate。
        registry.executor.sync {
            XCTAssertTrue(registry.startOutputFactoryOperation(ticket, input: .init(factory: factory,
                kind: kind, identity: identity, request: request, tuning: .default, relay: relay)))
            XCTAssertEqual(registry.phase(of: ticket), .queued)
            XCTAssertTrue(controlOwnedRecords(registry).contains {
                $0.controlTaskTicket == ticket && controlOwnedRecordHasActiveTask($0)
            })
            XCTAssertTrue(registry.requestCancel(ticket))
            XCTAssertNotNil(try? registry.beginOutputTransition(contextNonce: creation.contextNonce,
                reason: .stop, anchorInstant: registry.clock.nowNanoseconds, teardown: true))
        }
        let result = await registry.joinOutputBackendOperation(ticket)
        guard case .canceled = result else { return XCTFail("未调用的原操作只能结束为取消") }
        XCTAssertTrue(factory.backends.isEmpty, "取消先赢时不能调用factory或制造后端")
        XCTAssertEqual(registry.outputResourceContextSnapshot()?.phase, .leaseOnlyCleanup,
            "原Task退出必须结清准确no-object，不得把lease卡在pendingCreation")
        XCTAssertNil(registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertEqual(try registry.retireOutputControlRecord(ticket), .retired(followUp: nil),
            "只有真实join之后才能归还原factory record")
    }

    func testInstalledControllerDoesNotRetainASecondResourceGraph() async throws {
        let fixture = try ControlRuntimeFixture()
        await fixture.controller.play(fixture.request())
        let weakBackend: ControlWeakObjectProbe = try {
            let backend = try XCTUnwrap(fixture.factory.backends.first)
            XCTAssertEqual(backend.activationCount, 1)
            XCTAssertNotNil(fixture.registry.ownedResourceSnapshot())
            return ControlWeakObjectProbe(backend)
        }()
        fixture.factory.releaseAllBackends()
        await fixture.controller.stop()
        XCTAssertNil(fixture.registry.ownedResourceSnapshot())
        _ = await waitForControlCondition(timeout: .seconds(3), registry: fixture.registry) {
            weakBackend.value == nil
        }
        XCTAssertNil(weakBackend.value,
            "stop 清理后 controller 不得保留第二份 backend 引用")
        withExtendedLifetime(fixture.controller) {}
    }

    func testMonitorDispatchesThroughOnlyTheRegistryOwnedSystemRelay() async throws {
        let fixture = try ControlRuntimeFixture()
        await fixture.controller.play(fixture.request())
        let system = controlOwnedRecords(fixture.registry).filter { $0.slot == .systemEventRelay }
        XCTAssertEqual(system.count, 1)
        fixture.owner.monitor.emit(.interruptionBegan)
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if await fixture.controller.audioSessionInterruptedForTesting { return true }
            return false
        }
        let interrupted = await fixture.controller.audioSessionInterruptedForTesting
        XCTAssertTrue(interrupted)
        XCTAssertEqual(controlOwnedRecords(fixture.registry).filter { $0.slot == .systemEventRelay }.count, 1)
        await fixture.controller.stop()
    }

    func testFactoryRunnerRemainsOnItsRecordUntilLateResultAndStopJoin() async throws {
        try await assertOperationRunner(slot: .factory)
    }

    func testPrepareRunnerRemainsOnItsRecordUntilLateResultAndStopJoin() async throws {
        try await assertOperationRunner(slot: .prepare)
    }

    func testActivationRunnerRemainsOnItsRecordUntilLateResultAndStopJoin() async throws {
        try await assertOperationRunner(slot: .activation)
    }

    private func assertOperationRunner(slot: ControlTaskSlot) async throws {
        let gate = ControlOperationGate()
        let factory = ControlPreparedFactory(prepareGate: slot == .prepare ? gate : nil,
            factoryGate: slot == .factory ? gate : nil, activationGate: slot == .activation ? gate : nil)
        let fixture = try ControlRuntimeFixture(factory: factory)
        let first = Task { await fixture.controller.play(fixture.request()) }
        await gate.waitUntilEntered()
        let record = try XCTUnwrap(controlOwnedRecords(fixture.registry).first { $0.slot == slot && $0.phase == .running })
        XCTAssertTrue(controlOwnedRecordHasActiveTask(record), "真实异步操作的Task必须由准确原record持有")
        let stopped = PlaybackStreamRecorder<Bool>()
        let stop = Task { await fixture.controller.stop(); stopped.append(true) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if fixture.registry.outputResourceContextSnapshot()?.owner?.reason == .stop { return true }
            return false
        }
        let next = fixture.request()
        let replacement = Task { await fixture.controller.play(next) }
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if case .coldStart(let admitted) = fixture.registry.playbackRequestAdmissionSnapshot(),
               admitted.identity.sessionIdentity.requestID == next.id { return true }
            return false
        }
        XCTAssertTrue(stopped.snapshot.isEmpty, "stop必须join原调用真实退出，不能提前归还前驱责任")
        let retained = try XCTUnwrap(controlOwnedRecords(fixture.registry).first { $0.controlTaskTicket == record.controlTaskTicket })
        XCTAssertTrue(controlOwnedRecordHasActiveTask(retained), "stop/new-play不能丢掉旧Task尾部")
        XCTAssertTrue(controlOwnedRecords(fixture.registry).contains {
            $0.slot == .committedCleanup && controlOwnedRecordHasActiveTask($0)
        }, "前驱cleanup也必须在既有committedCleanup槽")
        await gate.release()
        await first.value
        await stop.value
        await replacement.value
        XCTAssertEqual(factory.backends.count, 2)
        XCTAssertEqual(factory.backends.first?.retirementEpochs.count, 1)
        XCTAssertEqual(factory.backends.last?.activationCount, 1)
        XCTAssertEqual(factory.outputConcurrency.maximum, 1)
        await fixture.controller.stop()
        XCTAssertNil(fixture.registry.cleanupReservationSnapshot())
    }

    func testHandoffRetirementUsesTheOriginalCommittedCleanupRunner() async throws {
        let gate = ControlOperationGate()
        let fixture = try ControlRuntimeFixture(factory: .init(retirementGate: gate))
        await fixture.controller.play(fixture.request())
        let handoff = Task { await fixture.controller.requestRouteHandoff(to: .hlsAVPlayer) }
        await gate.waitUntilEntered()
        XCTAssertTrue(controlOwnedRecords(fixture.registry).contains {
            $0.slot == .committedCleanup && controlOwnedRecordHasActiveTask($0)
        }, "handoff只能借原cleanup record，不能另存pendingTeardown")
        XCTAssertEqual(controlOwnedRecords(fixture.registry).filter { $0.slot == .committedCleanup }.count, 1)
        await gate.release()
        await handoff.value
        XCTAssertEqual(fixture.factory.outputConcurrency.maximum, 1)
        await fixture.controller.stop()
    }

    func testInvalidationDoesNotSpendOrFallbackTheLastSessionIdentity() async throws {
        let allocator = PlaybackIdentityAllocator(initialIssuedValue: UInt64.max - 1, initialNamespace: .session)
        let fixture = try ControlRuntimeFixture(allocator: allocator)
        await fixture.controller.play(fixture.request())
        XCTAssertFalse(allocator.isExhausted, "只有admission分配session，invalidate不得耗尽全局allocator")
        XCTAssertEqual(fixture.factory.backends.first?.activationCount, 1)
        await fixture.controller.stop()
        XCTAssertFalse(allocator.isExhausted, "stop只取消准确旧admission，不分配或fallback身份")
        XCTAssertNil(fixture.registry.playbackRequestAdmissionSnapshot())
    }

    func testNewStateSubscriberFinishesThePreviousSubscriber() async throws {
        let fixture = try ControlRuntimeFixture()
        let first = await fixture.controller.events()
        let ended = expectation(description: "新state订阅同步结束旧订阅")
        let reader = Task { for await _ in first {}; ended.fulfill() }
        let current = await fixture.controller.events()
        await fulfillment(of: [ended], timeout: 1)
        reader.cancel()
        await reader.value
        var iterator = current.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial, .idle, "旧termination不能清掉新订阅")
    }

    func testNewMediaSubscriberFinishesThePreviousSubscriber() async throws {
        let fixture = try ControlRuntimeFixture()
        let first = await fixture.controller.playbackMediaInformation()
        let ended = expectation(description: "新media订阅同步结束旧订阅")
        let reader = Task { for await _ in first {}; ended.fulfill() }
        let current = await fixture.controller.playbackMediaInformation()
        await fulfillment(of: [ended], timeout: 1)
        reader.cancel()
        await reader.value
        var iterator = current.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertNotNil(initial as Any?, "旧termination不能结束新订阅")
    }

    func testStateStreamKeepsOnlyTheNewestValue() async throws {
        let fixture = try ControlRuntimeFixture()
        let request = fixture.request()
        await fixture.controller.play(request)
        let stream = await fixture.controller.events()
        await fixture.controller.setPaused(true)
        await fixture.controller.setPaused(false)
        await fixture.controller.setPaused(true)
        var iterator = stream.makeAsyncIterator()
        let latest = await iterator.next()
        XCTAssertEqual(latest, .paused(request), "慢消费者只保留最新1项，不积压8项")
        await fixture.controller.stop()
    }

    func testMediaStreamKeepsOnlyTheNewestValue() async throws {
        let fixture = try ControlRuntimeFixture()
        let request = fixture.request()
        await fixture.controller.play(request)
        let stream = await fixture.controller.playbackMediaInformation()
        let backend = try XCTUnwrap(fixture.factory.backends.first)
        for width: Int32 in [640, 1280, 1920] {
            backend.emit(.mediaInformation(.init(width: width, height: 1080, scanMode: .progressive,
                sourceFrameRate: nil, outputFrameRate: nil, isSmoothMotionEnhanced: false)))
        }
        backend.emit(.ready(readinessCycle: 0))
        _ = await waitForControlCondition(timeout: .seconds(5), registry: fixture.registry) {
            if await fixture.controller.currentStateForTesting == .playing(request) { return true }
            return false
        }
        var iterator = stream.makeAsyncIterator()
        let latest = await iterator.next()
        XCTAssertEqual(latest??.width, 1920, "最新media覆盖旧nil及旧分辨率，容量严格为1")
        await fixture.controller.stop()
    }

    func testSubscriptionStormKeepsOnlyTwoRegistrySlotsAndRejectsStaleTermination() async throws {
        let fixture = try ControlRuntimeFixture()
        var oldState: AsyncStream<PlaybackState>?
        var oldMedia: AsyncStream<PlaybackMediaInformation?>?
        for _ in 0..<64 {
            oldState = await fixture.controller.events()
            oldMedia = await fixture.controller.playbackMediaInformation()
        }
        let currentState = await fixture.controller.events()
        let currentMedia = await fixture.controller.playbackMediaInformation()
        let staleState = try XCTUnwrap(oldState)
        let staleMedia = try XCTUnwrap(oldMedia)
        let cancelState = Task { for await _ in staleState {} }
        let cancelMedia = Task { for await _ in staleMedia {} }
        cancelState.cancel()
        cancelMedia.cancel()
        await cancelState.value
        await cancelMedia.value
        oldState = nil
        oldMedia = nil
        let counts = fixture.registry.debugPublicStreamSubscriptionCounts
        XCTAssertEqual(counts.state, 1, "state只有Registry一个固定continuation槽，旧token不得清新槽")
        XCTAssertEqual(counts.media, 1, "media只有Registry一个固定continuation槽")
        var state = currentState.makeAsyncIterator()
        var media = currentMedia.makeAsyncIterator()
        let initial = await state.next()
        XCTAssertEqual(initial, .idle)
        let information = await media.next()
        XCTAssertNotNil(information as Any?)
    }
}
