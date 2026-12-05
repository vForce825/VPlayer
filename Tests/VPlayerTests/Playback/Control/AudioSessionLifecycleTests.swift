// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Dispatch
import AVFoundation
import Foundation
import ObjectiveC
import Security
import XCTest
@testable import VPlayerPlayback

final class AudioSessionLifecycleTests: XCTestCase {
    func testVerifiedLegacyInterruptionPayloadFoldsBeforeNotificationPostReturns() {
        let registry = ControlTaskRegistry()
        let ingress = registry.executor.safetyIngress
        let center = NotificationCenter()
        let monitor = SystemAudioEventMonitor(safetyIngress: ingress, notificationCenter: center)
        monitor.start()
        defer { monitor.stop() }
        // Independent wire values verified by the tvOS27 runtime probe, run 36949943097.
        let name = Notification.Name("AVAudioSessionInterruptionNotification")
        let typeKey = "AVAudioSessionInterruptionTypeKey"
        let optionKey = "AVAudioSessionInterruptionOptionKey"
        let initialRevision = ingress.snapshot.throughRevision
        center.post(name: name, object: nil)
        center.post(name: name, object: nil, userInfo: [typeKey: UInt(2)])
        XCTAssertEqual(ingress.snapshot.throughRevision, initialRevision)
        center.post(name: name, object: nil, userInfo: [typeKey: UInt(1)])
        XCTAssertEqual(ingress.snapshot.interruptionState, .began)
        XCTAssertTrue(ingress.snapshot.interruptionVeto,
            "The legacy safety veto must be installed synchronously on the posting thread")
        center.post(name: name, object: nil, userInfo: [typeKey: UInt(0)])
        XCTAssertEqual(ingress.snapshot.interruptionState, .ended(shouldResume: false))
        center.post(name: name, object: nil, userInfo: [typeKey: UInt(1)])
        center.post(name: name, object: nil, userInfo: [typeKey: UInt(0), optionKey: UInt(3)])
        XCTAssertEqual(ingress.snapshot.interruptionState, .ended(shouldResume: true),
            "The verified resume bit must survive unrelated option bits")
        monitor.stop()
        let stoppedRevision = ingress.snapshot.throughRevision
        center.post(name: name, object: nil, userInfo: [typeKey: UInt(1)])
        XCTAssertEqual(ingress.snapshot.throughRevision, stoppedRevision)
    }

    @MainActor
    func testRegistrationStopUsesLiveCallbackQuiescenceAfterIngressDrain() async throws {
        try await assertMonitorStopAfterDrainedCallback(useRegistration: true)
    }

    @MainActor
    func testMonitorStopCompletionUsesLiveCallbackQuiescenceAfterIngressDrain() async throws {
        try await assertMonitorStopAfterDrainedCallback(useRegistration: false)
    }

    @MainActor
    private func assertMonitorStopAfterDrainedCallback(useRegistration: Bool) async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        let registry = harness.registry
        let ingress = registry.executor.safetyIngress
        let registration = try XCTUnwrap(harness.owner.registration(for: handoff.committed.relayIdentity.acquisitionTicket))
        let original = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let beforePause = ingress.snapshot
        XCTAssertNotEqual(registry.performOutputUserControl(.init(kind: .pause,
            sessionIdentity: original.sessionIdentity, expectedOwner: original.owner, contextNonce: original.contextNonce,
            interruptionEpoch: beforePause.interruptionEpoch, mediaServicesEpoch: beforePause.mediaServicesEpoch,
            resetPreRouteBinding: original.resetPreRouteBinding)), .rejected)
        let gate = AudioSessionCallbackTailGate()
        let entered = expectation(description: "Real callback held after ingress publication")
        let returned = expectation(description: "Original callback physically returned")
        defer { gate.release() }
        DispatchQueue.global().async {
            ingress.performSyncIngressForTesting(.interruptionEnded(shouldResume: false)) {
                entered.fulfill()
                gate.hold()
            }
            returned.fulfill()
        }
        await fulfillment(of: [entered], timeout: 2)
        // The callback is still alive, but the real executor must consume its ingress now.
        registry.executor.sync {
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .drain) { _ in }
        }
        XCTAssertEqual(ingress.snapshot.callbackDepth, 1)
        XCTAssertFalse(ingress.snapshot.safetyIngressPending)
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: original.contextNonce, reason: .stop,
            at: harness.clock.nowNanoseconds))
        let reservation = try XCTUnwrap(registry.cleanupReservationSnapshot())
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        let acknowledge = {
            useRegistration ? registration.stop(monitor) :
                coordinator.completeMonitorStop(monitor, lifecycle: registration.identity.monitorLifecycle)
        }
        XCTAssertFalse(acknowledge(), "A live callback must still prevent monitor-stop acknowledgement")
        XCTAssertEqual(registry.phase(of: monitor), .running)
        XCTAssertFalse(try XCTUnwrap(registry.outputResourceContextSnapshot()).monitorStopped)
        XCTAssertNotNil(registry.ownedResourceSnapshot())
        let beforeExit = ingress.snapshot
        gate.release()
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(ingress.snapshot.callbackDepth, 0)
        XCTAssertFalse(ingress.snapshot.safetyIngressPending,
            "Callback exit is bookkeeping, not a manufactured safety event")
        XCTAssertEqual(ingress.snapshot.throughRevision, beforeExit.throughRevision)
        XCTAssertEqual(ingress.snapshot.interruptionEpoch, beforeExit.interruptionEpoch)
        XCTAssertEqual(ingress.snapshot.mediaServicesEpoch, beforeExit.mediaServicesEpoch)
        XCTAssertEqual(ingress.snapshot.audioAdmissionFenceRevision, beforeExit.audioAdmissionFenceRevision)
        XCTAssertEqual(ingress.snapshot.freezeGeneration, beforeExit.freezeGeneration)
        XCTAssertTrue(ingress.snapshot.userPaused)
        XCTAssertTrue(ingress.snapshot.interruptionVeto)
        XCTAssertFalse(ingress.snapshot.outputPermitPresent)
        XCTAssertFalse(ingress.snapshot.readinessOpen)
        XCTAssertFalse(registration.stop(reservation.task(for: .owner)), "Quiescence cannot authorize a different task")
        XCTAssertFalse(coordinator.completeMonitorStop(monitor, lifecycle: registration.identity.monitorLifecycle + 1),
            "Quiescence cannot authorize a different monitor lifecycle")
        XCTAssertEqual(registry.phase(of: monitor), .running)
        // Baseline deterministically rejects here: Authority retained callbackDepth == 1.
        guard acknowledge() else { return XCTFail("The same running monitor ticket must acknowledge after real callback exit") }
        XCTAssertEqual(registry.phase(of: monitor), .terminal(.completed))
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertNotEqual(deactivate, monitor)
        XCTAssertEqual(harness.owner.invoke(deactivate, receiver: harness.receiver), .started)
        _ = await waitForControlCondition(registry: harness.registry) {
            if case .deactivationSettled = graphOwnedDeactivation(registry) { return true }
            return false
        }
        guard case .deactivationSettled = graphOwnedDeactivation(registry) else {
            return XCTFail("Original physical deactivation must settle")
        }
        let release = try XCTUnwrap(coordinator.advance(owner: owner))
        var runner = registry.claimOwnedResourceReleaseRunner(release)
        XCTAssertNotNil(runner)
        XCTAssertTrue(registry.complete(release))
        runner = nil
        XCTAssertTrue(registry.complete(reservation.task(for: .owner)))
        XCTAssertTrue(registry.releaseCleanupReservation(reservation.ticket))
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.outputRouteObservationSnapshot())
    }

    @MainActor
    func testControllerStopRetriesRunningMonitorAfterFinalCallbackExitWake() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        _ = try await harness.acquire()
        let registry = harness.registry
        // Real public Stop and its owned cleanup runner, using the acquired production graph.
        let controller = PlaybackController(registry: registry, audioSessionOwner: harness.owner)
        let ingress = registry.executor.safetyIngress
        let gate = AudioSessionCallbackTailGate()
        let entered = expectation(description: "Callback tail blocks real Stop")
        let returned = expectation(description: "Held callback returned")
        let stopReturned = expectation(description: "Stop joined its original physical cleanup")
        let completion = AudioSessionCallbackTailGate()
        defer { gate.release() }
        DispatchQueue.global().async {
            ingress.performSyncIngressForTesting(.interruptionEnded(shouldResume: false)) {
                entered.fulfill()
                gate.hold()
            }
            returned.fulfill()
        }
        await fulfillment(of: [entered], timeout: 2)
        registry.executor.sync {
            _ = registry.executor.withSafetyIngressBarrier(operationDescriptor: .drain) { _ in }
        }
        let stop = Task {
            await controller.stop()
            completion.markCompleted()
            stopReturned.fulfill()
        }
        _ = await waitForControlCondition(registry: registry) {
            if completion.isCompleted || audioSessionCleanupWaitIsParked(registry) { return true }
            return false
        }
        XCTAssertFalse(completion.isCompleted, "Stop must not return while its original callback is alive")
        XCTAssertTrue(audioSessionCleanupWaitIsParked(registry),
            "The exact-owner cleanup runner must actually park while its callback remains alive")
        let context = try XCTUnwrap(registry.outputResourceContextSnapshot())
        let monitor = try XCTUnwrap(context.monitorStop)
        XCTAssertEqual(registry.phase(of: monitor), .running)
        XCTAssertFalse(context.monitorStopped)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .deactivate }.count, 0)
        XCTAssertNotNil(registry.ownedResourceSnapshot())
        let revision = ingress.snapshot.throughRevision
        gate.release()
        await fulfillment(of: [returned, stopReturned], timeout: 2)
        // A stalled cleanup must fail the timeout above, not hang the whole test worker.
        // The isolated Cell test separately proves dependence on the final-exit source signal.
        guard completion.isCompleted else { stop.cancel(); return }
        await stop.value
        XCTAssertEqual(ingress.snapshot.callbackDepth, 0)
        XCTAssertEqual(ingress.snapshot.throughRevision, revision)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .deactivate }.count, 1)
        XCTAssertNil(registry.ownedResourceSnapshot())
        XCTAssertNil(registry.cleanupReservationSnapshot())
        XCTAssertNil(registry.phase(of: monitor))
    }

    @MainActor
    func testRealOwnerPreservesFixedFailureDomainAndClampedCodeWithoutRetainingRawDomain() async throws {
        let cases: [(String, Int, AudioSessionFixedFailure)] = [
            (NSOSStatusErrorDomain, Int(Int32.min), .init(domain: .osStatus, code: .min)),
            (NSOSStatusErrorDomain, Int(Int32.max), .init(domain: .osStatus, code: .max)),
            (NSOSStatusErrorDomain, Int.min, .init(domain: .osStatus, code: .min)),
            (NSOSStatusErrorDomain, Int.max, .init(domain: .osStatus, code: .max)),
            (String(repeating: "陌", count: 16_384), -42, .init(domain: .unknown, code: -42)),
            (NSOSStatusErrorDomain + "x", 17, .init(domain: .unknown, code: 17))
        ]
        for (domain, code, expected) in cases {
            let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.failure, .success],
                categoryFailure: NSError(domain: domain, code: code))
            let handoff = try await harness.acquire()
            let actual = try XCTUnwrap(harness.registry.processAudioSessionReceiptSnapshot()?.preferredFailureReason)
            XCTAssertEqual(actual.domain, expected.domain)
            XCTAssertEqual(actual.code, expected.code)
            XCTAssertEqual(harness.sdk.events, [.category(.longFormAudio), .category(.default), .multichannel, .activate])
            XCTAssertEqual(harness.sdk.maximumConcurrentCalls, 1)
            try await harness.release(handoff)
        }
    }

    @MainActor
    func testSDKFailurePreservesBoundedTypeDomainCodeAndOriginalMessage() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.failure, .success],
            categoryFailure: NSError(domain: "AudioSession.Test", code: -42,
                userInfo: [NSLocalizedDescriptionKey: "音频会话原始异常"]))
        let handoff = try await harness.acquire()
        let failure = try XCTUnwrap(harness.registry.processAudioSessionReceiptSnapshot()?.preferredFailureReason)
        let presentation = AudioSessionFailurePresentation.failure(operation: .defaultCategory,
            result: .configuration(.failed(failure)), recoveryStage: nil)
        XCTAssertTrue(presentation.userMessage.contains("AudioSession.Test"))
        XCTAssertTrue(presentation.userMessage.contains("音频会话原始异常"))
        XCTAssertTrue(presentation.userMessage.contains("NSError"))
        try await harness.release(handoff)
    }

    @MainActor
    func testSDKConfigurationReentryRevalidatesInactiveStepsAndWaitsForNewActivationAfterBegan() async throws {
        let stages: [(AudioSessionSDKSpy.Event, [AudioSessionSDKSpy.Result], [AudioSessionSDKSpy.Event])] = [
            (.category(.longFormAudio), [.failure], [.category(.longFormAudio)]),
            (.category(.default), [.failure, .success], [.category(.longFormAudio), .category(.default)]),
            (.multichannel, [.success], [.category(.longFormAudio), .multichannel])
        ]
        for (stage, outcomes, expectedEvents) in stages {
            for action in AudioSessionSDKSpy.ReentrantAction.allCases {
                let harness = try AudioSessionLifecycleTestHarness(categoryResults: outcomes, blockedEvent: stage)
                let acquisition = try harness.prepareAcquisition()
                let originalContext = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
                harness.sdk.armReentrancy(stage: stage, action: action, registry: harness.registry,
                    contextNonce: originalContext.contextNonce, instant: harness.clock.nowNanoseconds)
                let before = harness.registry.executor.safetyIngress.snapshot
                XCTAssertTrue(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
                let sdk = harness.sdk
                let entered = await Task.detached { sdk.waitForBlockedCall() }.value
                XCTAssertTrue(entered, "回调必须在对应SDK调用内同步完成，然后才阻塞其返回")
                defer { sdk.releaseBlockedCall() }
                XCTAssertTrue(sdk.reentrantCallCompleted)
                XCTAssertFalse(sdk.usedMainThread)
                XCTAssertFalse(sdk.usedControlExecutor)
                XCTAssertEqual(sdk.events, expectedEvents)
                let heartbeat = await Task { @MainActor in 42 }.value
                XCTAssertEqual(heartbeat, 42)
                if action == .stop {
                    XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.owner?.reason, .stop)
                    XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.disposition, .releaseAfterTeardown)
                } else {
                    let after = harness.registry.executor.safetyIngress.snapshot
                    XCTAssertGreaterThan(after.throughRevision, before.throughRevision)
                    if action == .began { XCTAssertTrue(after.interruptionVeto) }
                    else { XCTAssertGreaterThan(after.mediaServicesEpoch, before.mediaServicesEpoch) }
                }
                XCTAssertNil(harness.registry.processAudioSessionReceiptSnapshot())
                XCTAssertNil(harness.registry.outputAcquisitionCommitSnapshot())
                XCTAssertFalse(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
                XCTAssertEqual(sdk.randomInvocationCount, 1)
                sdk.releaseBlockedCall()
                let expectedAfterReturn: [AudioSessionSDKSpy.Event]
                if action == .began {
                    expectedAfterReturn = stage == .multichannel ? [.category(.longFormAudio), .multichannel] :
                        [.category(.longFormAudio), .category(.default), .multichannel]
                } else { expectedAfterReturn = expectedEvents }
                _ = await waitForControlCondition(registry: harness.registry) {
                    if harness.receiver.deliveryCount == expectedAfterReturn.count { return true }
                    return false
                }
                let history = harness.receiver.history
                XCTAssertEqual(history.count, expectedAfterReturn.count)
                guard history.count >= expectedEvents.count else { return XCTFail("原在途步骤没有准确completion") }
                let originalReturned = history[expectedEvents.count - 1]
                XCTAssertEqual(originalReturned.0.record.group, originalContext.reservation.workGroup)
                if action != .began {
                    XCTAssertNil(originalReturned.1.followUp, "reset/stop后的迟到配置结果不能安装普通后继")
                }
                XCTAssertEqual(harness.receiver.deliveryCount, expectedAfterReturn.count)
                XCTAssertEqual(sdk.events, expectedAfterReturn)
                XCTAssertEqual(sdk.maximumConcurrentCalls, 1)
                XCTAssertNil(harness.registry.processAudioSessionReceiptSnapshot())
                XCTAssertNil(harness.registry.outputAcquisitionCommitSnapshot())
                XCTAssertEqual(harness.owner.invoke(originalReturned.0.record, receiver: harness.receiver), .rejected,
                    "准确原SDK结果已结清，不能重放此票或补current步骤")
                if action == .began {
                    XCTAssertNil(harness.receiver.last?.1.followUp, "inactive可继续，但veto清除前不安装activation")
                    XCTAssertNil(harness.registry.registeredOutputDrainProof(), "未交接acquisition不能制造普通interruption proof")
                    harness.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
                    let activation = try XCTUnwrap(harness.registry.beginOutputAcquisitionActivation(
                        contextNonce: originalContext.contextNonce))
                    XCTAssertFalse(history.contains(where: { $0.0.record == activation }))
                    XCTAssertEqual(harness.owner.invoke(activation, receiver: harness.receiver), .started)
                    _ = await waitForControlCondition(registry: harness.registry) {
                        if harness.registry.outputAcquisitionCommitSnapshot() != nil { return true }
                        return false
                    }
                    XCTAssertNotNil(harness.registry.outputAcquisitionCommitSnapshot())
                    XCTAssertEqual(sdk.events, expectedAfterReturn + [.activate])
                    XCTAssertEqual(sdk.maximumConcurrentCalls, 1)
                }
            }
        }
    }

    @MainActor
    func testCanceledOriginalAcquisitionNeverRegistersOrCallsSDK() throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let acquisition = try harness.prepareAcquisition()
        XCTAssertTrue(harness.registry.requestCancel(acquisition))
        XCTAssertFalse(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
        XCTAssertEqual(harness.registry.phase(of: acquisition), .terminal(.canceled))
        XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.acquisitionNoLeaseReceipt?.acquisitionTicket, acquisition)
        XCTAssertEqual(harness.sdk.randomInvocationCount, 0)
        XCTAssertTrue(harness.sdk.events.isEmpty)
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
    }

    func testFingerprintOrderingMatchesIndependentByteLexicographicOracleAtEveryPosition() {
        func fingerprint(_ bytes: [UInt8]) -> SessionEndpointFingerprint {
            var value = SessionEndpointFingerprint()
            withUnsafeMutableBytes(of: &value) { target in
                target.copyBytes(from: bytes)
            }
            return value
        }
        // 捕获字段次序、端序及有符号比较错误；期望仅来自测试侧原32字节序列。
        let boundaries: [(UInt8, UInt8)] = [(0, 0x7f), (0x7f, 0x80), (0x80, 0xff), (0xff, 0xff)]
        for position in 0..<32 {
            for (lower, upper) in boundaries {
                var lhs = [UInt8](repeating: 0x80, count: 32)
                var rhs = lhs
                lhs[position] = lower
                rhs[position] = upper
                XCTAssertEqual(fingerprint(lhs).precedes(fingerprint(rhs)), lhs.lexicographicallyPrecedes(rhs),
                    "字节位置\(position)，边界\(lower)/\(upper)")
                XCTAssertEqual(fingerprint(rhs).precedes(fingerprint(lhs)), rhs.lexicographicallyPrecedes(lhs))
                XCTAssertFalse(fingerprint(lhs).precedes(fingerprint(lhs)))
                if position < 31 && lower < upper {
                    lhs[position + 1] = 0xff
                    rhs[position + 1] = 0
                    XCTAssertTrue(fingerprint(lhs).precedes(fingerprint(rhs)), "首异字节必须优先于后续字节")
                }
            }
        }
    }

    @MainActor
    func testCompletionReceiverCanReenterWithOnlyItsExactQueuedReplacement() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        let first = try XCTUnwrap(handoff.sampler)
        let receiver = AudioSessionCompletionObservation(registry: harness.registry, reenterOwner: harness.owner)
        XCTAssertEqual(harness.owner.sample(first, receiver: receiver), .started)
        _ = await waitForControlCondition(registry: harness.registry) {
            if receiver.deliveryCount == 2 { return true }
            return false
        }
        XCTAssertEqual(receiver.deliveryCount, 2)
        XCTAssertEqual(receiver.reentryResult, .started)
        let second = try XCTUnwrap(receiver.reentryTicket)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(receiver.last?.0.record, second)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .route }.count, 2)
        XCTAssertEqual(harness.sdk.maximumConcurrentCalls, 1)
        XCTAssertNil(harness.registry.phase(of: first))
        XCTAssertNil(harness.registry.phase(of: second))
        XCTAssertEqual(harness.registry.phase(of: try XCTUnwrap(receiver.last?.1.followUp)), .queued)
        XCTAssertEqual(harness.owner.sample(first, receiver: receiver), .rejected)
    }

    @MainActor
    func testClosedReceiverStaysOwnedUntilLateRouteSettlesThenReleasesWithoutBlockingCleanup() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], blockedEvent: .route)
        let handoff = try await harness.acquire()
        let source = try XCTUnwrap(handoff.sampler)
        var receiver: AudioSessionCompletionObservation? = .init(registry: harness.registry)
        weak var reference: AudioSessionCompletionObservation?
        reference = receiver
        XCTAssertEqual(harness.owner.sample(source, receiver: try XCTUnwrap(receiver)), .started)
        let sdk = harness.sdk
        let reached = await Task.detached { sdk.waitForBlockedCall() }.value
        XCTAssertTrue(reached)
        defer { sdk.releaseBlockedCall() }
        let coordinator = OutputCleanupCoordinator(registry: harness.registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: handoff.successorContextNonce, reason: .stop, at: 100))
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(harness.registry.claimStart(monitor))
        let handle = try XCTUnwrap(harness.owner.registration(for: handoff.committed.relayIdentity.acquisitionTicket))
        XCTAssertFalse(handle.stop(monitor), "monitor关闭必须join真实在途sampler")
        receiver?.close()
        receiver = nil
        XCTAssertNotNil(reference, "原request必须保留其唯一接收者直到已返回completion交付")
        sdk.releaseBlockedCall()
        _ = await waitForControlCondition(registry: harness.registry) {
            if reference == nil { return true }
            return false
        }
        XCTAssertNil(reference)
        XCTAssertEqual(harness.registry.phase(of: source), .terminal(.canceled))
        XCTAssertTrue(handle.stop(monitor))
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(harness.owner.invoke(deactivate, receiver: harness.receiver), .started,
            "接收者关闭不能阻止原permit归还和唯一deactivate清理")
    }

    @MainActor
    func testRealRouteDeliversOriginalPermitAndExactReplacementOutsideCellOnSharedExecutor() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        let source = try XCTUnwrap(handoff.sampler)
        let receiver = AudioSessionCompletionObservation(registry: harness.registry)
        XCTAssertEqual(harness.owner.sample(source, receiver: receiver), .started)
        _ = await waitForControlCondition(registry: harness.registry) {
            if receiver.last != nil { return true }
            return false
        }
        let delivered = try XCTUnwrap(receiver.last, "准确route completion不能被Bool入口吞掉")
        XCTAssertEqual(delivered.0.record, source)
        XCTAssertEqual(delivered.0.operation, .currentRoute)
        XCTAssertEqual(delivered.1.disposition, .accepted)
        let next = try XCTUnwrap(delivered.1.followUp)
        XCTAssertNotEqual(next, source)
        XCTAssertNil(harness.registry.phase(of: source), "none的原责任已结清并退休")
        XCTAssertEqual(harness.registry.phase(of: next), .queued)
        XCTAssertTrue(receiver.deliveredOnExecutor)
        XCTAssertTrue(receiver.cellWasReadable, "接收者可同步读Cell，证明不是锁内回调")
        XCTAssertEqual(harness.owner.sample(source, receiver: receiver), .rejected)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .route }.count, 1)
    }

    func testAudioAndSamplerCannotClaimOutsideCombinedLane() throws {
        let configuration = try ActualAudioConfigurationFixture()
        XCTAssertFalse(configuration.registry.claimStart(configuration.ticket))
        XCTAssertEqual(configuration.registry.phase(of: configuration.ticket), .queued)
        for kind in 0..<3 {
            let activation = try ActualAudioActivationFixture(kind: kind)
            XCTAssertFalse(activation.registry.claimStart(activation.ticket))
            XCTAssertEqual(activation.registry.phase(of: activation.ticket), .queued)
        }
        let acquisition = try AcquiringOutputFixture()
        _ = try acquisition.configureAndActivate()
        let registry = acquisition.registry
        guard case .committed(let handoff) = try registry.commitAcquisitionRelayAndContext(
            try XCTUnwrap(registry.outputAcquisitionCommitSnapshot())) else { return XCTFail("真实handoff缺失") }
        let source = try XCTUnwrap(handoff.sampler)
        XCTAssertFalse(registry.claimStart(source))
        XCTAssertEqual(registry.phase(of: source), .queued)
        let coordinator = OutputCleanupCoordinator(registry: registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: handoff.successorContextNonce, reason: .stop, at: 100))
        let monitor = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(registry.claimStart(monitor))
        let registration = try XCTUnwrap(registry.audioSessionRegistration(for: acquisition.acquisition))
        XCTAssertTrue(coordinator.completeMonitorStop(monitor, lifecycle: registration.identity.monitorLifecycle))
        let deactivate = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertFalse(registry.claimStart(deactivate))
        XCTAssertEqual(registry.phase(of: deactivate), .queued)
    }

    func testBorrowedRouteRetainsExactObjectsUntilProjectionAndAcceptsOnlyExactDataSourceIntegers() throws {
        let sdk = AudioSessionSDKSpy(categoryResults: [], multichannelFails: false,
            executor: ControlTaskRegistry().executor)
        let salt = try XCTUnwrap(AudioSessionEndpointSalt.make(using: sdk))
        let cases: [(NSNumber, Int64?)] = [
            (NSNumber(value: Int64.max), Int64.max), (NSNumber(value: Int64.min), Int64.min),
            (NSNumber(value: UInt64.max), nil), (NSNumber(value: 1.5), nil), (NSNumber(value: Double.nan), nil),
            (NSNumber(value: Double.infinity), nil), (NSNumber(value: -Double.infinity), nil),
            (NSNumber(value: true), 1), (NSNumber(value: false), 0),
            (NSNumber(value: UInt64(Int64.max)), Int64.max), (NSNumber(value: UInt64(Int64.max) + 1), nil),
            (NSNumber(value: Double(Int64.max)), nil), (NSNumber(value: Double(Int64.min)), Int64.min),
            (NSNumber(value: Double(Int64.max).nextDown), Int64.max - 1_023),
            (NSNumber(value: Double(Int64.min).nextDown), nil),
            (NSNumber(value: Double.greatestFiniteMagnitude), nil),
            (NSNumber(value: -Double.greatestFiniteMagnitude), nil),
            (NSNumber(value: Double.leastNonzeroMagnitude), nil),
            (NSNumber(value: -Double.leastNonzeroMagnitude), nil),
            (NSNumber(value: 42.0), 42), (NSNumber(value: -42.0), -42),
            (NSNumber(value: 0.0), 0), (NSNumber(value: -0.0), 0),
            (NSNumber(value: Float.infinity), nil), (NSNumber(value: -Float.infinity), nil)
        ]
        for (index, entry) in cases.enumerated() {
            let (number, expected) = entry
            weak var routeReference: ObjectiveCRouteDouble?
            weak var portReference: ObjectiveCPortDouble?
            try autoreleasepool {
                var snapshot: SystemAudioSessionRouteSnapshot?
                do {
                let port = ObjectiveCPortDouble(uid: "端点" as NSString, port: "port" as NSString,
                    source: ObjectiveCDataSourceDouble(number))
                let route = ObjectiveCRouteDouble(outputs: NSArray(object: port))
                portReference = port
                routeReference = route
                    snapshot = SystemAudioSessionRouteSnapshot(route: route)
                }
                XCTAssertNotNil(routeReference)
                XCTAssertNotNil(portReference)
                let retained = try XCTUnwrap(snapshot)
                let evidence = AudioSessionBlockingCallLane.project(retained, salt: salt)
                if let expected {
                    guard case .available = evidence else { return XCTFail("精确Int64边界必须有效：用例\(index)") }
                    guard case .integer(let actual) = retained.endpoint(at: 0).dataSource else {
                        return XCTFail("有效数值必须保留精确整数：用例\(index)")
                    }
                    XCTAssertEqual(actual, expected, "精确整数不能经过Double舍入：用例\(index)")
                } else { XCTAssertEqual(evidence, .invalid, "dataSource边界用例\(index)") }
                snapshot = nil
            }
            XCTAssertNil(routeReference, "+0 ObjC借用可进入autorelease池，但池退出后投影不能强持或泄漏原route")
            XCTAssertNil(portReference)
        }
    }

    func testThirtyTwoEndpointsAreOrderIndependentKeepDuplicatesAndUseSessionSalt() throws {
        let sdk = AudioSessionSDKSpy(categoryResults: [], multichannelFails: false,
            executor: ControlTaskRegistry().executor)
        let salt = try XCTUnwrap(AudioSessionEndpointSalt.make(using: sdk))
        let otherSalt = try XCTUnwrap(AudioSessionEndpointSalt.make(using: sdk))
        let endpoints: [AudioSessionRouteEndpoint] = (0..<32).map {
            .init(uid: "有界端点-\($0)" as NSString, portType: AVAudioSession.Port.airPlay.rawValue as NSString, dataSource: .missing)
        }
        let value = AudioSessionBlockingCallLane.project(GraphRouteSnapshot(endpoints), salt: salt)
        guard case .available(let ports, _, _) = value else { return XCTFail("32端点边界必须有效") }
        XCTAssertEqual(ports, .airPlay)
        XCTAssertEqual(AudioSessionBlockingCallLane.project(GraphRouteSnapshot(Array(endpoints.reversed())), salt: salt), value)
        XCTAssertNotEqual(AudioSessionBlockingCallLane.project(GraphRouteSnapshot(endpoints), salt: otherSalt), value)
        XCTAssertNotEqual(AudioSessionBlockingCallLane.project(GraphRouteSnapshot([endpoints[0]]), salt: salt),
            AudioSessionBlockingCallLane.project(GraphRouteSnapshot([endpoints[0], endpoints[0]]), salt: salt), "不能把多成员当集合去重")
        XCTAssertEqual(AudioSessionBlockingCallLane.project(GraphRouteSnapshot(endpoints + [endpoints[0]]), salt: salt), .invalid)
        XCTAssertEqual(String(describing: salt), "<redacted>")
        XCTAssertTrue(salt.customMirror.children.isEmpty)
    }

    @MainActor
    func testSamplerClaimClockOverflowImmediatelyFailsCellAndPreservesOriginalCleanup() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        let sampler = try XCTUnwrap(handoff.sampler)
        let original = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        let reservation = try XCTUnwrap(harness.registry.cleanupReservationSnapshot())
        let deactivation = graphOwnedDeactivation(harness.registry)
        let deliveries = harness.receiver.deliveryCount
        XCTAssertNil(original.budget)
        XCTAssertNil(original.suspend)
        XCTAssertEqual(harness.registry.phase(of: sampler), .queued)
        XCTAssertFalse(harness.sdk.events.contains(.route))
        harness.clock.set(UInt64.max)
        XCTAssertEqual(harness.owner.sample(sampler, receiver: harness.receiver), .rejected)
        // 首个观察必须直读Cell，不能先让Registry getter/barrier补做reconcile掩盖吞错。
        let immediate = harness.registry.executor.safetyIngress.snapshot
        XCTAssertEqual(immediate.failure, .clockOverflow)
        XCTAssertFalse(immediate.output.outputPermitPresent)
        XCTAssertFalse(immediate.output.readinessOpen)
        XCTAssertFalse(immediate.output.routeObservationGateOpen)
        XCTAssertFalse(harness.sdk.events.contains(.route))
        XCTAssertEqual(harness.receiver.deliveryCount, deliveries, "未调用SDK不得伪造completion")
        XCTAssertFalse(harness.registry.debugHasAudioSessionPermitInFlight, "checked失败不能留下在途permit")
        XCTAssertEqual(harness.registry.phase(of: sampler), .terminal(.canceled))
        let cleanup = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        XCTAssertEqual(cleanup.reservation, reservation.ticket)
        XCTAssertEqual(cleanup.committedRelay, original.committedRelay)
        XCTAssertTrue(cleanup.poisoned)
        XCTAssertEqual(cleanup.disposition, .releaseAfterTeardown)
        XCTAssertTrue(cleanup.relayClosing)
        XCTAssertTrue(harness.registry.cleanupReservationSnapshot()?.terminal == true)
        XCTAssertEqual(graphOwnedDeactivation(harness.registry), deactivation,
            "预算无法表示也不能丢掉真实active lease的原deactivate责任")
    }

    @MainActor
    func testSamplerClaimAtExactDeadlineClosesOutputWithoutInventingSDKCompletion() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        let sampler = try XCTUnwrap(handoff.sampler)
        let deadline = try XCTUnwrap(handoff.routeDeadline)
        let deliveries = harness.receiver.deliveryCount
        XCTAssertEqual(harness.registry.phase(of: sampler), .queued)
        XCTAssertNil(harness.registry.outputResourceContextSnapshot()?.budget)
        harness.clock.set(deadline.deadlineInstant)
        XCTAssertEqual(harness.owner.sample(sampler, receiver: harness.receiver), .rejected)
        let immediate = harness.registry.executor.safetyIngress.snapshot
        XCTAssertNil(immediate.failure)
        XCTAssertFalse(immediate.output.outputPermitPresent)
        XCTAssertFalse(immediate.output.readinessOpen)
        XCTAssertFalse(immediate.output.routeObservationGateOpen)
        XCTAssertFalse(harness.sdk.events.contains(.route))
        XCTAssertEqual(harness.receiver.deliveryCount, deliveries, "未调用SDK不得伪造completion")
        XCTAssertEqual(harness.registry.phase(of: sampler), .terminal(.canceled))
        let cleanup = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        XCTAssertEqual(cleanup.owner?.reason, .terminal)
        XCTAssertEqual(cleanup.budget?.anchorInstant, deadline.deadlineInstant)
        XCTAssertEqual(cleanup.disposition, .releaseAfterTeardown)
        XCTAssertTrue(cleanup.poisoned)
    }

    @MainActor
    func testBlockedRealRouteParksQueuedActivationAndCancellationRemainsNotInvoked() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], blockedEvent: .route)
        let handoff = try await harness.acquire(reset: true)
        let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(harness.registry, contextNonce: context.contextNonce))
        XCTAssertEqual(harness.owner.invoke(activation, receiver: harness.receiver), .started)
        _ = await waitForControlCondition(registry: harness.registry) {
            if harness.receiver.last?.0.record == activation { return true }
            return false
        }
        let activationReturned = try XCTUnwrap(harness.receiver.last)
        XCTAssertEqual(activationReturned.0.record, activation)
        let originalSampler = try XCTUnwrap(activationReturned.1.followUp)
        XCTAssertEqual(harness.owner.invoke(originalSampler, receiver: harness.receiver), .rejected,
            "audio入口不能吞掉sampler，必须交付准确原票给路由接收方")
        XCTAssertEqual(harness.owner.sample(originalSampler, receiver: harness.receiver), .started)
        let sdk = harness.sdk
        let reached = await Task.detached { sdk.waitForBlockedCall() }.value
        XCTAssertTrue(reached)
        defer { sdk.releaseBlockedCall() }
        guard case .pending(let pending) = harness.registry.outputRouteObservationSnapshot() else { return XCTFail("reset必须交付真实初次sampler") }
        XCTAssertEqual(pending.sampler, originalSampler)
        harness.clock.set(200)
        harness.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        XCTAssertFalse(harness.registry.complete(originalSampler), "撤权不能让通用complete代替阻塞route的物理返回")
        XCTAssertEqual(harness.registry.phase(of: originalSampler), .cancelRequested)
        XCTAssertEqual(try harness.registry.retireOutputControlRecord(originalSampler), .rejected)
        harness.clock.set(300)
        harness.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
        let next = try XCTUnwrap(harness.registry.beginOutputReactivation(contextNonce: context.contextNonce,
            mandatorySuffix: 1_000_000_000))
        let phase = try XCTUnwrap(harness.registry.registeredAudioSessionPhase())
        XCTAssertEqual(harness.owner.invoke(next, receiver: harness.receiver), .parked, "真实getter仍占permit时，后继原位queued")
        XCTAssertEqual(harness.registry.phase(of: next), .queued)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
        XCTAssertTrue(harness.registry.requestCancel(next))
        let proof = AudioSessionCanceledBeforeClaimProof(callIdentity: .init(record: next, phaseIdentity: phase.identity))
        XCTAssertEqual(harness.registry.activationOutcome(of: next), .notInvoked(proof))
        XCTAssertEqual(harness.owner.invoke(next, receiver: harness.receiver), .rejected)
        let heartbeat = await Task { @MainActor in 42 }.value
        XCTAssertEqual(heartbeat, 42)
        XCTAssertEqual(harness.sdk.maximumConcurrentCalls, 1)
        sdk.releaseBlockedCall()
        _ = await waitForControlCondition(registry: harness.registry) {
            if harness.registry.phase(of: originalSampler) == .terminal(.canceled) { return true }
            return false
        }
        XCTAssertEqual(harness.registry.phase(of: originalSampler), .terminal(.canceled))
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
        XCTAssertEqual(harness.owner.registration(for: handoff.committed.relayIdentity.acquisitionTicket)?.identity.leaseID,
            phase.identity.leaseID, "阻塞和queued取消期间始终是同一真实lease")
    }

    @MainActor
    func testReceiverReentersExactParkedActivationBeforeAtAfterDeadlineAndEarlierParent() async throws {
        for (parentCap, suffix, instant, shouldStart, lateReturn) in [
            (UInt64(40_000_000_000), UInt64(3_000_000_000), UInt64(3_000_000_199), true, false),
            (40_000_000_000, 3_000_000_000, 3_000_000_200, false, false),
            (40_000_000_000, 3_000_000_000, 3_000_000_201, false, false),
            (2_000_000_000, 100_000_000, 2_000_000_200, false, false),
            (40_000_000_000, 3_000_000_000, 3_000_000_199, true, true)
        ] {
            let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], blockedEvent: .route)
            _ = try await harness.acquire(reset: true, parentCap: parentCap, mandatorySuffix: suffix)
            let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
            let first = try XCTUnwrap(prepareGraphResetActivationAfterUserResume(harness.registry, contextNonce: context.contextNonce))
            XCTAssertEqual(harness.owner.invoke(first, receiver: harness.receiver), .started)
            _ = await waitForControlCondition(registry: harness.registry) {
                if harness.receiver.last?.0.record == first { return true }
                return false
            }
            let firstCompletion = try XCTUnwrap(harness.receiver.last)
            XCTAssertEqual(firstCompletion.0.record, first)
            let sampler = try XCTUnwrap(firstCompletion.1.followUp)
            let receiver = ParkedActivationDeadlineReceiver(owner: harness.owner, registry: harness.registry,
                clock: harness.clock, source: sampler)
            XCTAssertEqual(harness.owner.sample(sampler, receiver: receiver), .started)
            let sdk = harness.sdk
            let entered = await Task.detached { sdk.waitForBlockedCall() }.value
            XCTAssertTrue(entered)
            defer { sdk.releaseBlockedCall() }
            harness.clock.set(200)
            harness.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
            harness.clock.set(300)
            harness.registry.executor.safetyIngress.performSyncIngress(.interruptionEnded(shouldResume: true))
            let activation = try XCTUnwrap(harness.registry.beginOutputReactivation(contextNonce: context.contextNonce,
                mandatorySuffix: 1_000_000_000))
            let phase = try XCTUnwrap(harness.registry.registeredAudioSessionPhase())
            let cutoff = try XCTUnwrap(phase.reactivationState?.cutoffArmTicket)
            XCTAssertEqual(harness.owner.invoke(activation, receiver: receiver), .parked)
            XCTAssertEqual(harness.registry.phase(of: activation), .queued)
            XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
            receiver.arm(activation: activation, instant: instant)
            if lateReturn { sdk.armBlocking(.activate) }
            sdk.releaseBlockedCall()
            _ = await waitForControlCondition(registry: harness.registry) {
                if receiver.reentryResult != nil { return true }
                return false
            }
            XCTAssertEqual(receiver.sourcePermit?.record, sampler)
            XCTAssertEqual(receiver.sourcePermit?.operation, .currentRoute)
            XCTAssertEqual(receiver.sourceCompletion?.disposition, .settled)
            XCTAssertEqual(receiver.sourceRetirement, .retired(followUp: nil))
            XCTAssertTrue(receiver.sourceRemovedBeforeReentry)
            XCTAssertTrue(receiver.activationWasQueuedBeforeReentry)
            XCTAssertEqual(receiver.reentryResult, shouldStart ? .started : .rejected, "时刻\(instant)")
            XCTAssertEqual(harness.sdk.maximumConcurrentCalls, 1)
            if shouldStart {
                if lateReturn {
                    let activated = await Task.detached { sdk.waitForBlockedCall() }.value
                    XCTAssertTrue(activated)
                    harness.clock.set(3_000_000_200)
                    XCTAssertNil(try harness.registry.evaluateOutputReactivationCutoffArm(cutoff))
                    XCTAssertEqual(harness.registry.phase(of: activation), .cancelRequested)
                    sdk.releaseBlockedCall()
                }
                _ = await waitForControlCondition(registry: harness.registry) {
                    if receiver.activationPermit != nil { return true }
                    return false
                }
                XCTAssertEqual(receiver.activationPermit?.record, activation)
                XCTAssertEqual(receiver.activationPermit?.operation, .activate)
                XCTAssertEqual(receiver.activationCompletion?.disposition, lateReturn ? .settled : .accepted)
                XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 2)
                if lateReturn {
                    XCTAssertEqual(graphOwnedDeactivation(harness.registry), .requiresDeactivate(.returnedSuccess(
                        .init(record: activation, phaseIdentity: phase.identity))))
                    let cleanupContext = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
                    let cleanupOwner = try XCTUnwrap(cleanupContext.owner)
                    let coordinator = OutputCleanupCoordinator(registry: harness.registry)
                    let stop = try XCTUnwrap(coordinator.advance(owner: cleanupOwner))
                    XCTAssertTrue(harness.registry.claimStart(stop))
                    let registration = try XCTUnwrap(harness.owner.registration(for: context.committedRelay!.relayIdentity.acquisitionTicket))
                    XCTAssertTrue(registration.stop(stop))
                    let deactivate = try XCTUnwrap(coordinator.advance(owner: cleanupOwner))
                    XCTAssertEqual(harness.owner.invoke(deactivate, receiver: harness.receiver), .started)
                    _ = await waitForControlCondition(registry: harness.registry) {
                        if case .deactivationSettled = graphOwnedDeactivation(harness.registry) { return true }
                        return false
                    }
                    guard case .deactivationSettled = graphOwnedDeactivation(harness.registry) else {
                        return XCTFail("迟到原success的清理必须实际完成")
                    }
                    XCTAssertEqual(harness.sdk.events.filter { $0 == .deactivate }.count, 1)
                    XCTAssertEqual(harness.owner.invoke(activation, receiver: receiver), .rejected)
                } else { XCTAssertFalse(harness.registry.outputResourceContextSnapshot()?.poisoned == true) }
            } else {
                XCTAssertNil(receiver.activationPermit)
                XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
                XCTAssertEqual(harness.registry.activationOutcome(of: activation), .notInvoked(.init(
                    callIdentity: .init(record: activation, phaseIdentity: phase.identity))))
                XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.disposition, .releaseAfterTeardown)
                XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.owner?.reason, .terminal)
                XCTAssertTrue(harness.registry.outputResourceContextSnapshot()?.poisoned == true)
                XCTAssertNil(try harness.registry.evaluateOutputReactivationCutoffArm(cutoff))
            }
            XCTAssertEqual(receiver.sourceDeliveryCount, 1, "原SDK返回只能交付一次")
        }
    }

    @MainActor
    func testRealOwnerReusesProcessAcrossLeasesAndResetInvalidatesIt() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.failure, .success])
        let first = try await harness.acquire()
        let process = try XCTUnwrap(harness.registry.processAudioSessionReceiptSnapshot())
        let closed = try XCTUnwrap(harness.owner.registration(for: first.committed.relayIdentity.acquisitionTicket))
        try await harness.release(first)
        XCTAssertEqual(harness.registry.processAudioSessionReceiptSnapshot(), process)
        let second = try await harness.acquire()
        XCTAssertEqual(harness.sdk.events.filter { if case .category = $0 { true } else { false } }.count, 2)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .multichannel }.count, 1)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 2)
        XCTAssertEqual(harness.registry.processAudioSessionReceiptSnapshot(), process)
        let before = harness.registry.executor.safetyIngress.snapshot
        closed.receiveRoute(.init(sessionIdentity: closed.identity.sessionIdentity,
            monitorLifecycle: closed.identity.monitorLifecycle, notificationRevision: 5,
            reasonBits: 1, topologyChangeHint: true, outputConfigurationChanged: true, observedRoute: nil))
        XCTAssertEqual(harness.registry.executor.safetyIngress.snapshot.throughRevision, before.throughRevision)
        harness.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        XCTAssertNil(harness.registry.processAudioSessionReceiptSnapshot())
        try await harness.release(second)
        XCTAssertNil(harness.registry.processAudioSessionReceiptSnapshot())
        XCTAssertEqual(harness.sdk.events.filter { $0 == .deactivate }.count, 1,
            "reset失效的第二lease不能补调旧epoch deactivate")
    }

    func testSystemRouteBorrowingRejectsWrongTypesAndBoundsBeforeEndpointAccess() throws {
        let sdk = AudioSessionSDKSpy(categoryResults: [], multichannelFails: false,
            executor: ControlTaskRegistry().executor)
        let salt = try XCTUnwrap(AudioSessionEndpointSalt.make(using: sdk))
        for object in [NSNumber(value: 3), NSArray(array: Array(repeating: NSNumber(value: 1), count: 33))] {
            let route = ObjectiveCRouteDouble(outputs: object)
            let snapshot = SystemAudioSessionRouteSnapshot(route: route)
            XCTAssertEqual(AudioSessionBlockingCallLane.project(snapshot, salt: salt), .invalid)
            XCTAssertEqual(route.outputReads, 1, "只借一次原NSArray，不重复桥接outputs")
        }
        let wrongEndpoint = ObjectiveCRouteDouble(outputs: NSArray(object: NSNumber(value: 2)))
        XCTAssertEqual(AudioSessionBlockingCallLane.project(SystemAudioSessionRouteSnapshot(route: wrongEndpoint), salt: salt), .invalid)
        for wrong in [true, false] {
            let port = ObjectiveCPortDouble(uid: wrong ? NSNumber(value: 1) : "真实端点" as NSString,
                port: wrong ? AVAudioSession.Port.builtInSpeaker.rawValue as NSString : NSNumber(value: 2))
            let route = ObjectiveCRouteDouble(outputs: NSArray(object: port))
            XCTAssertEqual(AudioSessionBlockingCallLane.project(SystemAudioSessionRouteSnapshot(route: route), salt: salt), .invalid)
        }
    }

    func testSystemRouteBorrowingHasExactUnicodeByteBoundsAndRejectsMalformedUTF16() throws {
        let sdk = AudioSessionSDKSpy(categoryResults: [], multichannelFails: false,
            executor: ControlTaskRegistry().executor)
        let salt = try XCTUnwrap(AudioSessionEndpointSalt.make(using: sdk))
        var surrogate: unichar = 0xD800
        let invalidUTF16 = NSString(characters: &surrogate, length: 1)
        for (uid, port, valid) in [
            (String(repeating: "😀", count: 64) as NSString, String(repeating: "é", count: 32) as NSString, true),
            (String(repeating: "😀", count: 64).appending("a") as NSString, "port" as NSString, false),
            ("uid" as NSString, String(repeating: "é", count: 32).appending("a") as NSString, false),
            (invalidUTF16, "port" as NSString, false),
            ("" as NSString, "port" as NSString, false)
        ] {
            let route = ObjectiveCRouteDouble(outputs: NSArray(object: ObjectiveCPortDouble(uid: uid, port: port)))
            let evidence = AudioSessionBlockingCallLane.project(SystemAudioSessionRouteSnapshot(route: route), salt: salt)
            if valid {
                guard case .available(let ports, _, _) = evidence else { XCTFail("精确字节边界必须有效"); continue }
                XCTAssertEqual(ports, .other)
            } else { XCTAssertEqual(evidence, .invalid, "部分转换/超限不能截断成有效或none") }
        }
    }

    @MainActor
    func testRegisteredIngressRejectsWrongSessionWithoutChangingCurrentRevisionOrGate() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        let handle = try XCTUnwrap(harness.owner.registration(for: handoff.committed.relayIdentity.acquisitionTicket))
        let before = harness.registry.executor.safetyIngress.snapshot
        let wrong = PlaybackSessionIdentity(sessionID: try harness.allocator.next(in: .session), requestID: UUID())
        handle.receiveRoute(.init(sessionIdentity: wrong, monitorLifecycle: handle.identity.monitorLifecycle,
            notificationRevision: 1, reasonBits: 0, topologyChangeHint: true,
            outputConfigurationChanged: true, observedRoute: nil))
        let after = harness.registry.executor.safetyIngress.snapshot
        XCTAssertEqual(after.throughRevision, before.throughRevision)
        XCTAssertEqual(after.output, before.output)
        XCTAssertNil(after.failure)
    }
    func testWrongBindingCannotCompleteOrReturnAnotherLanesPermit() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, fixture.ticket)
        let wrong = AudioSessionBlockingCallLane(sdk: AudioSessionSDKSpy(categoryResults: [.success],
            multichannelFails: false, executor: fixture.registry.executor))
        let returned = AudioSessionBlockingCallReturned(permit: request.permit, result: .configuration(.categorySucceeded))
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(returned, lane: wrong)), .rejected)
        XCTAssertEqual(fixture.registry.phase(of: fixture.ticket), .running)
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request, .configuration(.categorySucceeded))
        let next = try XCTUnwrap(completion.followUp)
        XCTAssertEqual(fixture.registry.phase(of: next), .queued)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.claim(next, lane: wrong)), .rejected)
        XCTAssertEqual(fixture.registry.phase(of: next), .queued)
    }

    func testWrongFullTicketWithSameNonceOperationAndReplayCannotSettleOriginalPermit() throws {
        let fixture = try ActualAudioConfigurationFixture()
        let request = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, fixture.ticket)
        let original = request.permit.record
        let foreign = try fixture.registry.createGroup(resource: original.group.resourceIdentity)
        let wrongTicket = ControlTaskTicket(group: foreign, nonce: original.nonce)
        for permit in [AudioSessionBlockingCallPermit(record: wrongTicket, operation: request.permit.operation),
            AudioSessionBlockingCallPermit(record: original, operation: .defaultCategory)] {
            XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: permit,
                result: .configuration(.categorySucceeded)), lane: fixture.lane)), .rejected)
            XCTAssertEqual(fixture.registry.phase(of: original), .running)
            XCTAssertFalse(fixture.registry.complete(original))
        }
        let completion = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, request,
            .configuration(.categorySucceeded))
        let next = try XCTUnwrap(completion.followUp)
        XCTAssertNil(fixture.registry.phase(of: original))
        XCTAssertEqual(fixture.registry.phase(of: next), .queued)
        let followUp = try claimGraphAudioCall(fixture.registry, lane: fixture.lane, next)
        XCTAssertEqual(fixture.registry.executor.performAudioSessionCall(.complete(.init(permit: request.permit,
            result: .configuration(.categorySucceeded)), lane: fixture.lane)), .rejected)
        XCTAssertEqual(fixture.registry.phase(of: next), .running, "重放不得结清新版真实在途permit")
        _ = try completeGraphAudioCall(fixture.registry, lane: fixture.lane, followUp, .configuration(.multichannelCapability(true)))
    }

    func testBoundLaneDoesNotPermanentlyRetainOwnerRegistryOrSDK() throws {
        weak var registryReference: ControlTaskRegistry?
        weak var ownerReference: PlaybackAudioSessionOwner?
        weak var sdkReference: AudioSessionSDKSpy?
        do {
            let registry = ControlTaskRegistry(allocator: .init(), clock: ManualPlaybackClock(100))
            let sdk = AudioSessionSDKSpy(categoryResults: [.success], multichannelFails: false, executor: registry.executor)
            let owner = try makeLifecycleOwner(registry: registry, sdk: sdk)
            registryReference = registry
            ownerReference = owner
            sdkReference = sdk
            withExtendedLifetime(owner) {}
        }
        XCTAssertNil(ownerReference)
        XCTAssertNil(registryReference)
        XCTAssertNil(sdkReference)
    }
    @MainActor
    func testSingleCurrentRouteKeepsItsAcceptedSourceForTheExactStabilitySuccessor() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], route: BuiltInSDKRouteSnapshot())
        let handoff = try await harness.acquire()
        let sampler = try XCTUnwrap(handoff.sampler)
        XCTAssertEqual(harness.owner.sample(sampler, receiver: harness.receiver), .started)
        _ = await waitForControlCondition(registry: harness.registry) {
            if harness.sdk.events.contains(.route), harness.registry.phase(of: sampler) != .running { return true }
            return false
        }
        XCTAssertEqual(harness.sdk.events.filter { $0 == .route }.count, 1)
        XCTAssertEqual(harness.registry.phase(of: sampler), .terminal(.completed))
        let observation = try XCTUnwrap(handoff.routeObservation)
        let stability = try XCTUnwrap(harness.registry.armOutputRouteStability(observation: observation))
        XCTAssertEqual(stability.source, sampler)
        XCTAssertEqual(stability.authority.semanticIdentity?.ports, .builtIn)
        XCTAssertEqual(stability.authority.semanticIdentity?.backend, .sampleBuffer)
    }
    func testSameRegistryRejectsSecondSDKOwnerBeforeAnySDKWork() throws {
        let registry = ControlTaskRegistry(allocator: .init(), clock: ManualPlaybackClock(100))
        let firstSDK = AudioSessionSDKSpy(categoryResults: [.success], multichannelFails: false, executor: registry.executor)
        let first = try makeLifecycleOwner(registry: registry, sdk: firstSDK)
        let secondSDK = AudioSessionSDKSpy(categoryResults: [.success], multichannelFails: false, executor: registry.executor)
        XCTAssertThrowsError(try makeLifecycleOwner(registry: registry, sdk: secondSDK))
        XCTAssertTrue(firstSDK.events.isEmpty)
        XCTAssertTrue(secondSDK.events.isEmpty)
        XCTAssertEqual(secondSDK.randomInvocationCount, 0)
        withExtendedLifetime(first) {}
    }
    @MainActor
    func testBlockedActivationKeepsMainAndIngressAliveThenLateSuccessDeactivatesOnce() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], blockedEvent: .activate)
        let acquisition = try harness.prepareAcquisition()
        XCTAssertTrue(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
        let sdk = harness.sdk
        let reached = await Task.detached { sdk.waitForBlockedCall() }.value
        XCTAssertTrue(reached)
        defer { harness.sdk.releaseBlockedCall() }
        let heartbeat = await Task { @MainActor in 42 }.value
        XCTAssertEqual(heartbeat, 42)
        let registration = try XCTUnwrap(harness.owner.registration(for: acquisition))
        let before = harness.registry.executor.safetyIngress.snapshot.throughRevision
        harness.registry.executor.safetyIngress.performSyncIngress(.interruptionBegan)
        XCTAssertGreaterThan(harness.registry.executor.safetyIngress.snapshot.throughRevision, before)
        let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        let coordinator = OutputCleanupCoordinator(registry: harness.registry)
        let owner = try XCTUnwrap(coordinator.begin(contextNonce: context.contextNonce, reason: .stop,
            at: harness.clock.nowNanoseconds, teardown: true))
        let stop = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertTrue(harness.registry.claimStart(stop))
        XCTAssertTrue(registration.stop(stop))
        XCTAssertNil(try coordinator.advance(owner: owner), "SDK未返回之前不能创建deactivate或释放lease")
        XCTAssertFalse(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
        harness.sdk.releaseBlockedCall()
        _ = await waitForControlCondition(registry: harness.registry) {
            if case .lease(_, _, _, .requiresDeactivate) = harness.registry.ownedResourceSnapshot()?.payload { return true }
            return false
        }
        guard case .lease(_, _, _, .requiresDeactivate(.returnedSuccess(let original))) = harness.registry.ownedResourceSnapshot()?.payload
        else { return XCTFail("迟到success必须保留原调用的deactivate责任") }
        XCTAssertEqual(original.phaseIdentity.leaseID, registration.identity.leaseID)
        let deactivation = try XCTUnwrap(coordinator.advance(owner: owner))
        XCTAssertEqual(harness.owner.invoke(deactivation, receiver: harness.receiver), .started)
        _ = await waitForControlCondition(registry: harness.registry) {
            if case .lease(_, _, _, .deactivationSettled) = harness.registry.ownedResourceSnapshot()?.payload { return true }
            return false
        }
        XCTAssertEqual(harness.sdk.events.filter { $0 == .deactivate }.count, 1)
        XCTAssertEqual(harness.sdk.maximumConcurrentCalls, 1)
        XCTAssertFalse(harness.sdk.usedMainThread)
        XCTAssertFalse(harness.sdk.usedControlExecutor)
        let secondSDK = AudioSessionSDKSpy(categoryResults: [.success], multichannelFails: false, executor: harness.registry.executor)
        XCTAssertThrowsError(try makeLifecycleOwner(registry: harness.registry, sdk: secondSDK))
        harness.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        XCTAssertThrowsError(try makeLifecycleOwner(registry: harness.registry, sdk: secondSDK))
        XCTAssertEqual(secondSDK.randomInvocationCount, 0)
    }
    @MainActor
    func testLeaseIdentityExhaustionCompletesOriginalAcquireWithoutPartialRegistration() throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success],
            allocator: .init(initialIssuedValue: .max, initialNamespace: .lease))
        let acquisition = try harness.prepareAcquisition()
        XCTAssertThrowsError(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver)) { error in
            XCTAssertEqual(error as? PlaybackIdentityAllocationError, .identitySpaceExhausted,
                "原 lease 身份异常必须随本次接管调用返回，不能只留下 rejected")
        }
        XCTAssertEqual(harness.sdk.randomInvocationCount, 1)
        XCTAssertTrue(harness.sdk.events.isEmpty)
        XCTAssertNil(harness.owner.registration(for: acquisition))
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
        XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.acquisitionNoLeaseReceipt?.acquisitionTicket, acquisition)
        XCTAssertEqual(harness.registry.phase(of: acquisition), .terminal(.canceled), "耗尽先撤权，但必须准确记录实际no-lease返回")
        XCTAssertFalse(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
        XCTAssertEqual(harness.sdk.randomInvocationCount, 1, "准确原acquire已结清，重放不得再次随机或发行lease")
    }

    @MainActor
    func testRandomFailureCompletesTheOriginalAcquisitionWithoutLease() throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], randomFails: true)
        let acquisition = try harness.prepareAcquisition()
        XCTAssertFalse(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
        XCTAssertTrue(harness.sdk.events.isEmpty)
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
        XCTAssertNotNil(harness.registry.outputResourceContextSnapshot()?.acquisitionNoLeaseReceipt)
        XCTAssertEqual(harness.registry.phase(of: acquisition), .terminal(.completed))
    }

    @MainActor
    func testAcquisitionActivationFailureDoesNotRetryOrProduceReadyReceipt() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], activationFailures: 1)
        let acquisition = try harness.prepareAcquisition()
        XCTAssertTrue(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
        _ = await waitForControlCondition(registry: harness.registry) {
            if harness.registry.outputAcquisitionCommitSnapshot() != nil ||
                harness.registry.outputResourceContextSnapshot()?.disposition == .releaseAfterTeardown { return true }
            return false
        }
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
        XCTAssertNil(harness.registry.outputAcquisitionCommitSnapshot())
        XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.disposition, .releaseAfterTeardown)
    }
    func testMediaResetRequiresUserActionEvenAfterSystemRecommendsResume() {
        let registry = ControlTaskRegistry(allocator: .init(), clock: ManualPlaybackClock(100))
        let ingress = registry.executor.safetyIngress
        ingress.performSyncIngress(.interruptionBegan)
        ingress.performSyncIngress(.mediaServicesReset)
        XCTAssertEqual(ingress.snapshot.interruptionState, .inactive,
            "Reset invalidates an interruption from the previous audio-service epoch")
        XCTAssertTrue(ingress.snapshot.interruptionVeto,
            "Reset may rebuild audio configuration, but must wait for user action before activation")
        ingress.performSyncIngress(.interruptionEnded(shouldResume: true))
        XCTAssertTrue(ingress.snapshot.interruptionVeto,
            "A system resumption recommendation cannot substitute for user action after reset")
        XCTAssertFalse(ingress.snapshot.outputPermitPresent)
        XCTAssertFalse(ingress.snapshot.readinessOpen)
    }

    @MainActor
    func testResetReconfigurationWaitsForExplicitResumeThenActivatesOnce() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success, .success])
        let first = try await harness.acquire()
        try await harness.release(first)
        harness.registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
        let resetHandoff = try await harness.acquire(reset: true)
        let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        XCTAssertNil(try harness.registry.beginOutputResetConfigurationActivation(contextNonce: context.contextNonce),
            "Inactive reset configuration alone must not authorize activation")
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
        XCTAssertNil(harness.registry.resetPreRouteDeadlineSnapshot()?.runningSince,
            "Waiting for the user must not consume the effective reset recovery budget")
        harness.clock.advance(nanoseconds: 60_000_000_000)
        let lease = try XCTUnwrap(harness.registry.audioSessionLease(session: context.sessionIdentity))
        XCTAssertTrue(harness.owner.requestResume(for: lease),
            "Explicit user action must be able to leave the reset gate without deadlocking")
        _ = await waitForControlCondition(registry: harness.registry) {
            if harness.registry.outputResourceContextSnapshot()?.sessionReceipts?.active != nil { return true }
            return false
        }
        XCTAssertNotNil(harness.registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 2)
        XCTAssertFalse(harness.registry.executor.safetyIngress.snapshot.interruptionVeto)
        try await harness.release(resetHandoff)
    }

    @MainActor
    func testNativeActivationFalseDoesNotProduceReadyReceiptOrRetry() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        harness.sdk.nativeActivationResult = false
        let acquisition = try harness.prepareAcquisition()
        XCTAssertTrue(try harness.owner.startAcquisition(acquisition, receiver: harness.receiver))
        _ = await waitForControlCondition(registry: harness.registry) {
            if harness.receiver.history.contains(where: { $0.0.operation == .activate }) { return true }
            return false
        }
        XCTAssertEqual(harness.sdk.events.filter { $0 == .activate }.count, 1)
        XCTAssertNil(harness.registry.outputAcquisitionCommitSnapshot(),
            "Native activation false is a failure even when the SDK does not throw")
        XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.disposition, .releaseAfterTeardown)
    }

    @MainActor
    func testNativeDeactivationFalseSettlesOriginalCallAsFailure() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        harness.sdk.nativeDeactivationResult = false
        let registration = try XCTUnwrap(harness.owner.registration(for: handoff.committed.relayIdentity.acquisitionTicket))
        let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        let coordinator = OutputCleanupCoordinator(registry: harness.registry)
        let cleanup = try XCTUnwrap(coordinator.begin(contextNonce: context.contextNonce,
            reason: .stop, at: harness.clock.nowNanoseconds))
        let stop = try XCTUnwrap(coordinator.advance(owner: cleanup))
        XCTAssertTrue(harness.registry.claimStart(stop))
        XCTAssertTrue(registration.stop(stop))
        let deactivation = try XCTUnwrap(coordinator.advance(owner: cleanup))
        XCTAssertEqual(harness.owner.invoke(deactivation, receiver: harness.receiver), .started)
        _ = await waitForControlCondition(registry: harness.registry) {
            if case .deactivationSettled = graphOwnedDeactivation(harness.registry) { return true }
            return false
        }
        guard case .deactivationSettled(_, .failed) = graphOwnedDeactivation(harness.registry) else {
            return XCTFail("Native deactivation false must not fabricate a successful physical result")
        }
        XCTAssertEqual(harness.sdk.events.filter { $0 == .deactivate }.count, 1)
        XCTAssertEqual(harness.sdk.maximumConcurrentCalls, 1)
    }

    func testAudioRecordRejectsTerminalCallForAnotherOriginalTicket() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        var record = try OwnedPostIngressControlCommand(controlTaskTicket: fixture.ticket,
            slot: .audioSessionRecovery, safetySnapshot: .cleanupOwnership, gatePolicy: .audioSession,
            audioPhaseIdentity: phase.identity, audioPolicy: phase.policy)
        let wrongTicket = ControlTaskTicket(group: fixture.ticket.group, nonce: fixture.ticket.nonce + 1)
        record.activationOutcome = .returnedSuccess(.init(record: wrongTicket, phaseIdentity: phase.identity))
        XCTAssertNil(record.activationOutcome, "压缩不能把另一原票的success改写成此record的物理结果")
        let valid = AudioSessionActivationTerminalOutcome.returnedSuccess(.init(record: fixture.ticket,
            phaseIdentity: phase.identity))
        record.activationOutcome = valid
        XCTAssertEqual(record.activationOutcome, valid)
        record.activationOutcome = .returnedFailure(.init(record: wrongTicket, phaseIdentity: phase.identity),
            .init(domain: .audioSession, code: -1))
        XCTAssertEqual(record.activationOutcome, valid, "错票必须保留已登记的完整结果")
    }

    func testDeactivationRepresentationRejectsCallFromAnotherOwnerGroup() throws {
        let fixture = try ActualAudioActivationFixture(kind: 0)
        let phase = try XCTUnwrap(fixture.registry.registeredAudioSessionPhase())
        let reservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot()).ticket
        let wrongCall = AudioSessionCallIdentity(record: fixture.ticket, phaseIdentity: phase.identity)
        let request = AudioSessionCleanupDeactivationRequest(reservation: reservation,
            contextNonce: phase.identity.contextNonce, leaseID: phase.identity.leaseID,
            source: .returnedSuccess(wrongCall), call: wrongCall)
        XCTAssertNil(request, "原call group不是reservation ownerGroup时不能丢字段后静默归一化")
    }

    @MainActor
    func testActualFallbackIsDrivenBySeparateSDKResultsBeforeActivation() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.failure, .success])
        try await harness.acquire()
        XCTAssertEqual(harness.sdk.events, [.category(.longFormAudio), .category(.default), .multichannel, .activate])
        XCTAssertEqual(harness.registry.processAudioSessionReceiptSnapshot()?.actualPolicy, .default)
        XCTAssertFalse(harness.sdk.usedMainThread)
        XCTAssertFalse(harness.sdk.usedControlExecutor)
        XCTAssertEqual(harness.sdk.maximumConcurrentCalls, 1)
    }

    @MainActor
    func testLongFormSuccessDoesNotInvokeDefaultAndMultichannelFailureIsCapabilityFalse() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success], multichannelFails: true)
        try await harness.acquire()
        XCTAssertEqual(harness.sdk.events, [.category(.longFormAudio), .multichannel, .activate])
        let process = try XCTUnwrap(harness.registry.processAudioSessionReceiptSnapshot())
        XCTAssertEqual(process.actualPolicy, .longFormAudio)
        XCTAssertFalse(process.multichannelCapability)
        XCTAssertNil(process.preferredFailureReason)
    }

}

private func makeLifecycleOwner(registry: ControlTaskRegistry, sdk: any PlaybackAudioSessionSDK) throws -> PlaybackAudioSessionOwner {
    try PlaybackAudioSessionOwner(registry: registry, sdk: sdk)
}

/// 仅探针读取公开Array capacity；不从元素地址推测或读取heap header。
private final class ParkedActivationDeadlineReceiver: PlaybackAudioSessionCompletionReceiving, @unchecked Sendable {
    private let owner: PlaybackAudioSessionOwner
    private let registry: ControlTaskRegistry
    private let clock: ManualPlaybackClock
    private let source: ControlTaskTicket
    private let lock = NSLock()
    private var target: (ControlTaskTicket, UInt64)?
    private var activation: ControlTaskTicket?
    private var sourceValue: (AudioSessionBlockingCallPermit, AudioSessionBlockingCallCompletion)?
    private var activationValue: (AudioSessionBlockingCallPermit, AudioSessionBlockingCallCompletion)?
    private var result: AudioSessionCallStart?
    private var sourceCount = 0
    private var retired: OutputControlRecordRetirement?
    private var sourceRemoved = false
    private var targetQueued = false
    init(owner: PlaybackAudioSessionOwner, registry: ControlTaskRegistry, clock: ManualPlaybackClock, source: ControlTaskTicket) {
        self.owner = owner; self.registry = registry; self.clock = clock; self.source = source
    }
    func arm(activation: ControlTaskTicket, instant: UInt64) {
        lock.withLock { target = (activation, instant); self.activation = activation }
    }
    var reentryResult: AudioSessionCallStart? { lock.withLock { result } }
    var sourcePermit: AudioSessionBlockingCallPermit? { lock.withLock { sourceValue?.0 } }
    var sourceCompletion: AudioSessionBlockingCallCompletion? { lock.withLock { sourceValue?.1 } }
    var activationPermit: AudioSessionBlockingCallPermit? { lock.withLock { activationValue?.0 } }
    var activationCompletion: AudioSessionBlockingCallCompletion? { lock.withLock { activationValue?.1 } }
    var sourceDeliveryCount: Int { lock.withLock { sourceCount } }
    var sourceRetirement: OutputControlRecordRetirement? { lock.withLock { retired } }
    var sourceRemovedBeforeReentry: Bool { lock.withLock { sourceRemoved } }
    var activationWasQueuedBeforeReentry: Bool { lock.withLock { targetQueued } }
    func receiveAudioSessionCompletion(permit: AudioSessionBlockingCallPermit, completion: AudioSessionBlockingCallCompletion) {
        if permit.record != source {
            let original = lock.withLock { () -> Bool in
                guard permit.record == activation, activationValue == nil else { return false }
                activationValue = (permit, completion)
                return true
            }
            // 失败诊断也经真实ingress结束链，不能在测试退出后留下自动重试。
            if original && completion.disposition != .accepted && registry.outputResourceContextSnapshot()?.poisoned != true {
                registry.executor.safetyIngress.performSyncIngress(.mediaServicesReset)
            }
            return
        }
        let queued: (ControlTaskTicket, UInt64)? = lock.withLock {
            sourceCount += 1
            sourceValue = (permit, completion)
            defer { target = nil }
            return target
        }
        guard let (ticket, instant) = queued else { return }
        // 物理terminal不等于consumer退休；使用本次原permit，不读current寻找替代票。
        let retirement = try? registry.retireOutputControlRecord(permit.record)
        let removed = registry.phase(of: permit.record) == nil
        let isQueued = registry.phase(of: ticket) == .queued
        lock.withLock { retired = retirement; sourceRemoved = removed; targetQueued = isQueued }
        clock.set(instant)
        let start = owner.invoke(ticket, receiver: self)
        lock.withLock { result = start }
    }
}

/// 只替代公开ObjC getter的底层对象，不参与registration、许可或路由Authority决策。
private final class ObjectiveCRouteDouble: NSObject {
    private let outputObject: NSObject
    private(set) var outputReads = 0
    init(outputs: NSObject) { outputObject = outputs }
    @objc var outputs: NSObject { outputReads += 1; return outputObject }
}
private final class ObjectiveCPortDouble: NSObject {
    private let uidObject: NSObject
    private let portObject: NSObject
    private let sourceObject: NSObject?
    init(uid: NSObject, port: NSObject, source: NSObject? = nil) { uidObject = uid; portObject = port; sourceObject = source }
    @objc var UID: NSObject { uidObject }
    @objc var portType: NSObject { portObject }
    @objc var selectedDataSource: NSObject? { sourceObject }
}
private final class ObjectiveCDataSourceDouble: NSObject {
    @objc let dataSourceID: NSObject
    init(_ value: NSObject) { dataSourceID = value }
}

/// Test-owned rendezvous; production keeps no hook, semaphore, or additional callback record.
private final class AudioSessionCallbackTailGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var completed = false
    func hold() { semaphore.wait() }
    func release() { semaphore.signal() }
    func markCompleted() { lock.withLock { completed = true } }
    var isCompleted: Bool { lock.withLock { completed } }
}

