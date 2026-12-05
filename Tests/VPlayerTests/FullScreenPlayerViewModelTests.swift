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
final class FullScreenPlayerViewModelTests: XCTestCase, FullScreenPlayerTestHelpers {
    func testStartSubscribesBeforePlayAndPresentationLookup() async throws {
        let log = ViewModelOperationLog()
        let engine = ViewModelPlaybackEngine(log: log)
        let settings = makeSettings()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: {
                log.append("presentation")
                return Self.finishedPresentationStream()
            },
            settings: settings
        )

        model.start()
        try await eventually { log.values.count >= 3 }

        XCTAssertEqual(Array(log.values.prefix(3)), [
            "events", "play", "presentation",
        ])
    }

    func testMediaInformationSubscriptionClearsOnRetryAndStop() async throws {
        let media = ViewModelMediaInformationFeed()
        let engine = ViewModelPlaybackEngine(log: .init())
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            mediaInformationProvider: { await media.stream() },
            settings: makeSettings()
        )
        model.start()
        await media.emit(PlaybackMediaInformation(
            width: 1_920,
            height: 1_080,
            scanMode: .interlaced,
            sourceFrameRate: MediaRational(num: 25, den: 1),
            outputFrameRate: 50,
            isSmoothMotionEnhanced: true
        ))
        try await eventually { model.mediaInformation?.width == 1_920 }

        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        try await eventually { model.mediaInformation == nil }

        await model.stop()
        XCTAssertNil(model.mediaInformation)
    }

    func testSourceMetadataAppearsAtCurrentResetBoundaryWhileStartAndRetryAreStillPreparing() async throws {
        let media = ViewModelMediaGenerationFeed(previous: mediaInformation(width: 640))
        let clearGates = [ViewModelAsyncGate(), ViewModelAsyncGate()]
        let readyGates = [ViewModelAsyncGate(), ViewModelAsyncGate()]
        let engine = PreparingMediaViewModelPlaybackEngine(media: media, clearGates: clearGates, readyGates: readyGates)
        let model = FullScreenPlayerViewModel(request: makeRequest(), engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            mediaInformationProvider: { await media.stream() }, settings: makeSettings())
        var failure: (any Error)?
        do {
            model.start()
            for index in 0..<2 {
                if index == 1 {
                    await media.prepareNextPlay()
                    let failed = retryableFailure()
                    await engine.emit(.failed(failed))
                    try await eventually { model.state == .failed(failed) }
                    model.retry()
                }
                try await eventually { await clearGates[index].hasWaiter }
                XCTAssertNil(model.mediaInformation, "Do not replay predecessor facts before this attempt clears them")
                let subscribedBeforeReset = await media.hasSubscriber
                XCTAssertFalse(subscribedBeforeReset)
                await clearGates[index].open()
                try await eventually {
                    let waiting = await readyGates[index].hasWaiter
                    let subscribed = await media.hasSubscriber
                    return waiting && subscribed
                }
                let width: Int32 = index == 0 ? 1_920 : 3_840
                await media.emit(.init(sourceWidth: width, sourceHeight: 1_080,
                    scanMode: .interlaced, sourceFrameRate: MediaRational(num: 25, den: 1)))
                try await eventually { model.mediaInformation?.width == width }
                XCTAssertTrue(model.mediaInformation?.isSourceProbe == true)
                let completed = await engine.completedPlays
                XCTAssertEqual(completed, index, "Source metadata must arrive before play returns")
                await readyGates[index].open()
                try await eventually { await engine.completedPlays == index + 1 }
            }
        } catch { failure = error }
        for gate in clearGates + readyGates { await gate.open() }
        await model.stop()
        if let failure { throw failure }
    }

    func testReplayedTerminalStateCannotLoseEarlyMetadataSubscription() async throws {
        let media = ViewModelMediaGenerationFeed(previous: mediaInformation(width: 640))
        let clear = ViewModelAsyncGate(), ready = ViewModelAsyncGate()
        let engine = PreparingMediaViewModelPlaybackEngine(media: media, clearGates: [clear], readyGates: [ready])
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            mediaInformationProvider: { await media.stream() }, settings: makeSettings())
        var failure: (any Error)?
        do {
            model.start(); await clear.open()
            try await eventually { await media.subscriptionCount == 1 }
            let failed = retryableFailure()
            // Model a predecessor terminal value dequeued before the reset callback
            // but applied after it. The current preparing state follows it.
            await engine.emit(.failed(failed))
            try await eventually { model.state == .failed(failed) }
            await engine.emit(.preparing(request))
            try await eventually { await media.subscriptionCount == 2 }
            await media.emit(.init(sourceWidth: 1_920, sourceHeight: 1_080,
                scanMode: .progressive, sourceFrameRate: MediaRational(num: 25, den: 1)))
            try await eventually { model.mediaInformation?.width == 1_920 }
            let completed = await engine.completedPlays
            XCTAssertEqual(completed, 0)
        } catch { failure = error }
        await clear.open(); await ready.open(); await model.stop()
        if let failure { throw failure }
    }

    func testLateMediaResetBoundaryCannotResubscribeAfterStop() async throws {
        let media = ViewModelMediaGenerationFeed(previous: mediaInformation(width: 640))
        let clear = ViewModelAsyncGate(), ready = ViewModelAsyncGate()
        let engine = PreparingMediaViewModelPlaybackEngine(media: media, clearGates: [clear], readyGates: [ready])
        let model = FullScreenPlayerViewModel(request: makeRequest(), engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            mediaInformationProvider: { await media.stream() }, settings: makeSettings())
        model.start()
        var failure: (any Error)?
        do { try await eventually { await clear.hasWaiter } } catch { failure = error }
        let stop = Task { await model.stop() }
        do { try await eventually { model.state == .stopped } } catch { failure = failure ?? error }
        await clear.open(); await ready.open(); await stop.value
        let subscribed = await media.hasSubscriber
        XCTAssertFalse(subscribed)
        XCTAssertNil(model.mediaInformation)
        if let failure { throw failure }
    }

    func testMediaInformationWaitsForCurrentPlayClearBoundaryBeforeAcceptingSnapshot() async throws {
        let media = ViewModelMediaGenerationFeed(previous: mediaInformation(width: 1_280))
        let playGate = ViewModelAsyncGate()
        let retryGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(
            suspendedPlayCall: 1,
            playGate: playGate,
            playGates: [2: retryGate],
            playCompletion: { await media.markPlayCompleted() }
        )
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            mediaInformationProvider: { await media.stream() },
            settings: makeSettings()
        )

        model.start()
        try await eventually { await playGate.hasWaiter }

        XCTAssertNil(model.mediaInformation)

        await playGate.open()
        try await eventually { await media.hasSubscriber }
        await media.emit(mediaInformation(width: 1_920))
        try await eventually { model.mediaInformation?.width == 1_920 }

        await media.prepareNextPlay()
        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        try await eventually { await retryGate.hasWaiter }
        XCTAssertNil(model.mediaInformation)

        await retryGate.open()
        try await eventually { await media.hasSubscriber }
        await media.emit(mediaInformation(width: 3_840))
        try await eventually { model.mediaInformation?.width == 3_840 }
    }

    func testStopMarksViewModelStoppedAndHidesMediaImmediately() async throws {
        let media = ViewModelMediaInformationFeed()
        let engine = ViewModelPlaybackEngine(log: .init())
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            mediaInformationProvider: { await media.stream() },
            settings: makeSettings()
        )

        model.start()
        try await eventually { await engine.playCount == 1 }
        await media.emit(mediaInformation(width: 1_920))
        try await eventually { model.mediaInformation != nil }

        await model.stop()

        XCTAssertEqual(model.state, .stopped)
        XCTAssertNil(model.mediaInformation)
    }

    func testStopDoesNotWaitForNonCooperativeMediaInformationProvider() async throws {
        let provider = ViewModelNonCooperativeMediaInformationProvider()
        let engine = ViewModelPlaybackEngine(log: .init())
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            mediaInformationProvider: { await provider.stream() },
            settings: makeSettings()
        )
        let stopFinished = ViewModelFlag()

        model.start()
        try await eventually { await provider.hasWaiter }
        let stop = Task {
            await model.stop()
            stopFinished.set()
        }

        let finishedWithoutProvider = await waitUntil { stopFinished.value }
        XCTAssertTrue(finishedWithoutProvider)

        await provider.release()
        await stop.value
        XCTAssertNil(model.mediaInformation)
    }

    func testPauseRetryAndStopExactlyOnce() async throws {
        let log = ViewModelOperationLog()
        let engine = ViewModelPlaybackEngine(log: log)
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.playCount == 1 }
        await engine.emit(state: .playing(request))
        try await eventually { model.state == .playing(request) }

        model.togglePause()
        try await eventually { await engine.pauses == [true] }
        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        try await eventually { await engine.playCount == 2 }
        await model.stop()
        await model.stop()

        let stopCount = await engine.stopCount
        XCTAssertEqual(stopCount, 1)
    }

    func testRetryActionReplaysOnlyRetrySameRequestFailures() async {
        let cases: [(PlaybackRetryDisposition, Int)] = [
            (.retrySameRequest, 2),
            (.chooseAnotherChannel, 1),
            (.doNotRetry, 1),
        ]

        for (disposition, expectedPlayCount) in cases {
            let engine = ViewModelPlaybackEngine(log: .init())
            let model = FullScreenPlayerViewModel(
                request: makeRequest(),
                engine: engine,
                presentationStreamProvider: { Self.finishedPresentationStream() },
                settings: makeSettings()
            )
            model.start()
            let didStart = await waitUntil { await engine.playCount == 1 }
            XCTAssertTrue(didStart)

            let failure = PlaybackFailure(
                code: "fixture.failure",
                userMessage: "播放失败。",
                retryDisposition: disposition
            )
            await engine.emit(state: .failed(failure))
            let didApplyFailure = await waitUntil { model.state == .failed(failure) }
            XCTAssertTrue(didApplyFailure)

            model.retry()
            for _ in 0..<100 { await Task.yield() }

            let playCount = await engine.playCount
            XCTAssertEqual(
                playCount,
                expectedPlayCount,
                "retry disposition \(disposition) must own the action contract"
            )
            await model.stop()
        }
    }

    func testConcurrentStopsWaitForSuspendedStartupAndTheSameEngineStop() async throws {
        let eventsGate = ViewModelBlockingGate()
        let stopGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(
            eventsGate: eventsGate,
            stopGate: stopGate
        )
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        let firstFinished = ViewModelFlag()
        let secondFinished = ViewModelFlag()

        model.start()
        try await eventually { eventsGate.hasEntered }
        let firstStop = Task {
            await model.stop()
            firstFinished.set()
        }
        let secondStop = Task {
            await model.stop()
            secondFinished.set()
        }
        await Task.yield()

        XCTAssertFalse(firstFinished.value)
        XCTAssertFalse(secondFinished.value)
        eventsGate.open()
        try await eventually { await stopGate.hasWaiter }
        XCTAssertFalse(firstFinished.value)
        XCTAssertFalse(secondFinished.value)

        await stopGate.open()
        await firstStop.value
        await secondStop.value
        let stopCount = await engine.stopCount
        let subscriberCount = await engine.subscriberCount
        XCTAssertEqual(stopCount, 1)
        XCTAssertEqual(subscriberCount, 0)
    }

    func testStopDoesNotWaitForNonCooperativeProviderOrWriteBackItsLateContext() async throws {
        let providerGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine()
        let lateContext = PlaybackPresentationContext()
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: {
                await providerGate.wait()
                return Self.presentationStream(context: lateContext, nonce: 701)
            },
            settings: makeSettings()
        )
        let stopFinished = ViewModelFlag()

        model.start()
        try await eventually { await providerGate.hasWaiter }
        let stop = Task {
            await model.stop()
            stopFinished.set()
        }
        try await eventually { stopFinished.value }

        XCTAssertTrue(stopFinished.value)
        let stopCount = await engine.stopCount
        XCTAssertEqual(stopCount, 1)
        XCTAssertNil(model.presentation)

        await providerGate.open()
        await stop.value
        await Task { @MainActor in }.value
        XCTAssertNil(model.presentation)
        lateContext.teardown()
    }

    func testStaleProviderCompletionCannotTeardownCurrentRetryContext() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let sharedContext = PlaybackPresentationContext()
        let provider = ViewModelPresentationProviderSequence(context: sharedContext)
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { await provider.next() },
            settings: makeSettings()
        )

        model.start()
        try await eventually { provider.firstCallHasWaiter }
        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(provider.callCount, 1, "旧provider未退出前不得启动第二条consumer Task")
        XCTAssertNil(model.presentation)

        provider.releaseFirstCall()
        try await eventually {
            guard provider.callCount == 2,
                  case let .sampleBuffer(context)? = model.presentation?.presentation else {
                return false
            }
            return context === sharedContext
        }
        let videoView = sharedContext.makeVideoView()
        XCTAssertNotNil(videoView.windowDidChange)

        await Task { @MainActor in }.value

        guard case let .sampleBuffer(currentContext)? = model.presentation?.presentation else {
            return XCTFail("当前挂载不是 sample buffer presentation")
        }
        XCTAssertTrue(currentContext === sharedContext)
        XCTAssertNotNil(videoView.windowDidChange)
        sharedContext.teardown()
    }

    func testScopedStopReleasesResetGatedPlayBeforeJoiningItAndCoalescesClose() async throws {
        let engine = ResetGatedViewModelPlaybackEngine()
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
        model.start()
        try await eventually { await engine.hasParkedPlay }
        let first = Task { await model.stop() }
        let second = Task { await model.stop() }
        // Only request-scoped Stop can release this non-cancellable manual-Resume gate.
        // Do not manually open it: joining play before Stop is the dependency cycle.
        try await eventually { await engine.scopedStopRequests == [request.id] }
        await first.value
        await second.value
        let operations = await engine.operations
        XCTAssertEqual(operations, ["play:parked", "stop:scoped", "play:finished"])
        XCTAssertEqual(model.state, .stopped)
    }

    func testClosingOldResetGatedViewModelCannotStopReplacementRequest() async throws {
        let engine = ResetGatedViewModelPlaybackEngine()
        let oldRequest = makeRequest()
        let model = FullScreenPlayerViewModel(request: oldRequest, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
        model.start()
        try await eventually { await engine.hasParkedPlay }
        let replacement = makeRequest()
        await engine.replaceCurrentRequest(with: replacement.id)
        await model.stop()
        let current = await engine.currentRequestID
        let stopped = await engine.stoppedRequests
        XCTAssertEqual(current, replacement.id)
        XCTAssertTrue(stopped.isEmpty)
    }

    func testStopWaitsForSuspendedRetryBeforeStoppingEngine() async throws {
        let retryGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(
            suspendedPlayCall: 2,
            playGate: retryGate
        )
        let model = FullScreenPlayerViewModel(
            request: makeRequest(),
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )
        model.start()
        try await eventually { await engine.playCount == 1 }

        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }
        model.retry()
        try await eventually { await retryGate.hasWaiter }
        let stopFinished = ViewModelFlag()
        let stop = Task {
            await model.stop()
            stopFinished.set()
        }
        await Task.yield()

        XCTAssertFalse(stopFinished.value)
        await retryGate.open()
        await stop.value
        let operations = await engine.operations
        let playEnd = try XCTUnwrap(operations.firstIndex(of: "play:2:end"))
        let stopStart = try XCTUnwrap(operations.firstIndex(of: "stop:start"))
        XCTAssertLessThan(playEnd, stopStart)
        XCTAssertEqual(operations.last, "stop:end")
    }

    func testSettingsTuningSelectionControllerSerializesRapidChanges() async throws {
        let firstTuningGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(
            suspendedTuningCall: 1,
            tuningGate: firstTuningGate
        )
        let controller = PlaybackTuningSelectionController(engine: engine)
        let first = PlaybackTuning(videoBufferSeconds: 1)
        let second = PlaybackTuning(videoBufferSeconds: 4)

        controller.apply(first)
        try await eventually { await firstTuningGate.hasWaiter }
        controller.apply(second)
        await Task.yield()
        let tuningsBeforeRelease = await engine.completedTunings
        XCTAssertTrue(tuningsBeforeRelease.isEmpty)

        await firstTuningGate.open()
        try await eventually { await engine.completedTunings.count == 2 }
        let tunings = await engine.completedTunings
        XCTAssertEqual(tunings, [first, second])
    }

    func testInitialReplayedStopDoesNotRetireNewRequestButMatchingStopDoes() async throws {
        let engine = ControlledViewModelPlaybackEngine()
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(request: request, engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() }, settings: makeSettings())
        model.start()
        try await eventually { await engine.subscriberCount == 1 }
        await engine.emit(state: .stopped)
        try await eventually { model.state == .stopped }
        XCTAssertFalse(model.hasStoppedCurrentRequest)
        await engine.emit(state: .preparing(request))
        try await eventually { model.state == .preparing(request) }
        await engine.emit(state: .stopped)
        try await eventually { model.hasStoppedCurrentRequest }
        await model.stop()
    }

    func testInitialReplayedFailureFromPriorRequestIsIgnoredUntilPlayDispatches() async throws {
        let priorFailure = PlaybackFailure(
            code: "prior.failure",
            userMessage: "旧失败",
            retryDisposition: .retrySameRequest
        )
        let currentFailure = PlaybackFailure(
            code: "current.failure",
            userMessage: "当前失败",
            retryDisposition: .retrySameRequest
        )
        let playGate = ViewModelAsyncGate()
        let engine = ReplayingFailurePlaybackEngine(
            initialState: .failed(priorFailure),
            playGate: playGate
        )
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )

        model.start()
        try await eventually { await playGate.hasWaiter }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotEqual(
            model.state,
            .failed(priorFailure),
            "Stale replayed .failed from a previous request must not fail the new request"
        )

        await playGate.open()
        try await eventually { await engine.playCount == 1 }
        await engine.emit(.failed(currentFailure))
        try await eventually { model.state == .failed(currentFailure) }
        await model.stop()
    }

    func testRetryImmediatelyTransitionsToPreparingAndIgnoresDuplicateTap() async throws {
        let retryGate = ViewModelAsyncGate()
        let engine = ControlledViewModelPlaybackEngine(
            suspendedPlayCall: 2,
            playGate: retryGate
        )
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings()
        )

        model.start()
        try await eventually { await engine.playCount == 1 }
        let failure = retryableFailure()
        await engine.emit(state: .failed(failure))
        try await eventually { model.state == .failed(failure) }

        model.retry()
        XCTAssertEqual(
            model.state,
            .preparing(request),
            "retry() must immediately show preparing progress"
        )
        // A second immediate tap while preparing must be ignored.
        model.retry()
        try await eventually { await retryGate.hasWaiter }
        await retryGate.open()
        try await eventually { await engine.playCount == 2 }
        await model.stop()
    }

    func testPlaybackControlMessageAutoDismissesAndSupportsManualClear() async throws {
        let engine = AcknowledgingPauseTestPlaybackEngine()
        let request = makeRequest()
        let model = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings(),
            playbackControlMessageDuration: .milliseconds(80)
        )

        model.start()
        try await eventually { await engine.playCount == 1 }
        await engine.emit(.playing(request))
        try await eventually { model.state == .playing(request) }

        await engine.setNextResult(.rejected(.audioInterruption))
        model.togglePause()
        try await eventually { model.playbackControlMessage != nil }
        // Auto-dismisses after configured duration.
        try await eventually { model.playbackControlMessage == nil }

        // Also supports immediate manual dismissal via clearPlaybackControlMessage().
        let longModel = FullScreenPlayerViewModel(
            request: request,
            engine: engine,
            presentationStreamProvider: { Self.finishedPresentationStream() },
            settings: makeSettings(),
            playbackControlMessageDuration: .seconds(30)
        )
        longModel.start()
        try await eventually { await engine.playCount == 2 }
        await engine.emit(.playing(request))
        try await eventually { longModel.state == .playing(request) }
        await engine.setNextResult(.rejected(.unavailable))
        longModel.togglePause()
        try await eventually { longModel.playbackControlMessage != nil }
        longModel.clearPlaybackControlMessage()
        XCTAssertNil(longModel.playbackControlMessage)

        await model.stop()
        await longModel.stop()
    }
}
