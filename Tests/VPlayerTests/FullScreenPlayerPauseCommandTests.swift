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
final class FullScreenPlayerPauseCommandTests: XCTestCase, FullScreenPlayerTestHelpers {
    func testRejectedPlayDuringInterruptionDoesNotSwallowNextExplicitPlay() async throws {
        let fixture = ControllerRecoveryFixture(channelID: "interrupted-manual-pause",
            owner: RecordingPlaybackAudioSessionOwner())
        let model = FullScreenPlayerViewModel(request: fixture.request, engine: fixture.controller,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            presentationMount: DefaultPlaybackPresentationMount(), settings: makeSettings())
        model.start()
        do {
            try await eventually { fixture.first.snapshot().starts.count == 1 }
            fixture.first.emit(.ready(readinessCycle: 0))
            try await eventually { model.state == .playing(fixture.request) }
            await model.setPausedFromNowPlaying(true)
            try await eventually { model.state == .paused(fixture.request) }
            fixture.owner.monitor.emit(.interruptionBegan)
            try await eventually { await fixture.controller.audioSessionInterruptedForTesting }
            await model.setPausedFromNowPlaying(false)
            XCTAssertTrue(model.isPaused, "被系统阻止的播放不能把按钮变成暂停")
            XCTAssertNotNil(model.playbackControlMessage)
            await model.setPausedFromNowPlaying(false)
            XCTAssertTrue(model.isPaused, "重复被拒也不能留下等待播放确认的意图")
            XCTAssertEqual(fixture.owner.sdk.activateCallCount, 1)
            fixture.owner.monitor.emit(.interruptionEnded(shouldResume: false))
            try await eventually { !(await fixture.controller.audioSessionInterruptedForTesting) }
            await model.setPausedFromNowPlaying(false)
            try await eventually { fixture.successor.snapshot().starts.count == 1 }
            let cycle = await fixture.controller.readinessCycleForTesting
            fixture.successor.emit(.ready(readinessCycle: cycle))
            try await eventually { model.state == .playing(fixture.request) && !model.isPaused }
            XCTAssertNil(model.playbackControlMessage)
        } catch {
            await model.stop()
            throw error
        }
        await model.stop()
        await fixture.owner.registry.joinOwnedTerminalCleanup()
    }

    func testRejectedSystemPlayDuringRecoveryKeepsVisiblePauseAction() async throws {
        let fixture = ControllerRecoveryFixture(channelID: "rejected-play-while-recovering",
            owner: RecordingPlaybackAudioSessionOwner())
        let model = FullScreenPlayerViewModel(request: fixture.request, engine: fixture.controller,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            presentationMount: DefaultPlaybackPresentationMount(), settings: makeSettings())
        model.start()
        do {
            try await eventually { fixture.first.snapshot().starts.count == 1 }
            fixture.first.emit(.ready(readinessCycle: 0))
            try await eventually { model.state == .playing(fixture.request) }
            fixture.owner.monitor.emit(.interruptionBegan)
            try await eventually { model.state == .recovering(fixture.request) }
            await model.setPausedFromNowPlaying(false)
            XCTAssertNotNil(model.playbackControlMessage)
            XCTAssertFalse(model.isPaused, "恢复期间仍显示暂停，允许用户取消自动恢复")
            model.togglePause()
            try await eventually {
                model.state == .paused(fixture.request) &&
                    fixture.owner.registry.executor.safetyIngress.snapshot.userPaused
            }
            fixture.owner.monitor.emit(.interruptionEnded(shouldResume: true))
            try await eventually { !(await fixture.controller.audioSessionInterruptedForTesting) }
            XCTAssertTrue(model.isPaused)
            XCTAssertEqual(fixture.owner.sdk.activateCallCount, 1)
            XCTAssertTrue(fixture.successor.snapshot().starts.isEmpty,
                "可见的暂停按钮必须发送暂停，不能因上次播放被拒而错误发送播放")
        } catch {
            await model.stop()
            throw error
        }
        await model.stop()
        await fixture.owner.registry.joinOwnedTerminalCleanup()
    }

    func testRejectedCommandKeepsLatestTailAndDuplicatePauseNeedsNoNewStateEvent() async throws {
        for latestPause in [true, false] {
            let gate = ViewModelAsyncGate()
            let engine = AcknowledgedViewModelPlaybackEngine(gate: gate)
            let request = makeRequest()
            let model = FullScreenPlayerViewModel(request: request, engine: engine,
                presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
            model.start()
            try await eventually { await engine.hasSubscriber }
            await engine.emit(state: .preparing(request))
            try await eventually { model.state == .preparing(request) }
            await engine.emit(state: .paused(request))
            try await eventually { model.isPaused }
            model.togglePause()
            try await eventually { await gate.hasWaiter }
            model.togglePause()
            if !latestPause { model.togglePause() }
            let drain = Task { await model.setPausedFromNowPlaying(latestPause) }
            await gate.open(); await drain.value
            let targets = await engine.targets
            XCTAssertEqual(targets, [false, latestPause], "被拒的头部不能吞掉尚未发出的尾部")
            XCTAssertTrue(model.isPaused, "命令结束后仍以实际暂停状态显示，不能把准入当成已经播放")
            XCTAssertNil(model.playbackControlMessage, "旧拒绝不能覆盖后继操作")
            await engine.emit(state: .playing(request))
            try await eventually { model.state == .playing(request) }
            XCTAssertFalse(model.isPaused, "已接受的重复暂停不应等待被状态流去重的确认")
            await model.stop()
        }
    }

    func testAcceptedCommandDoesNotRequireAnUncoalescedTargetStateToAllowRetry() async throws {
        let gate = ViewModelAsyncGate()
        await gate.open()
        let engine = AcknowledgedViewModelPlaybackEngine(gate: gate, firstResult: .accepted)
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
        model.start()
        try await eventually { await engine.hasSubscriber }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .paused(request))
        try await eventually { model.isPaused }
        await model.setPausedFromNowPlaying(false)
        // 核心接受恢复后又被系统打断；paused 相同值被合并，没有新状态事件。
        XCTAssertTrue(model.isPaused)
        await model.setPausedFromNowPlaying(false)
        var targets = await engine.targets
        XCTAssertEqual(targets, [false, false])
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        XCTAssertFalse(model.isPaused)
        model.togglePause()
        await model.setPausedFromNowPlaying(true)
        targets = await engine.targets
        XCTAssertEqual(targets, [false, false, true], "恢复已进入准备时，按钮必须发暂停而非再次播放")
        await model.stop()
    }

    func testSystemPauseCancelsAcceptedResumeBeforeAudioActivationReturns() async throws {
        let fixture = ControllerRecoveryFixture(channelID: "pause-accepted-audio-resume",
            owner: RecordingPlaybackAudioSessionOwner(deferFirstExplicitResume: true))
        let model = FullScreenPlayerViewModel(request: fixture.request, engine: fixture.controller,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            presentationMount: DefaultPlaybackPresentationMount(), settings: makeSettings())
        model.start()
        do {
            try await eventually { fixture.first.snapshot().starts.count == 1 }
            fixture.first.emit(.ready(readinessCycle: 0))
            try await eventually { model.state == .playing(fixture.request) }
            fixture.owner.monitor.emit(.interruptionBegan)
            try await eventually { await fixture.controller.audioSessionInterruptedForTesting }
            fixture.owner.monitor.emit(.interruptionEnded(shouldResume: false))
            try await eventually { model.state == .paused(fixture.request) }
            await model.setPausedFromNowPlaying(false)
            try await eventually { fixture.owner.sdk.activateCallCount == 2 }
            XCTAssertTrue(model.isPaused, "准入不等于已经恢复播放")
            await model.setPausedFromNowPlaying(true)
            XCTAssertTrue(fixture.owner.registry.executor.safetyIngress.snapshot.userPaused,
                "实际仍为暂停时，系统 Pause 也必须送达核心以撤回已接受的恢复")
            fixture.owner.completeDeferredExplicitResume()
            try await eventually {
                guard let context = fixture.owner.registry.outputResourceContextSnapshot() else { return false }
                return context.pendingActivationCall == nil
            }
            XCTAssertTrue(fixture.successor.snapshot().starts.isEmpty)
            XCTAssertTrue(model.isPaused)
        } catch {
            fixture.owner.completeDeferredExplicitResume()
            await model.stop()
            throw error
        }
        await model.stop()
        await fixture.owner.registry.joinOwnedTerminalCleanup()
    }

    func testAcceptedAudioResumeSupersededByNewInterruptionAllowsNextPlay() async throws {
        let fixture = ControllerRecoveryFixture(channelID: "accepted-play-interrupted-again",
            owner: RecordingPlaybackAudioSessionOwner(deferFirstExplicitResume: true))
        let model = FullScreenPlayerViewModel(request: fixture.request, engine: fixture.controller,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            presentationMount: DefaultPlaybackPresentationMount(), settings: makeSettings())
        model.start()
        do {
            try await eventually { fixture.first.snapshot().starts.count == 1 }
            fixture.first.emit(.ready(readinessCycle: 0))
            try await eventually { model.state == .playing(fixture.request) }
            await model.setPausedFromNowPlaying(true)
            try await eventually { model.state == .paused(fixture.request) }
            fixture.owner.monitor.emit(.interruptionBegan)
            try await eventually { await fixture.controller.audioSessionInterruptedForTesting }
            fixture.owner.monitor.emit(.interruptionEnded(shouldResume: false))
            try await eventually { !(await fixture.controller.audioSessionInterruptedForTesting) }
            await model.setPausedFromNowPlaying(false)
            try await eventually { fixture.owner.sdk.activateCallCount == 2 }
            fixture.owner.monitor.emit(.interruptionBegan)
            try await eventually { await fixture.controller.audioSessionInterruptedForTesting }
            await model.setPausedFromNowPlaying(false)
            XCTAssertTrue(model.isPaused)
            XCTAssertNotNil(model.playbackControlMessage)
            fixture.owner.monitor.emit(.interruptionEnded(shouldResume: false))
            try await eventually { !(await fixture.controller.audioSessionInterruptedForTesting) }
            await model.setPausedFromNowPlaying(false)
            XCTAssertTrue(model.isPaused, "旧 SDK 未返回时，重试被拒仍应保留播放入口")
            XCTAssertEqual(fixture.owner.sdk.activateCallCount, 2)
            fixture.owner.completeDeferredExplicitResume()
            // 原 SDK 激活已失效，但仍需真实返回并完成排空，才能测试下一次可执行的播放。
            try await eventually {
                guard let context = fixture.owner.registry.outputResourceContextSnapshot() else { return false }
                return fixture.owner.registry.isTerminal(context.reservation.workGroup)
            }
            await model.setPausedFromNowPlaying(false)
            try await eventually { fixture.successor.snapshot().starts.count == 1 }
            let cycle = await fixture.controller.readinessCycleForTesting
            fixture.successor.emit(.ready(readinessCycle: cycle))
            try await eventually { model.state == .playing(fixture.request) && !model.isPaused }
            XCTAssertEqual(fixture.owner.sdk.activateCallCount, 3)
            XCTAssertEqual(fixture.outputConcurrency.maximum, 1)
            XCTAssertNil(model.playbackControlMessage)
        } catch {
            fixture.owner.completeDeferredExplicitResume()
            await model.stop()
            throw error
        }
        await model.stop()
        await fixture.owner.registry.joinOwnedTerminalCleanup()
    }

    func testResumeAcknowledgementBeforeOrAfterReturnDoesNotMaskLaterSystemPause() async throws {
        for (acknowledgementFirst, preparationDelivered) in [(true, true), (false, true), (true, false), (false, false)] {
            let gate = ViewModelAsyncGate()
            let engine = ControlledViewModelPlaybackEngine(pauseGates: [1: gate])
            let request = makeRequest()
            let model = FullScreenPlayerViewModel(request: request, engine: engine,
                presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
            model.start()
            try await eventually { await engine.subscriberCount == 1 }
            if preparationDelivered {
                await engine.emit(state: .preparing(request))
                try await eventually { model.state == .preparing(request) }
            }
            await engine.emit(state: .paused(request))
            try await eventually { model.isPaused }
            let resume = Task { await model.setPausedFromNowPlaying(false) }
            try await eventually { await gate.hasWaiter }
            if !acknowledgementFirst { await gate.open(); await resume.value }
            await engine.emit(state: .playing(request))
            try await eventually { model.state == .playing(request) }
            if acknowledgementFirst { await gate.open(); await resume.value }
            await engine.emit(state: .recovering(request))
            try await eventually { model.state == .recovering(request) }
            await engine.emit(state: .paused(request))
            try await eventually { model.state == .paused(request) }
            XCTAssertTrue(model.isPaused, "已确认的旧播放意图不能掩盖系统暂停")
            await model.setPausedFromNowPlaying(false)
            let operations = await engine.operations.filter { $0 == "pause:false:start" }
            XCTAssertEqual(operations.count, 2, "系统暂停后一次 Play 必须重新进入引擎")
            await model.stop()
        }
    }

    func testAcknowledgedResumeKeepsSystemPauseThatArrivesBeforeCommandReturn() async throws {
        let gate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGates: [1: gate])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .paused(request))
        try await eventually { model.isPaused }
        let resume = Task { await model.setPausedFromNowPlaying(false) }
        try await eventually { await gate.hasWaiter }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        await engine.emit(state: .paused(request))
        try await eventually { model.state == .paused(request) }
        XCTAssertTrue(model.isPaused, "系统暂停不必等待已经确认的命令完成收尾")
        let nextResume = Task { await model.setPausedFromNowPlaying(false) }
        try await eventually { !model.isPaused }
        await gate.open(); await resume.value
        await nextResume.value
        let operations = await engine.operations.filter { $0 == "pause:false:start" }
        XCTAssertEqual(operations.count, 2)
        await model.stop()
    }

    func testBurstReturningToAcknowledgedTargetDoesNotWaitForDuplicateEngineEvent() async throws {
        let gate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGates: [1: gate])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        model.togglePause()
        try await eventually { await gate.hasWaiter }
        model.togglePause(); model.togglePause()
        await engine.emit(state: .paused(request))
        try await eventually { model.state == .paused(request) }
        let drain = Task { await model.setPausedFromNowPlaying(true) }
        await gate.open(); await drain.value
        var operations = await engine.operations.filter { $0 == "pause:true:start" }
        XCTAssertEqual(operations.count, 1, "尾部相同目标沿用已完成的命令")
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        XCTAssertFalse(model.isPaused, "之后的新系统状态不能被重复的等待意图遮蔽")
        await model.setPausedFromNowPlaying(true)
        operations = await engine.operations.filter { $0 == "pause:true:start" }
        XCTAssertEqual(operations.count, 2)
        await model.stop()
    }

    func testInitialConnectionHidesPauseButRebufferingPreservesLatestIntent() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .buffering(request))
        try await eventually { model.state == .buffering(request) }
        XCTAssertFalse(model.canControlPlayback)
        model.togglePause()
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        for state in [PlaybackState.buffering(request), .recovering(request)] {
            await engine.emit(state: state)
            try await eventually { model.state == state }
            XCTAssertTrue(model.canControlPlayback)
            await model.setPausedFromNowPlaying(true)
            XCTAssertTrue(model.isPaused)
            await engine.emit(state: .playing(request))
            try await eventually { model.state == .playing(request) }
            XCTAssertTrue(model.isPaused, "迟到的播放状态不能撤销暂停意图")
            await model.setPausedFromNowPlaying(false)
            XCTAssertFalse(model.isPaused)
        }
        let pauses = await engine.operations.filter { $0.hasPrefix("pause:") }
        XCTAssertEqual(pauses, ["pause:true:start", "pause:true:end", "pause:false:start", "pause:false:end",
                               "pause:true:start", "pause:true:end", "pause:false:start", "pause:false:end"])
        await model.stop()
    }

    func testRemoteCommandsPreserveCompletedIntentUntilAuthoritativeAcknowledgementAfterRetry() async throws {
        for initiallyPaused in [false, true] {
            let engine = ControlledViewModelPlaybackEngine()
            let request = makeRequest()
            let model = FullScreenPlayerViewModel(
                request: request, engine: engine,
                presentationStreamProvider: { Self.finishedPresentationStream() },
                settings: makeSettings()
            )
            model.start()
            try await eventually { await engine.playCount == 1 }
            await engine.emit(state: .preparing(request))
            try await eventually { model.state == .preparing(request) }
            await engine.emit(state: .playing(request))
            try await eventually { model.state == .playing(request) }

            let failure = retryableFailure()
            await engine.emit(state: .failed(failure))
            try await eventually { model.state == .failed(failure) }
            model.retry()
            try await eventually { await engine.playCount == 2 }
            // Preparation can be coalesced out of the production state stream.
            // Leave the local retry synchronization gate closed intentionally.
            let staleState: PlaybackState = initiallyPaused ? .paused(request) : .playing(request)
            await engine.emit(state: staleState)
            try await eventually { model.state == staleState }

            let firstTarget = !initiallyPaused
            await model.setPausedFromNowPlaying(firstTarget)
            XCTAssertEqual(model.state, staleState, "The engine has returned without acknowledging its command")
            await model.setPausedFromNowPlaying(firstTarget)
            let duplicateOperations = await engine.operations.filter { $0.hasPrefix("pause:") }
            XCTAssertEqual(duplicateOperations, [
                "pause:\(firstTarget):start", "pause:\(firstTarget):end",
            ], "A completed but unacknowledged command remains the desired intent")

            await model.setPausedFromNowPlaying(initiallyPaused)
            let oppositeOperations = await engine.operations.filter { $0.hasPrefix("pause:") }
            XCTAssertEqual(oppositeOperations, [
                "pause:\(firstTarget):start", "pause:\(firstTarget):end",
                "pause:\(initiallyPaused):start", "pause:\(initiallyPaused):end",
            ], "Stale visible state must not discard the later opposite command")

            // A delayed acknowledgement of the first command also cannot
            // replace the final intent, even after the physical queue drains.
            let lateState: PlaybackState = firstTarget ? .paused(request) : .playing(request)
            await engine.emit(state: lateState)
            try await eventually { model.state == lateState }
            await model.setPausedFromNowPlaying(initiallyPaused)
            let lateOperations = await engine.operations.filter { $0.hasPrefix("pause:") }
            XCTAssertEqual(lateOperations, oppositeOperations)
            await model.stop()
        }
    }

    func testSuspendedPauseCoalescesAThousandCommandsToCurrentAndLatestIntent() async throws {
        let gate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGates: [1: gate])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.playCount == 1 }
        await engine.emit(state: .preparing(request))
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        model.togglePause()
        try await eventually { await gate.hasWaiter }
        for _ in 0..<1_000 { model.togglePause() }
        let drain = Task { await model.setPausedFromNowPlaying(true) }
        await gate.open()
        await drain.value
        let operations = await engine.operations.filter { $0.hasPrefix("pause:") }
        XCTAssertLessThanOrEqual(operations.count, 4, "Only the running command and latest queued intent may execute")
        XCTAssertEqual(operations.last, "pause:true:end")
        await model.stop()
    }

    func testRetryCancelsHeldWorkerAndStartsOneUncancelledSuccessor() async throws {
        let gate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGates: [1: gate])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.playCount == 1 }
        await engine.emit(state: .preparing(request))
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        model.togglePause()
        try await eventually { await gate.hasWaiter }
        model.togglePause() // A second intent queues behind the held command.
        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        try await eventually { await engine.playCount == 2 }
        await engine.emit(state: .preparing(request))
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        model.togglePause() // Retain one G2 intent while canceled G1 returns.
        await gate.open()
        try await eventually { await engine.completedPauseCancellationStates.count == 2 }
        let cancellations = await engine.completedPauseCancellationStates
        XCTAssertEqual(cancellations, [true, false], "Retry revokes G1 and gives its one successor a fresh task capability")
        await model.stop()
    }

    func testRapidPauseTogglesRetireExactCommandsAndReconcileAcknowledgements() async throws {
        let firstPauseGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGates: [1: firstPauseGate])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        model.togglePause()

        try await eventually { await firstPauseGate.hasWaiter }
        await firstPauseGate.open()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 4
        }

        let pauseOperations = await engine.operations.filter { $0.hasPrefix("pause:") }
        XCTAssertEqual(pauseOperations, [
            "pause:true:start",
            "pause:true:end",
            "pause:false:start",
            "pause:false:end",
        ])

        await engine.emit(state: .paused(request))
        try await eventually { model.state == .paused(request) }
        model.togglePause()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 6
        }
        var completedPauseOperations = await engine.operations.filter {
            $0.hasPrefix("pause:")
        }
        XCTAssertEqual(Array(completedPauseOperations.suffix(2)), [
            "pause:true:start",
            "pause:true:end",
        ])

        model.togglePause()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 8
        }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        await engine.emit(state: .paused(request))
        try await eventually { model.state == .paused(request) }
        model.togglePause()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 10
        }
        completedPauseOperations = await engine.operations.filter {
            $0.hasPrefix("pause:")
        }
        XCTAssertEqual(Array(completedPauseOperations.suffix(2)), [
            "pause:false:start",
            "pause:false:end",
        ])
    }

    func testDuplicatePlayingDoesNotOverwriteExpectedPauseIntent() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        try await eventually {
            await engine.operations.contains("pause:true:end")
        }
        await engine.emit(state: .playing(request))
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 4
        }

        let pauseOperations = await engine.operations.filter { $0.hasPrefix("pause:") }
        XCTAssertEqual(pauseOperations, [
            "pause:true:start",
            "pause:true:end",
            "pause:false:start",
            "pause:false:end",
        ])
    }

    func testPausedEventWhileResumePendingDoesNotOverwriteFinalResumeIntent() async throws {
        let resumeGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGates: [2: resumeGate])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        try await eventually {
            await engine.operations.contains("pause:true:end")
        }
        model.togglePause()
        try await eventually { await resumeGate.hasWaiter }
        await engine.emit(state: .paused(request))
        try await eventually { model.state == .paused(request) }

        await resumeGate.open()
        try await eventually {
            await engine.operations.contains("pause:false:end")
        }
        model.togglePause()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 6
        }

        let pauseOperations = await engine.operations.filter { $0.hasPrefix("pause:") }
        XCTAssertEqual(pauseOperations, [
            "pause:true:start",
            "pause:true:end",
            "pause:false:start",
            "pause:false:end",
            "pause:true:start",
            "pause:true:end",
        ])
    }

    func testRetryResetsPauseIntentAndNewPreparingEnablesStateSynchronization() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        model.togglePause()
        try await eventually {
            await engine.operations.contains("pause:true:end")
        }

        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        try await eventually { await engine.playCount == 2 }
        await engine.emit(state: .paused(request))
        try await eventually { model.state == .paused(request) }
        model.togglePause()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 4
        }

        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .paused(request))
        try await eventually { model.state == .paused(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }
        model.togglePause()
        try await eventually {
            await engine.operations.filter { $0.hasPrefix("pause:") }.count == 6
        }

        let pauseOperations = await engine.operations.filter { $0.hasPrefix("pause:") }
        XCTAssertEqual(pauseOperations, [
            "pause:true:start",
            "pause:true:end",
            "pause:true:start",
            "pause:true:end",
            "pause:true:start",
            "pause:true:end",
        ])
    }

    func testRetryPreventsCancelledQueuedPauseFromCrossingPlaybackGeneration() async throws {
        let firstPauseGate = ViewModelAsyncGate()
        let stalePauseGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGates: [
            1: firstPauseGate,
            2: stalePauseGate,
        ])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        model.togglePause()
        try await eventually { await firstPauseGate.hasWaiter }

        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        try await eventually { await engine.playCount == 2 }
        await firstPauseGate.open()
        try await eventually {
            await engine.operations.contains("pause:true:end")
        }

        var stalePauseStarted = false
        for _ in 0..<200 {
            if await stalePauseGate.hasWaiter {
                stalePauseStarted = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(stalePauseStarted)

        await stalePauseGate.open()
        if stalePauseStarted {
            try await eventually {
                await engine.operations.contains("pause:false:end")
            }
        }
        await model.stop()
    }

    func testStopWaitsForSuspendedPauseBeforeStoppingEngine() async throws {
        let pauseGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(pauseGate: pauseGate)
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        try await eventually { await pauseGate.hasWaiter }
        let stopFinished = ViewModelFlag()
        let stop = Task {
            await model.stop()
            stopFinished.set()
        }
        await Task.yield()

        XCTAssertFalse(stopFinished.value)
        await pauseGate.open()
        await stop.value
        let operations = await engine.operations
        let pauseEnd = try XCTUnwrap(operations.firstIndex(of: "pause:true:end"))
        let stopStart = try XCTUnwrap(operations.firstIndex(of: "stop:start"))
        XCTAssertLessThan(pauseEnd, stopStart)
    }

    func testFailureReleasesSuspendedPauseOwnershipBeforeStop() async throws {
        let pauseGate = ViewModelAsyncGate()
        let stopGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(
            stopGate: stopGate,
            pauseGates: [1: pauseGate]
        )
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        try await eventually { await pauseGate.hasWaiter }
        let failure = PlaybackFailure(
            code: "playback.failed",
            userMessage: "Playback failed"
        )
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }

        let stop = Task { await model.stop() }
        var stopReachedEngineWhilePauseWasSuspended = false
        for _ in 0..<200 {
            if await stopGate.hasWaiter {
                stopReachedEngineWhilePauseWasSuspended = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(stopReachedEngineWhilePauseWasSuspended)

        await pauseGate.open()
        if !stopReachedEngineWhilePauseWasSuspended {
            try await eventually { await stopGate.hasWaiter }
        }
        await stopGate.open()
        await stop.value
        try await eventually {
            await engine.operations.contains("pause:true:end")
        }

        let operations = await engine.operations
        let stopStart = try XCTUnwrap(operations.firstIndex(of: "stop:start"))
        let pauseEnd = try XCTUnwrap(operations.firstIndex(of: "pause:true:end"))
        XCTAssertLessThan(stopStart, pauseEnd)
    }
}
