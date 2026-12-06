// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AVKit
import UIKit
import XCTest
@testable import VPlayer
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class IOSPictureInPictureCoordinatorTests: XCTestCase {
    func testRetirementBeforeQueuedNativeStopCannotLeaveForegroundOnCPU() async throws {
        for replacesPresentation in [false, true] {
            let variant = replacesPresentation ? "replace" : "retire"
            func phase(_ stage: String) {
                FileHandle.standardOutput.write(Data(
                    "IOS_PIP_RETIREMENT_STAGE=\(variant).\(stage)\n".utf8))
            }
            phase("begin")
            let target = PiPTestTarget()
            let gate = GPUVideoProcessingGate()
            gate.setForeground(true)
            var handles: [FakePiPControllerHandle] = []
            let coordinator = IOSPictureInPictureCoordinator(target: target,
                supportsPictureInPicture: { true }, setPictureInPicture: { gate.setPictureInPicture($0) },
                makeController: { source, _ in
                    let handle = FakePiPControllerHandle(source: source)
                    handles.append(handle)
                    return handle
                })
            defer {
                phase("before-close")
                coordinator.close()
                phase("after-close")
            }
            var sessionStops = 0
            coordinator.onStopped = { sessionStops += 1 }
            let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
            let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 1)
            func identity(_ nonce: UInt64) -> PresentationIdentity {
                .init(sessionIdentity: session, backendIdentity: backend,
                    outputLifecycleEpoch: .init(backendIdentity: backend, outputNonce: nonce),
                    itemGeneration: .init(rawValue: nonce), presentationNonce: nonce)
            }
            phase("before-initial-install")
            coordinator.install(playerLayer: AVPlayerLayer(), identity: identity(1))
            phase("after-initial-install")
            let old = try XCTUnwrap(handles.first)
            XCTAssertNil(coordinator.nativeControllerForTesting, "A fake is never native PiP evidence")
            phase("before-start-hop")
            coordinator.receiveDidStart(old.callbackObject)
            await flushDelegateDelivery()
            phase("after-start-hop")
            XCTAssertTrue(coordinator.isActive)
            XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("PiP admission must be closed") })
            XCTAssertFalse(old.isPictureInPictureActive)
            phase("before-stop-hop")
            coordinator.receiveDidStop(old.callbackObject)
            // Native active=false can precede the queued main-actor didStop callback.
            // Retire/replace synchronously before that callback is allowed to run.
            phase("before-retirement")
            if replacesPresentation {
                coordinator.install(playerLayer: AVPlayerLayer(), identity: identity(2))
            } else {
                coordinator.retire(identity: identity(1))
            }
            phase("after-retirement")
            XCTAssertFalse(coordinator.isActive)
            XCTAssertNil(try gate.withGPUAdmission { $0.finish() }, "Retired PiP must not strand foreground work on CPU")
            await flushDelegateDelivery()
            phase("after-stop-hop")
            XCTAssertNil(try gate.withGPUAdmission { $0.finish() })
            XCTAssertEqual(sessionStops, 0, "Retiring a presentation cannot stop its replacement session")
            if replacesPresentation {
                let replacement = try XCTUnwrap(handles.last)
                XCTAssertEqual(handles.count, 2)
                phase("before-replacement-start-hop")
                coordinator.receiveDidStart(replacement.callbackObject)
                await flushDelegateDelivery()
                phase("after-replacement-start-hop")
                phase("before-stale-stop-hop")
                coordinator.receiveDidStop(old.callbackObject)
                await flushDelegateDelivery()
                phase("after-stale-stop-hop")
                XCTAssertTrue(coordinator.isActive, "A late old stop cannot retire replacement PiP")
                XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("Replacement PiP still owns activity") })
            }
        }
    }

    private func flushDelegateDelivery() async {
        await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { reply.resume() }
        }
    }

    func testRestoreIntentIsConsumedBeforeTheNextAutomaticPiPCycle() {
        let snapshot = PiPPlaybackSnapshot()
        let object = NSObject()
        let identity = ObjectIdentifier(object)
        snapshot.update(paused: false, available: true, identity: identity)
        snapshot.requestRestore(identity)
        XCTAssertTrue(snapshot.consumeRestoreIntent(identity))
        XCTAssertFalse(snapshot.consumeRestoreIntent(identity), "A later automatic PiP close is not a restore")
    }
    func testCallbackReferencePinsIdentityUntilTheActorHopFinishes() {
        weak var weakObject: NSObject?
        var reference: PiPCallbackReference<NSObject>?
        do {
            let object = NSObject()
            weakObject = object
            reference = PiPCallbackReference(object)
        }
        XCTAssertNotNil(weakObject)
        XCTAssertEqual(reference?.identity, weakObject.map(ObjectIdentifier.init))
        reference = nil
        XCTAssertNil(weakObject)
    }
    func testUnavailablePiPDoesNotStopThePlaybackTarget() {
        let target = PiPTestTarget()
        let coordinator = IOSPictureInPictureCoordinator(target: target)
        coordinator.start()
        XCTAssertNotNil(coordinator.message)
        XCTAssertEqual(target.stopCount, 0)
        XCTAssertEqual(target.pauseRequests, [])
        coordinator.close()
    }
    func testUnsupportedPiPPreparationKeepsNormalPlaybackControlsUnobstructed() {
        let target = PiPTestTarget()
        let coordinator = IOSPictureInPictureCoordinator(target: target,
            supportsPictureInPicture: { false }, makeController: { _, _ in
                XCTFail("不支持画中画时不应创建原生控制器")
                return nil
            })
        defer { coordinator.close() }
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
        coordinator.install(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer(), identity: makeIdentity(2))
        XCTAssertNil(coordinator.message)
        XCTAssertFalse(coordinator.isPossible)
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "unsupported-pip",
            streamURL: URL(fileURLWithPath: "/unsupported-pip"), title: "画中画回归夹具")
        XCTAssertTrue(IOSPlayerControlsVisibility.allowsAutoHide(state: .playing(request),
            isPresentingSettings: false, isVoiceOverRunning: false, isSceneActive: true,
            hasPlaybackMessage: coordinator.message != nil))
        coordinator.start()
        XCTAssertNotNil(coordinator.message)
        XCTAssertEqual(target.stopCount, 0)
        XCTAssertTrue(target.pauseRequests.isEmpty)
    }
    func testUnownedControllerCannotPauseOrRestoreAnotherSession() async {
        let target = PiPTestTarget()
        let coordinator = IOSPictureInPictureCoordinator(target: target)
        let controller = FakePiPControllerHandle(source: .init(playerLayer: AVPlayerLayer()))
        coordinator.receiveTransport(controller.callbackObject, playing: false)
        let restored: Bool = await withCheckedContinuation { continuation in
            coordinator.receiveRestore(controller.callbackObject) { continuation.resume(returning: $0) }
        }
        XCTAssertFalse(restored)
        XCTAssertTrue(coordinator.isPlaybackPaused(for: controller.callbackObject))
        XCTAssertFalse(coordinator.playbackTimeRange(for: controller.callbackObject).isValid)
        XCTAssertTrue(target.pauseRequests.isEmpty)
        XCTAssertEqual(target.stopCount, 0)
        coordinator.close()
    }
    func testCloseIsIdempotentAndLateDelegateStopDoesNotReopenSession() async {
        let target = PiPTestTarget()
        let controller = FakePiPControllerHandle(source: .init(playerLayer: AVPlayerLayer()))
        let coordinator = IOSPictureInPictureCoordinator(target: target,
            supportsPictureInPicture: { true }, makeController: { _, _ in controller })
        var stopped = 0
        coordinator.onStopped = { stopped += 1 }
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
        coordinator.close()
        coordinator.close()
        coordinator.receiveDidStop(controller.callbackObject)
        let restored: Bool = await withCheckedContinuation { continuation in
            coordinator.receiveRestore(controller.callbackObject) { continuation.resume(returning: $0) }
        }
        XCTAssertFalse(restored)
        XCTAssertEqual(stopped, 0)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(controller.cancelObservationCount, 1)
        XCTAssertEqual(controller.detachCount, 1)
        XCTAssertFalse(controller.detachedWhileObserving)
    }

    func testActiveAndStartingRetirementWaitForStopBeforeCreatingSuccessor() async throws {
        for startingOnly in [false, true] {
            let target = PiPTestTarget()
            let gate = GPUVideoProcessingGate()
            gate.setForeground(true)
            var handles: [FakePiPControllerHandle] = []
            let coordinator = IOSPictureInPictureCoordinator(target: target,
                supportsPictureInPicture: { true }, setPictureInPicture: { gate.setPictureInPicture($0) },
                makeController: { source, _ in
                    let handle = FakePiPControllerHandle(source: source)
                    handles.append(handle)
                    return handle
                })
            defer { coordinator.close() }
            var stopped = 0
            coordinator.onStopped = { stopped += 1 }
            coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
            await flushDelegateDelivery()
            let old = try XCTUnwrap(handles.first)
            if startingOnly {
                coordinator.start()
                XCTAssertEqual(old.startCount, 1)
            } else {
                old.isPictureInPictureActive = true
                coordinator.receiveDidStart(old.callbackObject)
                await flushDelegateDelivery()
            }
            coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
            XCTAssertEqual(handles.count, 1, "Factory must wait for the retiring controller")
            XCTAssertEqual(old.stopCount, 1)
            XCTAssertEqual(old.cancelObservationCount, 1)
            XCTAssertEqual(old.detachCount, 0)
            XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("Retiring PiP still owns activity") })
            old.isPictureInPictureActive = false
            coordinator.receiveDidStop(old.callbackObject)
            await flushDelegateDelivery()
            XCTAssertEqual(handles.count, 2)
            XCTAssertEqual(old.detachCount, 1)
            XCTAssertFalse(old.detachedWhileObserving)
            await flushDelegateDelivery()
            let replacement = try XCTUnwrap(handles.last)
            XCTAssertEqual(replacement.startCount, 1, "新控制器就绪后必须实际请求恢复画中画")
            XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("接替启动时仍须关闭 GPU") })
            coordinator.receiveDidStart(replacement.callbackObject)
            await flushDelegateDelivery()
            coordinator.receiveDidStart(old.callbackObject)
            coordinator.receiveDidStop(old.callbackObject)
            coordinator.receiveFailure(old.callbackObject)
            await flushDelegateDelivery()
            XCTAssertTrue(coordinator.isActive)
            XCTAssertEqual(replacement.stopCount, 0)
            XCTAssertEqual(stopped, 0)
            XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("Replacement PiP still owns activity") })
        }
    }

    func testFactoryFailureClearsPresentationAndProcessingActivity() async throws {
        for failsInitially in [false, true] {
            let target = PiPTestTarget()
            let gate = GPUVideoProcessingGate()
            gate.setForeground(true)
            var factoryCalls = 0
            var old: FakePiPControllerHandle?
            let coordinator = IOSPictureInPictureCoordinator(target: target,
                supportsPictureInPicture: { true }, setPictureInPicture: { gate.setPictureInPicture($0) },
                makeController: { source, _ in
                    factoryCalls += 1
                    guard !failsInitially, factoryCalls == 1 else { return nil }
                    let handle = FakePiPControllerHandle(source: source)
                    old = handle
                    return handle
                })
            defer { coordinator.close() }
            var restores = 0
            coordinator.onRestore = { reply in restores += 1; reply(true) }
            coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
            if !failsInitially {
                let old = try XCTUnwrap(old)
                old.isPictureInPictureActive = true
                coordinator.receiveDidStart(old.callbackObject)
                await flushDelegateDelivery()
                coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
                XCTAssertEqual(factoryCalls, 1)
                old.isPictureInPictureActive = false
                coordinator.receiveDidStop(old.callbackObject)
                await flushDelegateDelivery()
                XCTAssertEqual(factoryCalls, 2)
                XCTAssertEqual(old.detachCount, 1)
            }
            XCTAssertEqual(restores, failsInitially ? 0 : 1, "接替失败必须恢复全屏")
            XCTAssertFalse(coordinator.isActive)
            XCTAssertFalse(coordinator.isPossible)
            XCTAssertNil(coordinator.nativeControllerForTesting)
            XCTAssertNotNil(coordinator.message)
            coordinator.start()
            coordinator.requestPlayerTransport(paused: false, identity: makeIdentity(failsInitially ? 1 : 2))
            await flushDelegateDelivery()
            XCTAssertTrue(target.pauseRequests.isEmpty, "A failed factory cannot retain presentation authority")
            XCTAssertNil(try gate.withGPUAdmission { $0.finish() })
        }
    }

    func testNativeFactoryCannotBypassActualRuntimeCapability() {
        let supported = AVPictureInPictureController.isPictureInPictureSupported()
        let target = PiPTestTarget()
        let coordinator = IOSPictureInPictureCoordinator(target: target, supportsPictureInPicture: { true })
        defer { coordinator.close() }
        coordinator.install(playerLayer: AVPlayerLayer(player: AVPlayer()), identity: makeIdentity(1))
        let created = coordinator.nativeControllerForTesting != nil
        FileHandle.standardOutput.write(Data(
            "IOS_PIP_FACTORY_CAPABILITY supported=\(supported) controller=\(created) evidence=construction_guard_only\n".utf8))
        XCTAssertEqual(created, supported)
        if !supported {
            XCTAssertFalse(coordinator.isPossible)
            XCTAssertNotNil(coordinator.message)
        }
    }

    func testPlaybackInvalidationOnlyTargetsSampleBufferContent() throws {
        for sampleBuffer in [false, true] {
            let target = PiPTestTarget()
            var handle: FakePiPControllerHandle?
            let coordinator = IOSPictureInPictureCoordinator(target: target,
                supportsPictureInPicture: { true }, makeController: { source, _ in
                    let created = FakePiPControllerHandle(source: source)
                    handle = created
                    return created
                })
            defer { coordinator.close() }
            if sampleBuffer {
                coordinator.install(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer(), identity: makeIdentity(1))
            } else {
                coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
            }
            let created = try XCTUnwrap(handle)
            XCTAssertEqual(created.invalidationCount, sampleBuffer ? 1 : 0)
            coordinator.update(state: .idle, paused: true)
            XCTAssertEqual(created.invalidationCount, sampleBuffer ? 2 : 0)
        }
    }

    func testReplacementWaitsForReadinessAndKeepsOnlyTheLatestPresentation() async throws {
        let target = PiPTestTarget()
        var handles: [FakePiPControllerHandle] = []
        let coordinator = IOSPictureInPictureCoordinator(target: target,
            supportsPictureInPicture: { true }, makeController: { source, _ in
                let handle = FakePiPControllerHandle(source: source)
                handle.isPossible = handles.isEmpty
                handles.append(handle)
                return handle
            })
        defer { coordinator.close() }
        coordinator.install(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer(), identity: makeIdentity(1))
        let old = try XCTUnwrap(handles.first)
        old.isPictureInPictureActive = true
        coordinator.receiveDidStart(old.callbackObject)
        await flushDelegateDelivery()
        coordinator.retire(identity: makeIdentity(1))
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
        coordinator.retire(identity: makeIdentity(2))
        let latestLayer = AVPlayerLayer()
        coordinator.install(playerLayer: latestLayer, identity: makeIdentity(3))
        XCTAssertEqual(handles.count, 1)
        old.isPictureInPictureActive = false
        coordinator.receiveDidStop(old.callbackObject)
        await flushDelegateDelivery()
        await flushDelegateDelivery()
        let waiting = try XCTUnwrap(handles.last)
        XCTAssertEqual(handles.count, 2)
        XCTAssertTrue(waiting.contentSource?.playerLayer === latestLayer)
        XCTAssertEqual(waiting.startCount, 0)

        // 等待就绪期间再次替换，恢复意图也应交给最新画面。
        coordinator.install(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer(), identity: makeIdentity(4))
        await flushDelegateDelivery()
        let replacement = try XCTUnwrap(handles.last)
        XCTAssertEqual(handles.count, 3)
        XCTAssertEqual(waiting.detachCount, 1)
        replacement.sendPossibility(true)
        replacement.sendPossibility(true)
        await flushDelegateDelivery()
        XCTAssertEqual(replacement.startCount, 1)
        XCTAssertEqual(waiting.startCount, 0)
        coordinator.receiveDidStart(replacement.callbackObject)
        await flushDelegateDelivery()
        XCTAssertTrue(coordinator.isActive)
        XCTAssertEqual(target.stopCount, 0)
    }

    func testReturningToFullScreenCancelsReplacementDuringRetirementAndReadiness() async throws {
        for restoreWhileRetiring in [true, false] {
            let target = PiPTestTarget()
            var handles: [FakePiPControllerHandle] = []
            let coordinator = IOSPictureInPictureCoordinator(target: target,
                supportsPictureInPicture: { true }, makeController: { source, _ in
                    let handle = FakePiPControllerHandle(source: source)
                    handle.isPossible = handles.isEmpty
                    handles.append(handle)
                    return handle
                })
            defer { coordinator.close() }
            coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
            let old = try XCTUnwrap(handles.first)
            old.isPictureInPictureActive = true
            coordinator.receiveDidStart(old.callbackObject)
            await flushDelegateDelivery()
            coordinator.retire(identity: makeIdentity(1))
            if restoreWhileRetiring { coordinator.stopForRestoration() }
            old.isPictureInPictureActive = false
            coordinator.receiveDidStop(old.callbackObject)
            await flushDelegateDelivery()
            coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
            await flushDelegateDelivery()
            if !restoreWhileRetiring { coordinator.stopForRestoration() }
            let replacement = try XCTUnwrap(handles.last)
            replacement.sendPossibility(true)
            await flushDelegateDelivery()
            XCTAssertEqual(replacement.startCount, 0, "返回全屏不能被迟到的就绪回调覆盖")
            XCTAssertFalse(coordinator.isActive)
            // 用户恢复完成后，未来转入后台仍允许系统重新开启画中画。
            coordinator.receiveDidStart(replacement.callbackObject)
            await flushDelegateDelivery()
            XCTAssertTrue(coordinator.isActive)
        }
    }

    func testReplacementStartFailureRestoresFullScreenWithoutClosingPlayback() async throws {
        for deliversStopAfterFailure in [false, true] {
            let target = PiPTestTarget()
            var handles: [FakePiPControllerHandle] = []
            let coordinator = IOSPictureInPictureCoordinator(target: target,
                supportsPictureInPicture: { true }, makeController: { source, _ in
                    let handle = FakePiPControllerHandle(source: source)
                    handles.append(handle)
                    return handle
                })
            defer { coordinator.close() }
            var restores = 0
            var stops = 0
            coordinator.onRestore = { reply in restores += 1; reply(true) }
            coordinator.onStopped = { stops += 1 }
            coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
            let old = try XCTUnwrap(handles.first)
            old.isPictureInPictureActive = true
            coordinator.receiveDidStart(old.callbackObject)
            await flushDelegateDelivery()
            coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
            old.isPictureInPictureActive = false
            coordinator.receiveDidStop(old.callbackObject)
            await flushDelegateDelivery()
            await flushDelegateDelivery()
            let replacement = try XCTUnwrap(handles.last)
            XCTAssertEqual(replacement.startCount, 1)
            coordinator.receiveFailure(replacement.callbackObject)
            await flushDelegateDelivery()
            XCTAssertEqual(restores, 1)
            XCTAssertNotNil(coordinator.message)
            if deliversStopAfterFailure {
                coordinator.receiveDidStop(replacement.callbackObject)
                await flushDelegateDelivery()
            }
            replacement.sendPossibility(true)
            await flushDelegateDelivery()
            XCTAssertEqual(replacement.startCount, 1, "失败后不能反复自动重试")
            XCTAssertEqual(stops, 0)
            coordinator.receiveDidStart(replacement.callbackObject)
            await flushDelegateDelivery()
            XCTAssertTrue(coordinator.isActive, "接替失败不能阻止之后的自动画中画")
            coordinator.receiveDidStop(replacement.callbackObject)
            await flushDelegateDelivery()
            XCTAssertEqual(stops, 1, "新的画中画周期关闭时应正常关闭会话")
        }
    }

    func testCloseDuringReplacementDiscardsPendingWindow() async throws {
        let target = PiPTestTarget()
        var handles: [FakePiPControllerHandle] = []
        let coordinator = IOSPictureInPictureCoordinator(target: target,
            supportsPictureInPicture: { true }, makeController: { source, _ in
                let handle = FakePiPControllerHandle(source: source)
                handles.append(handle)
                return handle
            })
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
        let old = try XCTUnwrap(handles.first)
        old.isPictureInPictureActive = true
        coordinator.receiveDidStart(old.callbackObject)
        await flushDelegateDelivery()
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
        coordinator.close()
        coordinator.receiveDidStop(old.callbackObject)
        await flushDelegateDelivery()
        XCTAssertEqual(handles.count, 1)
        XCTAssertFalse(coordinator.isActive)
    }

    func testNativeRestorationDuringRetirementCancelsReplacementStart() async throws {
        let target = PiPTestTarget()
        var handles: [FakePiPControllerHandle] = []
        let coordinator = IOSPictureInPictureCoordinator(target: target,
            supportsPictureInPicture: { true }, makeController: { source, _ in
                let handle = FakePiPControllerHandle(source: source)
                handles.append(handle)
                return handle
            })
        defer { coordinator.close() }
        var restores = 0
        coordinator.onRestore = { reply in restores += 1; reply(true) }
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
        let old = try XCTUnwrap(handles.first)
        old.isPictureInPictureActive = true
        coordinator.receiveDidStart(old.callbackObject)
        await flushDelegateDelivery()
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
        let restored = await withCheckedContinuation { reply in
            coordinator.receiveRestore(old.callbackObject) { reply.resume(returning: $0) }
        }
        XCTAssertTrue(restored)
        old.isPictureInPictureActive = false
        coordinator.receiveDidStop(old.callbackObject)
        await flushDelegateDelivery()
        await flushDelegateDelivery()
        XCTAssertEqual(restores, 1)
        XCTAssertEqual(handles.last?.startCount, 0)
        let replacement = try XCTUnwrap(handles.last)
        coordinator.receiveDidStart(replacement.callbackObject)
        await flushDelegateDelivery()
        XCTAssertTrue(coordinator.isActive, "全屏恢复意图不能阻止后续的自动画中画")
    }

    func testQueuedRestoreIntentSurvivesAnAlreadyInactivePresentationRetirement() async throws {
        let target = PiPTestTarget()
        var handles: [FakePiPControllerHandle] = []
        let coordinator = IOSPictureInPictureCoordinator(target: target,
            supportsPictureInPicture: { true }, makeController: { source, _ in
                let handle = FakePiPControllerHandle(source: source)
                handles.append(handle)
                return handle
            })
        defer { coordinator.close() }
        var restores = 0
        coordinator.onRestore = { reply in restores += 1; reply(true) }
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(1))
        let old = try XCTUnwrap(handles.first)
        coordinator.receiveDidStart(old.callbackObject)
        await flushDelegateDelivery()
        coordinator.receiveDidStop(old.callbackObject)
        coordinator.receiveRestore(old.callbackObject) { _ in }
        coordinator.install(playerLayer: AVPlayerLayer(), identity: makeIdentity(2))
        await flushDelegateDelivery()
        XCTAssertEqual(restores, 1, "退休控制器前必须兑现已经到达的全屏恢复请求")
        XCTAssertEqual(handles.last?.startCount, 0)
    }

    func testWillStartPictureInPictureClosesGPUAdmissionBeforeDidStart() throws {
        let target = PiPTestTarget()
        let gate = GPUVideoProcessingGate()
        gate.setForeground(true)
        var handle: FakePiPControllerHandle?
        let coordinator = IOSPictureInPictureCoordinator(
            target: target,
            supportsPictureInPicture: { true },
            setPictureInPicture: { gate.setPictureInPicture($0) },
            makeController: { source, _ in
                let created = FakePiPControllerHandle(source: source)
                handle = created
                return created
            }
        )
        defer { coordinator.close() }

        coordinator.install(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer(), identity: makeIdentity(1))
        let installed = try XCTUnwrap(handle)
        XCTAssertNil(try gate.withGPUAdmission { $0.finish() })

        // Automatic Home-Screen PiP enters via willStart without calling coordinator.start().
        coordinator.receiveWillStart(installed.callbackObject)
        XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("willStart must close GPU before transition") })
    }

    private func makeIdentity(_ nonce: UInt64) -> PresentationIdentity {
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 1)
        return .init(sessionIdentity: session, backendIdentity: backend,
            outputLifecycleEpoch: .init(backendIdentity: backend, outputNonce: nonce),
            itemGeneration: .init(rawValue: nonce), presentationNonce: nonce)
    }
}

@MainActor
final class FakePiPControllerHandle: PiPControllerHandle {
    let callbackObject: AnyObject = NSObject()
    var nativeController: AVPictureInPictureController? { nil }
    var contentSource: AVPictureInPictureController.ContentSource?
    var isPictureInPictureActive = false
    var isPossible = true
    private var possibleChange: (@Sendable (Bool) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var invalidationCount = 0
    private(set) var cancelObservationCount = 0
    private(set) var detachCount = 0
    private(set) var detachedWhileObserving = false
    init(source: AVPictureInPictureController.ContentSource) { contentSource = source }
    func observePossibility(_ change: @escaping @Sendable (Bool) -> Void) {
        possibleChange = change
        change(isPossible)
    }
    func sendPossibility(_ possible: Bool) {
        isPossible = possible
        possibleChange?(possible)
    }
    func cancelObservation() {
        guard possibleChange != nil else { return }
        possibleChange = nil
        cancelObservationCount += 1
    }
    func startPictureInPicture() { startCount += 1 }
    func stopPictureInPicture() { stopCount += 1 }
    func invalidatePlaybackState() { invalidationCount += 1 }
    func detach() {
        detachedWhileObserving = possibleChange != nil
        cancelObservation()
        detachCount += 1
        contentSource = nil
    }
}

@MainActor
final class PiPTestTarget: NowPlayingPlaybackTarget {
    var stopCount = 0
    var pauseRequests: [Bool] = []
    func setPausedFromNowPlaying(_ paused: Bool) async { pauseRequests.append(paused) }
    func stopFromNowPlaying() async { stopCount += 1 }
}
