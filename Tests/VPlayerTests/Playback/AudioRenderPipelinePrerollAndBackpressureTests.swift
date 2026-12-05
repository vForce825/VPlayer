// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class AudioRenderPipelinePrerollAndBackpressureTests: XCTestCase, AudioRenderPipelineTestSupport, @unchecked Sendable {
    func testFiniteCompressedTailWaitsForAcceptanceAndSatisfiesShortStartup() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        let duration = CMTime(value: 1_024, timescale: 48_000)
        renderer.configureReadiness(ready: false, sufficient: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(self.makeSample(id: 1, pts: .zero, duration: duration))
            harness.pipeline.finishInputForNaturalEOF()
        }
        XCTAssertFalse(harness.pipeline.isDrainedForNaturalEOF)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        XCTAssertNil(harness.pipeline.naturalEOFAcceptedEndPTS)
        renderer.configureReadiness(ready: true, sufficient: false)
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertTrue(harness.pipeline.isDrainedForNaturalEOF)
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        XCTAssertEqual(harness.pipeline.naturalEOFAcceptedEndPTS, duration)
        XCTAssertEqual(renderer.snapshot.pendingPTS, [.zero])
    }
    func testFinitePCMTailIsDrainedOnceAndRetainedAcrossRendererBackpressure() throws {
        let harness = try makeHarness(codec: .ac3, initialRouteCategory: .airPlay,
            clockMode: .externallyManaged)
        harness.decoderFactory.pushBody = { _ in [] }
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.last)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.last)
        let tailPTS = CMTime(value: 32, timescale: 1_000)
        decoder.configureDrainOutputs([try makePCMBuffer(pts: tailPTS, frameCount: 480)])
        renderer.configureReadiness(ready: false, sufficient: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(self.makeSample(id: 1, codec: .ac3, pts: .zero,
                duration: CMTime(value: 1_536, timescale: 48_000)))
            harness.pipeline.finishInputForNaturalEOF()
            harness.pipeline.finishInputForNaturalEOF()
        }
        XCTAssertEqual(decoder.drainCountSnapshot, 1)
        XCTAssertFalse(harness.pipeline.isDrainedForNaturalEOF)
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)
        renderer.configureReadiness(ready: true, sufficient: false)
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertEqual(renderer.snapshot.pendingPTS, [tailPTS])
        XCTAssertEqual(decoder.drainCountSnapshot, 1)
        XCTAssertTrue(harness.pipeline.isDrainedForNaturalEOF)
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        XCTAssertEqual(harness.pipeline.naturalEOFAcceptedEndPTS, CMTime(value: 42, timescale: 1_000))
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testNativeConfigurationSuggestionDuringSettleDoesNotDiscardQueuedAudio() async throws {
        let endpoint = ConfigurationSuggestionAudioEndpoint()
        let renderer = SystemAudioRenderer(identity: .init(rawValue: 501), mediaKind: .compressed,
            receiverEndpoint: endpoint)
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.native-config-settle")
        let synchronizer = FakeAudioSynchronizer()
        let scheduler = ManualAudioRecoveryScheduler()
        let failures = LockedAudioFailures(executor: executor)
        let pipeline = AudioRenderPipeline(synchronizer: synchronizer, executor: executor,
            failureSink: { error, generation in failures.append(error, generation: generation) },
            rendererFactory: ConfigurationSuggestionRendererFactory(renderer: renderer),
            decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            recoveryScheduler: scheduler.schedule)
        let frameDuration = CMTime(value: 1_024, timescale: 48_000)
        let thirdPTS = CMTimeMultiply(frameDuration, multiplier: 2)
        await endpoint.warnOnNextEnqueue()
        try perform(on: executor) {
            try pipeline.configure(format: try self.makeFormat(codec: .aac), codec: .aac,
                generation: .init(rawValue: 1), fingerprint: self.fingerprint(1))
            pipeline.activateContinuityIsland(.init(rawValue: 1), generation: .init(rawValue: 1))
            try pipeline.enqueue(try self.makeSample(id: 1, pts: .zero, duration: frameDuration))
            try pipeline.enqueue(try self.makeSample(id: 2, pts: frameDuration, duration: frameDuration))
        }
        try await eventuallyAsync("initial configuration notice and native acceptance") {
            let queued = await endpoint.queuedPTS
            return pipeline.diagnostics.pendingSampleCount == 0 &&
                pipeline.diagnostics.outputConfigurationTriggerCount == 1 &&
                queued == [.zero, frameDuration] && renderer.isReadyForMoreMediaData
        }
        // Counter publication precedes deadline registration on the executor.
        drain(executor)
        scheduler.advance(by: .milliseconds(120))
        drain(executor)
        try await eventuallyAsync("recovery replay physically accepted after flush") {
            let queued = await endpoint.queuedPTS
            return pipeline.recoveryCount == 1 && pipeline.diagnostics.pendingSampleCount == 0 &&
                queued == [.zero, frameDuration] && renderer.isReadyForMoreMediaData
        }
        let flushCountBefore = await endpoint.flushCount
        let queuedBefore = await endpoint.queuedPTS
        XCTAssertEqual(queuedBefore, [.zero, frameDuration])

        // The coordinator is now within its 300 ms settle window. A second
        // configuration-only suggestion is intentionally coalesced, so the
        // native adapter must not independently destroy its accepted queue.
        await endpoint.warnOnNextEnqueue()
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(id: 3, pts: thirdPTS, duration: frameDuration))
        }
        try await eventuallyAsync("settle-window suggestion preserves the accepted queue") {
            let queued = await endpoint.queuedPTS
            return pipeline.diagnostics.pendingSampleCount == 0 &&
                pipeline.diagnostics.suppressedCorrelatedTriggerCount > 0 &&
                queued == [.zero, frameDuration, thirdPTS] && renderer.isReadyForMoreMediaData
        }
        let flushCountAfter = await endpoint.flushCount
        let queuedAfter = await endpoint.queuedPTS
        XCTAssertEqual(flushCountAfter, flushCountBefore)
        XCTAssertEqual(queuedAfter, [.zero, frameDuration, thirdPTS])
        let coverage = try XCTUnwrap(pipeline.acceptedCoverage)
        XCTAssertEqual(CMTimeCompare(coverage.firstPTS, .zero), 0)
        XCTAssertEqual(CMTimeCompare(coverage.endPTS, CMTimeMultiply(frameDuration, multiplier: 3)), 0)
        XCTAssertTrue(failures.snapshot.isEmpty)
    }
    func testDelayedReceiverFailureAfterFinalAudioEnqueueStillRebuildsRenderer() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        XCTAssertGreaterThan(renderer.finishedEnqueuingCount, 0)
        renderer.emit(.failed("Receiver.Delayed:-1"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReceiverSuggestedFlushStillCountsAsAcceptedCoverage() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.configureEnqueueResults([.acceptedWithSuggestedFlush])
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, 1)
        XCTAssertNotNil(harness.pipeline.acceptedCoverage)
        XCTAssertEqual(harness.pipeline.diagnostics.pendingSampleCount, 0)
    }
    func testReceiverSuspensionKeepsOnlyOneAudioSubmissionInFlight() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.holdEnqueueCompletions = true
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            try harness.pipeline.enqueue(try self.makeSample(id: 2,
                pts: CMTime(value: 1, timescale: 1)))
        }
        XCTAssertEqual(renderer.heldEnqueueCount, 1)
        XCTAssertNil(harness.pipeline.acceptedCoverage)
        renderer.completeEnqueue(.accepted)
        drain(harness.executor)
        XCTAssertEqual(renderer.heldEnqueueCount, 1)
        XCTAssertNotNil(harness.pipeline.acceptedCoverage)
    }
    func testReceiverLateAcceptanceAfterFlushCannotRestoreAudioCoverage() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.holdEnqueueCompletions = true
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            harness.pipeline.flush(to: MediaGeneration(rawValue: 2))
        }
        renderer.completeEnqueue(.accepted)
        drain(harness.executor)
        XCTAssertNil(harness.pipeline.acceptedCoverage)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
    }
    func testAllSupportedCodecsStartCompressedAttachBeforeFirstEnqueue() throws {
        for codec in [VPlayerPlayback.AudioCodec.aac, .ac3, .eac3, .mp2] {
            let harness = try makeHarness(codec: codec)
            let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
            compressed.configureReadiness(ready: true, sufficient: true)

            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1, codec: codec))
            }
            compressed.fireReady()
            drain(harness.executor)

            XCTAssertEqual(harness.pipeline.route, .systemCompressed)
            XCTAssertTrue(harness.pipeline.isReadyForPlayback)
            XCTAssertEqual(harness.synchronizer.attachedSnapshot, [compressed.identity])
            XCTAssertEqual(compressed.snapshot.enqueuedFormatIDs, [formatID(for: codec)])
            XCTAssertEqual(harness.synchronizer.operationSnapshot.first, "attach:1")
        }
    }
    func testCompressedRendererStaysCompressedForFiveSecondsWhilePrerollIsInsufficient() throws {
        for codec in [VPlayerPlayback.AudioCodec.aac, .ac3, .eac3, .mp2] {
            let harness = try makeHarness(codec: codec)
            let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
            compressed.configureReadiness(ready: false, sufficient: false)

            for id in 0..<6 {
                try perform(on: harness.executor) {
                    try harness.pipeline.enqueue(try self.makeSample(
                        id: UInt64(id + 1),
                        codec: codec,
                        pts: CMTime(value: Int64(id), timescale: 1),
                        duration: CMTime(value: 1, timescale: 1)
                    ))
                }
            }
            harness.synchronizer.setCurrentTime(CMTime(value: 6, timescale: 1))
            drain(harness.executor)

            XCTAssertEqual(harness.pipeline.route, .systemCompressed, "\(codec)")
            XCTAssertFalse(harness.pipeline.isReadyForPlayback, "\(codec)")
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed], "\(codec)")
            XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty, "\(codec)")
            XCTAssertEqual(harness.synchronizer.removalCount, 0, "\(codec)")
            XCTAssertTrue(harness.failures.snapshot.isEmpty, "\(codec)")

            compressed.configureReadiness(ready: true, sufficient: true)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: 7,
                    codec: codec,
                    pts: CMTime(value: 6, timescale: 1),
                    duration: CMTime(value: 1, timescale: 1)
                ))
            }
            drain(harness.executor)

            XCTAssertTrue(harness.pipeline.isReadyForPlayback, "\(codec)")
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed], "\(codec)")
            XCTAssertEqual(harness.synchronizer.removalCount, 0, "\(codec)")
        }
    }
    func testNotReadyInputStaysPendingAndReadyCallbackDrainsOnlyCapacity() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)
        for id in 1...3 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: UInt64(id)))
            }
        }
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)

        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 2)
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, 2)

        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, 3)
    }
    func testCompressedEnqueueBackpressureRetainsUnsentHeadWithoutTerminalFailure() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.configureEnqueueResults([.backpressured, .accepted, .accepted])

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }

        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)
        XCTAssertEqual(harness.pipeline.diagnostics.acceptedCompressedMediaDurationSeconds, 0)
        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            CMTime(value: 1, timescale: 1),
            CMTime(value: 2, timescale: 1),
        ])
        XCTAssertEqual(harness.pipeline.diagnostics.acceptedCompressedMediaDurationSeconds, 2)
        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        XCTAssertEqual(renderer.snapshot.stopRequestCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testPCMEnqueueBackpressureRetainsPendingHeadWithoutDataLoss() throws {
        let harness = try makeHarness()
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        let samplePTS = CMTime(value: 3, timescale: 2)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1, pts: samplePTS))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "pcm-backpressure"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(ready: true)
        pcm.configureEnqueueResults([.backpressured, .accepted])
        pcm.fireReady()
        drain(harness.executor)

        XCTAssertTrue(pcm.snapshot.enqueuedPTS.isEmpty)
        XCTAssertEqual(pcm.snapshot.requestCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        pcm.fireReady()
        drain(harness.executor)

        XCTAssertEqual(pcm.snapshot.enqueuedPTS, [samplePTS])
        XCTAssertEqual(pcm.snapshot.requestCount, 1)
        XCTAssertEqual(pcm.snapshot.stopRequestCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testAutomaticFlushWhileBackpressuredRearmsRequestAndReplaysWhenReady() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        let samplePTS = CMTime(value: 7, timescale: 1)
        renderer.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: samplePTS,
                duration: CMTime(value: 1, timescale: 1)
            ))
        }
        XCTAssertEqual(renderer.snapshot.requestCount, 1)

        renderer.configureReadiness(ready: true)
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [samplePTS])
        XCTAssertEqual(renderer.snapshot.stopRequestCount, 1)

        renderer.configureReadiness(ready: true)
        renderer.configureEnqueueResults([.backpressured, .accepted])
        renderer.emit(.automaticFlush(samplePTS))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.requestCount, 2)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [samplePTS])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        renderer.fireReady()
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [samplePTS, samplePTS])
        XCTAssertEqual(renderer.snapshot.requestCount, 2)
        XCTAssertEqual(renderer.snapshot.stopRequestCount, 2)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReadyCallbackAndNormalEnqueueShareOnePumpWithoutDoubleRegistration() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.configureEnqueueResults([
            .backpressured, .backpressured, .accepted, .accepted,
        ])

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1)
            ))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1)
            ))
        }

        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)

        renderer.fireReady()
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            CMTime(value: 1, timescale: 1),
            CMTime(value: 2, timescale: 1),
        ])
        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        XCTAssertEqual(renderer.snapshot.stopRequestCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testUnattachedSystemReceiverReportsBackpressureWithoutAccepting() throws {
        let renderer = SystemAudioRenderer(identity: .init(rawValue: 99), mediaKind: .compressed)
        let finished = expectation(description: "unattached receiver result")
        renderer.enqueue(try makeSample(id: 1).sampleBuffer) { result in
            XCTAssertEqual(try? result.get(), .backpressured)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 1)
        XCTAssertFalse(renderer.isReadyForMoreMediaData)
    }
    func testSynchronizerRejectsNonSystemRendererInsteadOfSilentlyAttaching() {
        let synchronizer: any AudioRenderSynchronizing = SystemAudioSynchronizer(
            AVSampleBufferRenderSynchronizer()
        )
        let renderer = FakeAudioRenderer(identity: 101, mediaKind: .compressed)

        assertCoreError(.audioRendererFailed("audio.renderer.type-mismatch")) {
            try synchronizer.attach(renderer)
        }
    }
    func testActivateContinuityIslandFlushesAndCannotReplayPreviousIsland() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.configureEnqueueResults([.accepted, .backpressured])

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1)
            ))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1)
            ))
        }
        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        let operationsBeforeActivation = renderer.snapshot.operations.count

        let nextIsland = AudioContinuityIslandID(rawValue: 2)
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                nextIsland,
                generation: MediaGeneration(rawValue: 1)
            )
            try harness.pipeline.enqueue(try self.makeSample(
                id: 3,
                pts: CMTime(value: 10, timescale: 1),
                continuityIslandID: nextIsland
            ))
        }

        XCTAssertEqual(renderer.snapshot.stopRequestCount, 1)
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(
            Array(renderer.snapshot.operations.dropFirst(operationsBeforeActivation)),
            ["stopRequest", "flush", "observe", "enqueue"]
        )
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            CMTime(value: 1, timescale: 1),
            CMTime(value: 10, timescale: 1),
        ])

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            CMTime(value: 1, timescale: 1),
            CMTime(value: 10, timescale: 1),
            CMTime(value: 10, timescale: 1),
        ])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testEnqueueRejectsSampleFromInactiveIsland() throws {
        let harness = try makeHarness()
        let activeIsland = AudioContinuityIslandID(rawValue: 7)
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                activeIsland,
                generation: MediaGeneration(rawValue: 1)
            )
        }

        assertCoreError(.audioRendererFailed("audio.island.mismatch")) {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: 1,
                    continuityIslandID: AudioContinuityIslandID(rawValue: 8)
                ))
            }
        }
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testInactiveIslandMismatchPrecedesCodecMismatchForCurrentGeneration() throws {
        let harness = try makeHarness()
        let activeIsland = AudioContinuityIslandID(rawValue: 7)
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                activeIsland,
                generation: MediaGeneration(rawValue: 1)
            )
        }

        assertCoreError(.audioRendererFailed("audio.island.mismatch")) {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: 1,
                    codec: .ac3,
                    continuityIslandID: AudioContinuityIslandID(rawValue: 8)
                ))
            }
        }
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testStaleGenerationSampleIsIgnoredBeforeIslandAndCodecValidation() throws {
        let harness = try makeHarness()
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 7),
                generation: MediaGeneration(rawValue: 1)
            )
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                codec: .ac3,
                generation: MediaGeneration(rawValue: 2),
                continuityIslandID: AudioContinuityIslandID(rawValue: 8)
            ))
        }

        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testPrepareAnchorReplaysOnlyCurrentIslandAtOrAfterCommonPTS() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 1, timescale: 1)
            ))
        }

        let currentIsland = AudioContinuityIslandID(rawValue: 11)
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                currentIsland,
                generation: MediaGeneration(rawValue: 1)
            )
            for id in 2...4 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    pts: CMTime(value: Int64(id - 1), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1),
                    continuityIslandID: currentIsland
                ))
            }
            try harness.pipeline.prepareAnchor(
                at: CMTime(value: 2, timescale: 1),
                in: currentIsland
            )
        }

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            .zero,
            CMTime(value: 1, timescale: 1),
            CMTime(value: 2, timescale: 1),
            CMTime(value: 3, timescale: 1),
            CMTime(value: 2, timescale: 1),
            CMTime(value: 3, timescale: 1),
        ])
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 2)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testPrepareAnchorForcesResetOnlyOnFirstAcceptedReplayBuffer() throws {
        let harness = try makeResetAttachmentHarness()
        let first = try makeSample(
            id: 1,
            pts: CMTime(value: 1, timescale: 1)
        )
        let second = try makeSample(
            id: 2,
            pts: CMTime(value: 2, timescale: 1)
        )
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(first)
            try harness.pipeline.enqueue(second)
            try harness.pipeline.prepareAnchor(
                at: CMTime(value: 1, timescale: 1),
                in: AudioContinuityIslandID(rawValue: 1)
            )
        }

        XCTAssertEqual(harness.renderer.acceptedResetDecoderSnapshot, [
            false, false, true, false,
        ])
        XCTAssertNil(CMGetAttachment(
            first.sampleBuffer,
            key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
            attachmentModeOut: nil
        ))
        XCTAssertNil(CMGetAttachment(
            second.sampleBuffer,
            key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
            attachmentModeOut: nil
        ))
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testBackpressuredResetReplayPreservesResetUntilFirstAcceptance() throws {
        let harness = try makeResetAttachmentHarness()
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1)
            ))
        }
        harness.renderer.configureEnqueueResults([.backpressured, .accepted])

        harness.renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)
        XCTAssertEqual(harness.renderer.attemptedResetDecoderSnapshot, [false, true])
        XCTAssertEqual(harness.renderer.acceptedResetDecoderSnapshot, [false])

        harness.renderer.fireReady()
        drain(harness.executor)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1)
            ))
        }

        XCTAssertEqual(harness.renderer.attemptedResetDecoderSnapshot, [
            false, true, true, false,
        ])
        XCTAssertEqual(harness.renderer.acceptedResetDecoderSnapshot, [false, true, false])
        XCTAssertEqual(harness.renderer.requestCountSnapshot, 1)
        XCTAssertEqual(harness.renderer.stopRequestCountSnapshot, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testCompressedRendererRebuildResetsOnlyFirstAcceptedReplayBuffer() throws {
        let harness = try makeResetAttachmentHarness()
        let firstSample = try makeSample(
            id: 1,
            pts: CMTime(value: 1, timescale: 1)
        )
        let secondSample = try makeSample(
            id: 2,
            pts: CMTime(value: 2, timescale: 1)
        )
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(firstSample)
            try harness.pipeline.enqueue(secondSample)
        }

        harness.renderer.emit(.failed("compressed:first"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.renderers.snapshot.count, 1)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)

        XCTAssertEqual(harness.renderers.snapshot.count, 2)
        XCTAssertEqual(replacement.acceptedResetDecoderSnapshot, [true, false])
        XCTAssertNil(CMGetAttachment(
            firstSample.sampleBuffer,
            key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
            attachmentModeOut: nil
        ))
        XCTAssertNil(CMGetAttachment(
            secondSample.sampleBuffer,
            key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
            attachmentModeOut: nil
        ))
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testStaleGenerationIslandActivationIsIgnored() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1)
            ))
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 99),
                generation: MediaGeneration(rawValue: 2)
            )
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1)
            ))
        }

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            CMTime(value: 1, timescale: 1),
            CMTime(value: 2, timescale: 1),
        ])
        XCTAssertFalse(renderer.snapshot.operations.contains("flush"))
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReadyCallbackStormCoalescesAndStopsRequestingWhenThereIsNoWork() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1)
            ))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1)
            ))
        }

        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)

        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        let blockerEntered = DispatchSemaphore(value: 0)
        let releaseExecutor = DispatchSemaphore(value: 0)
        harness.executor.submit {
            blockerEntered.signal()
            _ = releaseExecutor.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 2), .success)

        for _ in 0..<100 { renderer.fireReady() }
        releaseExecutor.signal()
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [CMTime(value: 1, timescale: 1)])
        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        XCTAssertEqual(renderer.snapshot.stopRequestCount, 0)

        renderer.fireReady()
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            CMTime(value: 1, timescale: 1),
            CMTime(value: 2, timescale: 1),
        ])
        XCTAssertEqual(renderer.snapshot.requestCount, 1)
        XCTAssertEqual(renderer.snapshot.stopRequestCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplayPreservesUnexpiredSamplesInsteadOfOverwritingThemAtNinetySixPackets() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        for id in 0..<96 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id + 1),
                    pts: CMTime(value: Int64(id), timescale: 10),
                    duration: CMTime(value: 1, timescale: 10)
                ))
            }
        }
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 97,
                pts: CMTime(value: 96, timescale: 10)
            ))
        }

        harness.synchronizer.setCurrentTime(CMTime(value: 15, timescale: 100))
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 98,
                pts: CMTime(value: 97, timescale: 10)
            ))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: renderer,
            in: harness,
            reason: "force-replay-inspection"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)
        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(ready: true, sufficient: true)
        pcm.fireReady()
        drain(harness.executor)
        let pushed = try XCTUnwrap(harness.decoderFactory.snapshot.first).pushedIDSnapshot
        XCTAssertEqual(pushed.count, 97)
        XCTAssertEqual(pushed.first, 2)
        XCTAssertEqual(pushed.suffix(2), [97, 98])
        XCTAssertFalse(pushed.contains(1))
        XCTAssertTrue(pushed.contains(2))
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplayByteBudgetPrunesCompletedHistoryBeforeCountCap() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 9,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = try makeHarness(
            replayRetentionLimits: limits,
            replayHardCount: 10
        )
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)

        try perform(on: harness.executor) {
            harness.pipeline.updateRecoveryFloor(CMTime(value: 1, timescale: 2))
            for id in 1...3 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    pts: CMTime(value: Int64(id - 1), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1),
                    payloadBytes: 4
                ))
            }
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [1, 3])
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 8)
        }

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [
            .zero,
            CMTime(value: 1, timescale: 1),
            CMTime(value: 2, timescale: 1),
            .zero,
            CMTime(value: 2, timescale: 1),
        ])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testInputBackpressureClearsAfterRendererAcceptsPendingReplay() throws {
        let limits = try CompressedAudioRetentionLimits(maximumCount: 10, maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 4, timescale: 1))
        let harness = try makeHarness(replayRetentionLimits: limits, replayHardCount: 10)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            XCTAssertFalse(harness.pipeline.isInputBackpressured)
            for id in 1...3 {
                try harness.pipeline.enqueue(try self.makeSample(id: UInt64(id),
                    pts: CMTime(value: Int64(id - 1), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1), payloadBytes: 2))
            }
            XCTAssertTrue(harness.pipeline.isInputBackpressured)
        }
        renderer.configureReadiness(ready: true, sufficient: true)
        renderer.fireReady()
        drain(harness.executor)
        try perform(on: harness.executor) {
            XCTAssertFalse(harness.pipeline.isInputBackpressured)
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [1, 2, 3])
        }
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, 3)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplayBudgetNeverDropsBackpressuredUnsentHead() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 9,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = try makeHarness(
            replayRetentionLimits: limits,
            replayHardCount: 10
        )
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)

        try perform(on: harness.executor) {
            for id in 1...3 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    pts: CMTime(value: Int64(id - 1), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1),
                    payloadBytes: 4
                ))
            }
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [1, 2])
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 8)
        }

        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)
        XCTAssertEqual(harness.failures.snapshot, [AudioFailureRecord(
            error: .audioRendererFailed(
                CompressedAudioRetentionPolicy.replayCapacityError
            ),
            generation: MediaGeneration(rawValue: 1)
        )])
    }
    func testPreFloorUnsentReplayEntriesCanBeEvictedDuringClosedRecovery() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 9,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = try makeHarness(
            replayRetentionLimits: limits,
            replayHardCount: 10
        )
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 0, timescale: 1),
                duration: CMTime(value: 1, timescale: 1),
                payloadBytes: 4
            ))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 1, timescale: 1),
                payloadBytes: 4
            ))
            // Advance recovery floor past sample 1 ([0..1]); sample 1 can never be
            // played after reopening readiness and must be evicted to make room for sample 3.
            harness.pipeline.updateRecoveryFloor(CMTime(value: 3, timescale: 2))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 3,
                pts: CMTime(value: 2, timescale: 1),
                duration: CMTime(value: 1, timescale: 1),
                payloadBytes: 4
            ))
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [2, 3])
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 8)
        }
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplaySoftCountAllowsMandatoryWorkOnlyUntilInjectedHardCount() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 2,
            maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = try makeHarness(
            replayRetentionLimits: limits,
            replayHardCount: 3
        )
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)

        try perform(on: harness.executor) {
            for id in 1...4 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    pts: CMTime(value: Int64(id - 1), timescale: 10),
                    duration: CMTime(value: 1, timescale: 10)
                ))
            }
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [1, 2, 3])
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 6)
        }
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .audioRendererFailed(CompressedAudioRetentionPolicy.replayCapacityError),
        ])
    }
    func testReplayTimeHorizonKeepsLatestCompletedTailAndFloorProtector() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 2, timescale: 1)
        )
        let harness = try makeHarness(
            replayRetentionLimits: limits,
            replayHardCount: 10
        )
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)

        try perform(on: harness.executor) {
            harness.pipeline.updateRecoveryFloor(CMTime(value: 1, timescale: 2))
            for id in 1...4 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    pts: CMTime(value: Int64(id - 1), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1),
                    payloadBytes: 2
                ))
            }
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [1, 3, 4])
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 6)
        }
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplayAccountingCountsCMSampleBufferCopyNotSourceDataSharingAssumption() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 100,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        var continuity = AudioContinuityBuffer(retentionLimits: limits)
        let frame = CompressedAudioFrame(
            id: 1,
            payload: Data(repeating: 0xA5, count: 4),
            codec: .aac,
            generation: MediaGeneration(rawValue: 1),
            presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 1),
            frameSampleCount: 1_024
        )
        let admitted: AdmittedAudioFrame
        switch try continuity.admit(frame) {
        case let .admitted(value): admitted = value
        case let .dropped(reason):
            return XCTFail("unexpected continuity drop: \(reason)")
        }
        let sampleBuffer = try SampleBufferBuilder.makeAudio(
            frame: admitted,
            formatDescription: makeFormat(codec: .aac),
            forceResetDecoderBeforeDecoding: false
        )
        let sample = CompressedAudioSample(
            id: 1,
            sampleBuffer: sampleBuffer,
            codec: .aac,
            generation: MediaGeneration(rawValue: 1),
            presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 1),
            continuityIslandID: admitted.continuityIslandID,
            effectiveCoverageStartPTS: admitted.effectiveCoverageStartPTS
        )
        let continuityBytes = continuity.retainedPayloadBytes
        let harness = try makeHarness(replayRetentionLimits: limits)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(sample)
            XCTAssertEqual(continuityBytes, 4)
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 4)
            XCTAssertEqual(
                continuityBytes + harness.pipeline.retainedReplayPayloadBytes,
                8
            )
        }
    }
    func testPrepareAnchorRejectsCommonPTSOutsideActualReplayCoverageBeforeFlush() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }
        let baselineFlushCount = renderer.snapshot.operations.filter { $0 == "flush" }.count

        assertCoreError(.audioRendererFailed(
            CompressedAudioRetentionPolicy.unretainedAnchorError
        )) {
            try perform(on: harness.executor) {
                try harness.pipeline.prepareAnchor(
                    at: CMTime(value: 2, timescale: 1),
                    in: AudioContinuityIslandID(rawValue: 1)
                )
            }
        }

        XCTAssertEqual(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            baselineFlushCount
        )
    }
    func testReplayShortGapFillUsesEffectiveHalfOpenCoverage() throws {
        var continuity = AudioContinuityBuffer()
        let format = try makeFormat(codec: .aac)
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        let floor = CMTime(value: 11, timescale: 10)

        var samples: [CompressedAudioSample] = []
        for (id, pts) in [
            (UInt64(1), CMTime.zero),
            (UInt64(2), CMTime(value: 12, timescale: 10)),
        ] {
            let frame = CompressedAudioFrame(
                id: id,
                payload: Data(repeating: UInt8(id), count: 2),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                presentationTimeStamp: pts,
                duration: CMTime(value: 1, timescale: 1),
                frameSampleCount: 1_024
            )
            let admitted: AdmittedAudioFrame
            switch try continuity.admit(frame) {
            case let .admitted(value): admitted = value
            case let .dropped(reason):
                return XCTFail("unexpected continuity drop: \(reason)")
            }
            samples.append(CompressedAudioSample(
                id: id,
                sampleBuffer: try SampleBufferBuilder.makeAudio(
                    frame: admitted,
                    formatDescription: format,
                    forceResetDecoderBeforeDecoding: false
                ),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                presentationTimeStamp: admitted.normalizedPresentationTimeStamp,
                duration: admitted.duration,
                continuityIslandID: admitted.continuityIslandID,
                effectiveCoverageStartPTS: admitted.effectiveCoverageStartPTS
            ))
        }
        XCTAssertNotNil(continuity.anchorCandidate(at: floor))
        let replaySamples = samples

        try perform(on: harness.executor) {
            for sample in replaySamples { try harness.pipeline.enqueue(sample) }
            harness.pipeline.updateRecoveryFloor(floor)
            try harness.pipeline.prepareAnchor(
                at: floor,
                in: AudioContinuityIslandID(rawValue: 1)
            )
        }
        XCTAssertGreaterThan(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            0
        )
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplayShortGapKeepsEffectiveCoverageWhenPreviousFrameExpiresAtFloor() throws {
        var continuity = AudioContinuityBuffer()
        let format = try makeFormat(codec: .aac)
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        let floor = CMTime(value: 11, timescale: 10)

        var samples: [CompressedAudioSample] = []
        for (id, pts) in [
            (UInt64(1), CMTime.zero),
            (UInt64(2), CMTime(value: 12, timescale: 10)),
        ] {
            let frame = CompressedAudioFrame(
                id: id,
                payload: Data(repeating: UInt8(id), count: 2),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                presentationTimeStamp: pts,
                duration: CMTime(value: 1, timescale: 1),
                frameSampleCount: 1_024
            )
            let admitted: AdmittedAudioFrame
            switch try continuity.admit(frame) {
            case let .admitted(value): admitted = value
            case let .dropped(reason):
                return XCTFail("unexpected continuity drop: \(reason)")
            }
            samples.append(CompressedAudioSample(
                id: id,
                sampleBuffer: try SampleBufferBuilder.makeAudio(
                    frame: admitted,
                    formatDescription: format,
                    forceResetDecoderBeforeDecoding: false
                ),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                presentationTimeStamp: admitted.normalizedPresentationTimeStamp,
                duration: admitted.duration,
                continuityIslandID: admitted.continuityIslandID,
                effectiveCoverageStartPTS: admitted.effectiveCoverageStartPTS
            ))
        }
        XCTAssertNotNil(continuity.anchorCandidate(at: floor))
        let replaySamples = samples

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(replaySamples[0])
        }
        harness.synchronizer.setCurrentTime(floor)
        try perform(on: harness.executor) {
            harness.pipeline.updateRecoveryFloor(floor)
            try harness.pipeline.enqueue(replaySamples[1])
            try harness.pipeline.prepareAnchor(
                at: floor,
                in: AudioContinuityIslandID(rawValue: 1)
            )
        }

        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testShortGapCoverageSurvivesRecoveryPruningBeforeFollowingSampleArrives()
        throws {
        var continuity = AudioContinuityBuffer()
        let format = try makeFormat(codec: .aac)
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        let floorInsideGap = CMTime(value: 11, timescale: 10)

        func sample(
            id: UInt64,
            pts: CMTime
        ) throws -> CompressedAudioSample {
            let frame = CompressedAudioFrame(
                id: id,
                payload: Data(repeating: UInt8(id), count: 2),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                presentationTimeStamp: pts,
                duration: CMTime(value: 1, timescale: 1),
                frameSampleCount: 1_024
            )
            let admitted: AdmittedAudioFrame
            switch try continuity.admit(frame) {
            case let .admitted(value): admitted = value
            case let .dropped(reason):
                XCTFail("unexpected continuity drop: \(reason)")
                throw PlaybackCoreError.audioRendererFailed("test.continuity.drop")
            }
            return CompressedAudioSample(
                id: id,
                sampleBuffer: try SampleBufferBuilder.makeAudio(
                    frame: admitted,
                    formatDescription: format,
                    forceResetDecoderBeforeDecoding: false
                ),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                presentationTimeStamp: admitted.normalizedPresentationTimeStamp,
                duration: admitted.duration,
                continuityIslandID: admitted.continuityIslandID,
                effectiveCoverageStartPTS: admitted.effectiveCoverageStartPTS
            )
        }

        let firstSample = try sample(id: 1, pts: .zero)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(firstSample)
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [1])
        }

        harness.synchronizer.setCurrentTime(floorInsideGap)
        renderer.emit(.automaticFlush(floorInsideGap))
        drain(harness.executor)
        try perform(on: harness.executor) {
            XCTAssertEqual(
                harness.pipeline.retainedReplaySampleIDs,
                [],
                "automatic recovery must remove A before B supplies its gap coverage"
            )
        }

        let secondSample = try sample(
            id: 2,
            pts: CMTime(value: 12, timescale: 10)
        )
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(secondSample)
            harness.pipeline.updateRecoveryFloor(floorInsideGap)
            try harness.pipeline.prepareAnchor(
                at: floorInsideGap,
                in: AudioContinuityIslandID(rawValue: 1)
            )
        }

        assertCoreError(.audioRendererFailed(
            CompressedAudioRetentionPolicy.unretainedAnchorError
        )) {
            try perform(on: harness.executor) {
                try harness.pipeline.prepareAnchor(
                    at: CMTime(value: 22, timescale: 10),
                    in: AudioContinuityIslandID(rawValue: 1)
                )
            }
        }
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testActivateContinuityIslandFlushesAndCannotReplayPreviousIslandAfterByteCap() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 4,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = try makeHarness(
            replayRetentionLimits: limits,
            replayHardCount: 10
        )
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        let nextIsland = AudioContinuityIslandID(rawValue: 2)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 1, timescale: 1),
                payloadBytes: 4
            ))
            harness.pipeline.activateContinuityIsland(
                nextIsland,
                generation: MediaGeneration(rawValue: 1)
            )
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 0)
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 1, timescale: 1),
                continuityIslandID: nextIsland,
                payloadBytes: 4
            ))
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [2])
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 4)
        }

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.suffix(1), [
            CMTime(value: 1, timescale: 1),
        ])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplayClearPathsResetByteCounter() throws {
        let limits = try CompressedAudioRetentionLimits(
            maximumCount: 10,
            maximumOwnedBytes: 4,
            latestTailHorizon: CMTime(value: 12, timescale: 1)
        )
        let harness = try makeHarness(replayRetentionLimits: limits)
        let firstRenderer = try XCTUnwrap(harness.renderers.snapshot.first)
        firstRenderer.configureReadiness(ready: true)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1, payloadBytes: 4))
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 4)
            harness.pipeline.flush(to: MediaGeneration(rawValue: 2))
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 0)

            let secondIsland = AudioContinuityIslandID(rawValue: 2)
            harness.pipeline.activateContinuityIsland(
                secondIsland,
                generation: MediaGeneration(rawValue: 2)
            )
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                generation: MediaGeneration(rawValue: 2),
                continuityIslandID: secondIsland,
                payloadBytes: 4
            ))
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 3),
                generation: MediaGeneration(rawValue: 2)
            )
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 0)

            try harness.pipeline.enqueue(try self.makeSample(
                id: 3,
                generation: MediaGeneration(rawValue: 2),
                continuityIslandID: AudioContinuityIslandID(rawValue: 3),
                payloadBytes: 4
            ))
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: MediaGeneration(rawValue: 3),
                fingerprint: self.fingerprint(3)
            )
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 0)

            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 4),
                generation: MediaGeneration(rawValue: 3)
            )
            try harness.pipeline.enqueue(try self.makeSample(
                id: 4,
                generation: MediaGeneration(rawValue: 3),
                continuityIslandID: AudioContinuityIslandID(rawValue: 4),
                payloadBytes: 4
            ))
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 4)
            harness.pipeline.stop()
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 0)
        }
    }
    func test44100Hz1152SamplePrerollUsesExactSampleClock() throws {
        let harness = try makeHarness()
        harness.decoderFactory.pushBody = { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp, frameCount: 1_152, sampleRate: 44_100)]
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        let packetDuration = CMTime(value: 1_152, timescale: 44_100)
        for index in 0..<10 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    pts: CMTimeMultiply(packetDuration, multiplier: Int32(index)),
                    duration: packetDuration
                ))
            }
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-pcm-preroll"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(
            ready: true,
            sufficient: false,
            maximumEnqueuesPerCallback: 10
        )
        pcm.fireReady()
        drain(harness.executor)

        XCTAssertEqual(pcm.snapshot.enqueuedPTS.count, 10)
        XCTAssertTrue(
            harness.pipeline.isReadyForPlayback,
            "44.1 kHz 的十帧约 261 ms，连续覆盖不应因舍入被重置"
        )
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testPCMQuarterSecondPrerollBecomesReadyWhenRendererBackpressuresBeforeSufficientFlag() throws {
        let harness = try makeHarness()
        harness.decoderFactory.pushBody = { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp, frameCount: 1_024)]
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        let packetDuration = CMTime(value: 1_024, timescale: 48_000)
        for index in 0..<12 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    pts: CMTimeMultiply(packetDuration, multiplier: Int32(index)),
                    duration: packetDuration
                ))
            }
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-pcm-preroll"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(
            ready: true,
            sufficient: false,
            maximumEnqueuesPerCallback: 12
        )
        pcm.fireReady()
        drain(harness.executor)

        XCTAssertEqual(pcm.snapshot.enqueuedPTS.count, 12)
        XCTAssertTrue(
            harness.pipeline.isReadyForPlayback,
            "a contiguous 256 ms PCM preroll must break the paused-clock backpressure deadlock"
        )
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testAirPlayPCMPrerollDoesNotScaleWithDownstreamOutputLatency() throws {
        let packetDuration = CMTime(value: 1_024, timescale: 48_000)
        let harness = try makeHarness(
            codec: .ac3,
            initialRouteCategory: .hdmi,
            clockMode: .externallyManaged
        )
        harness.decoderFactory.pushBody = { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp, frameCount: 1_024)]
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            harness.pipeline.setSharedTimelineOpened(true)
        }
        for index in 0..<12 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    codec: .ac3,
                    pts: CMTimeMultiply(packetDuration, multiplier: Int32(index)),
                    duration: packetDuration
                ))
            }
        }
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 2,
            ioBufferDuration: 0.020
        ))
        drain(harness.executor)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(
            ready: true,
            sufficient: false,
            maximumEnqueuesPerCallback: 12
        )
        pcm.fireReady()
        drain(harness.executor)

        XCTAssertEqual(pcm.snapshot.enqueuedPTS.count, 12)
        XCTAssertTrue(
            harness.pipeline.isReadyForPlayback,
            "下游 AirPlay 延迟只影响锚定提前量，不应放大本地 PCM 预卷门槛"
        )
        XCTAssertTrue(
            harness.synchronizer.rateSnapshot.isEmpty,
            "外部共享时钟必须保持由 PlaybackPipeline 独占控制"
        )
    }
    func testRunningRendererKeepsReadinessAcrossPrerollDipsAndAutomaticFlushes() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.preroll-latch")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let decoderFactory = FakePCMAudioDecoderFactory { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
        }
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { _, _ in },
            rendererFactory: renderers,
            decoderFactory: decoderFactory,
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            clockMode: .externallyManaged,
            readinessSink: { change, generation in
                readiness.append(change, generation: generation)
            }
        )
        try perform(on: executor) {
            try pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                fingerprint: self.fingerprint(1)
            )
            pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
        }
        let renderer = try XCTUnwrap(renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        for id in 1...4 {
            try perform(on: executor) {
                try pipeline.enqueue(try self.makeSample(
                    id: UInt64(id), pts: CMTime(value: Int64(id), timescale: 1)
                ))
            }
        }
        renderer.fireReady()
        drain(executor)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available])

        // A running renderer keeps flipping its startup-preroll indicator as it
        // consumes what it holds, and AVFoundation flushes it automatically from
        // time to time. Neither is a loss of audio: the pipeline refills the same
        // renderer from `replay`. Reporting these as invalidations closed the
        // playback readiness gate several times a second.
        for _ in 0..<10 {
            renderer.configureReadiness(ready: true, sufficient: false)
            renderer.fireReady()
            drain(executor)
            renderer.emit(.automaticFlush(CMTime(value: 2, timescale: 1)))
            drain(executor)
            renderer.configureReadiness(ready: true, sufficient: true)
            renderer.fireReady()
            drain(executor)
        }

        XCTAssertEqual(readiness.snapshot.map(\.change), [.available])
    }
    func testCompressedPrerollDoesNotUseInflatedLogicalPacketDuration() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: false)
        let logicalDuration = CMTime(value: 1, timescale: 2)
        let sample = try makeSample(id: 1, pts: .zero, duration: logicalDuration)
        let physicalDuration = CMSampleBufferGetOutputDuration(sample.sampleBuffer)
        XCTAssertEqual(CMTimeCompare(physicalDuration, CMTime(value: 1_024, timescale: 48_000)), 0)

        try perform(on: harness.executor) { try harness.pipeline.enqueue(sample) }

        XCTAssertFalse(harness.pipeline.isReadyForPlayback,
            "one physical AAC packet cannot supply the logical half-second interval as preroll")
        let coverage = try XCTUnwrap(harness.pipeline.acceptedCoverage)
        XCTAssertEqual(coverage.firstPTS, .zero)
        XCTAssertEqual(coverage.endPTS, physicalDuration)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [.zero])
        XCTAssertEqual(harness.pipeline.diagnostics.acceptedCompressedMediaDurationSeconds,
            logicalDuration.seconds)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testCompressedPrerollDoesNotBridgeSubMillisecondPhysicalOutputGaps() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: false)
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .bluetooth,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 0.20,
            ioBufferDuration: 0.01
        ))
        drain(harness.executor)
        let duration = CMTime(value: 1_024, timescale: 48_000)
        let stride = CMTimeAdd(duration, CMTime(value: 9, timescale: 10_000))
        try perform(on: harness.executor) {
            for index in 0..<21 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    pts: CMTimeMultiply(stride, multiplier: Int32(index)),
                    duration: duration
                ))
            }
        }

        // The health observer intentionally tolerates 1 ms timestamp rounding.
        // Its 466 ms span must not count 18 ms of holes toward the 460 ms
        // Bluetooth startup floor: physically accepted packets total 448 ms.
        let coverage = try XCTUnwrap(harness.pipeline.acceptedCoverage)
        XCTAssertEqual(CMTimeSubtract(coverage.endPTS, coverage.firstPTS).seconds,
            0.466, accuracy: 0.000_001)
        XCTAssertEqual(CMTimeMultiply(duration, multiplier: 21).seconds,
            0.448, accuracy: 0.000_001)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        XCTAssertFalse(renderer.hasSufficientMediaDataForReliablePlaybackStart)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, 21)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testCompressedPrerollRestartsAtPhysicalOutputGap() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: false)
        let duration = CMTime(value: 1_024, timescale: 48_000)
        let secondRunStart = CMTime(value: 1, timescale: 2)
        try perform(on: harness.executor) {
            for index in 0..<6 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    pts: CMTimeMultiply(duration, multiplier: Int32(index)),
                    duration: duration
                ))
            }
            for index in 0..<6 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 7),
                    pts: CMTimeAdd(secondRunStart, CMTimeMultiply(duration, multiplier: Int32(index))),
                    duration: duration
                ))
            }
        }
        XCTAssertFalse(harness.pipeline.isReadyForPlayback,
            "two separated 128 ms runs must not combine into a startup window")
        let partial = try XCTUnwrap(harness.pipeline.acceptedCoverage)
        XCTAssertEqual(partial.firstPTS, secondRunStart)
        XCTAssertEqual(CMTimeSubtract(partial.endPTS, partial.firstPTS).seconds,
            0.128, accuracy: 0.000_001)

        try perform(on: harness.executor) {
            for index in 6..<12 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 7),
                    pts: CMTimeAdd(secondRunStart, CMTimeMultiply(duration, multiplier: Int32(index))),
                    duration: duration
                ))
            }
        }
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, 18)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testCompressedAnchorReplayRebuildsPrerollFromCurrentQueueAcceptance() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        // tvOS 27's receiver has no renderer-sufficiency signal. The accepted
        // queue itself must prove preroll, including after a destructive flush.
        renderer.configureReadiness(ready: true, sufficient: false)
        let duration = CMTime(value: 1_024, timescale: 48_000)
        let samplePTS = (0..<13).map { CMTimeMultiply(duration, multiplier: Int32($0)) }
        try perform(on: harness.executor) {
            for (index, pts) in samplePTS.enumerated() {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1), pts: pts, duration: duration
                ))
            }
        }
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        let original = try XCTUnwrap(harness.pipeline.acceptedCoverage)
        let acceptedDuration = harness.pipeline.diagnostics.acceptedCompressedMediaDurationSeconds
        XCTAssertEqual(acceptedDuration, CMTimeMultiply(duration, multiplier: 13).seconds,
            accuracy: 0.000_001)
        let initialFlushCount = renderer.snapshot.operations.filter { $0 == "flush" }.count

        renderer.configureReadiness(ready: false, sufficient: false)
        try perform(on: harness.executor) {
            try harness.pipeline.prepareAnchor(at: .zero, in: .init(rawValue: 1))
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, (1...13).map(UInt64.init))
            XCTAssertEqual(harness.pipeline.retainedReplayPayloadBytes, 26)
        }
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        XCTAssertNil(harness.pipeline.acceptedCoverage)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, samplePTS)
        XCTAssertTrue(renderer.snapshot.pendingPTS.isEmpty)
        XCTAssertEqual(harness.pipeline.diagnostics.pendingSampleCount, 13)

        // Half the old queue is insufficient. Historical acceptance must not
        // survive the flush or be counted as new media while replay is blocked.
        renderer.configureReadiness(ready: true, sufficient: false, maximumEnqueuesPerCallback: 6)
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        let partial = try XCTUnwrap(harness.pipeline.acceptedCoverage)
        XCTAssertGreaterThan(partial.queueEpisode, original.queueEpisode)
        XCTAssertEqual(partial.firstPTS, .zero)
        XCTAssertEqual(CMTimeCompare(partial.endPTS, CMTimeMultiply(duration, multiplier: 6)), 0)
        XCTAssertEqual(harness.pipeline.diagnostics.pendingSampleCount, 7)
        XCTAssertEqual(harness.pipeline.diagnostics.acceptedCompressedMediaDurationSeconds,
            acceptedDuration)

        renderer.configureReadiness(ready: true, sufficient: false)
        renderer.fireReady()
        drain(harness.executor)

        XCTAssertTrue(harness.pipeline.isReadyForPlayback,
            "reaccepted current-queue media must rebuild native compressed preroll")
        XCTAssertFalse(renderer.hasSufficientMediaDataForReliablePlaybackStart)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, samplePTS + samplePTS)
        XCTAssertEqual(renderer.snapshot.pendingPTS, samplePTS)
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count,
            initialFlushCount + 1)
        XCTAssertEqual(harness.pipeline.diagnostics.pendingSampleCount, 0)
        XCTAssertEqual(harness.pipeline.diagnostics.acceptedCompressedMediaDurationSeconds,
            acceptedDuration)
        let replayed = try XCTUnwrap(harness.pipeline.acceptedCoverage)
        XCTAssertEqual(replayed.epoch, original.epoch)
        XCTAssertEqual(replayed.generation, original.generation)
        XCTAssertEqual(replayed.continuityIslandID, original.continuityIslandID)
        XCTAssertEqual(replayed.queueEpisode, partial.queueEpisode)
        XCTAssertEqual(replayed.firstPTS, original.firstPTS)
        XCTAssertEqual(replayed.endPTS, original.endPTS)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testSynchronousAnchorReplayKeepsOneEnqueueStackAcrossBufferedBurst() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.anchor-burst")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let preparation = SynchronousAudioAnchorPreparation(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer, executor: executor,
            failureSink: { _, _ in XCTFail("buffered anchor replay must not fail") },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            clockMode: .externallyManaged,
            readinessSink: { change, _ in preparation.receive(change) }
        )
        preparation.install(pipeline, island: .init(rawValue: 1))
        let duration = CMTime(value: 1_024, timescale: 48_000)
        let samplePTS = (0..<64).map { CMTimeMultiply(duration, multiplier: Int32($0)) }
        try perform(on: executor) {
            try pipeline.configure(format: try self.makeFormat(codec: .aac), codec: .aac,
                generation: .init(rawValue: 1), fingerprint: self.fingerprint(1))
            pipeline.activateContinuityIsland(.init(rawValue: 1), generation: .init(rawValue: 1))
            for (index, pts) in samplePTS.enumerated() {
                try pipeline.enqueue(try self.makeSample(id: UInt64(index + 1),
                    pts: pts, duration: duration))
            }
        }
        let renderer = try XCTUnwrap(renderers.snapshot.first)
        XCTAssertTrue(renderer.snapshot.enqueuedPTS.isEmpty)
        renderer.configureReadiness(ready: true, sufficient: true)
        renderer.fireReady()
        drain(executor)

        XCTAssertEqual(preparation.snapshot.count, 1)
        XCTAssertNil(preparation.snapshot.error)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, samplePTS + samplePTS)
        XCTAssertEqual(renderer.snapshot.pendingPTS, samplePTS)
        XCTAssertEqual(renderer.snapshot.maximumEnqueueCallDepth, 1,
            "synchronous completions must not recursively pump the buffered tail")
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(pipeline.diagnostics.pendingSampleCount, 0)
    }
    func testSynchronousReadinessStopFencesSuspendedReceiverAcceptance() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.readiness-stop")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let action = SynchronousAudioReadinessAction()
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer, executor: executor,
            failureSink: { _, _ in XCTFail("stopping readiness must not fail") },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            clockMode: .externallyManaged,
            readinessSink: { change, _ in action.receive(change) }
        )
        action.install(pipeline) { $0.stop() }
        try perform(on: executor) {
            try pipeline.configure(format: try self.makeFormat(codec: .aac), codec: .aac,
                generation: .init(rawValue: 1), fingerprint: self.fingerprint(1))
            pipeline.activateContinuityIsland(.init(rawValue: 1), generation: .init(rawValue: 1))
        }
        let renderer = try XCTUnwrap(renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        renderer.holdEnqueueCompletions = true
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(id: 1, pts: .zero))
        }
        XCTAssertEqual(action.callCount, 1)
        XCTAssertEqual(renderer.heldEnqueueCount, 1)
        XCTAssertEqual(synchronizer.removalCount, 1)
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertNil(pipeline.acceptedCoverage)

        renderer.completeEnqueue(.accepted)
        drain(executor)
        synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(executor)

        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertNil(pipeline.acceptedCoverage)
        XCTAssertEqual(pipeline.diagnostics.pendingSampleCount, 0)
        XCTAssertEqual(renderers.snapshot.count, 1)
        XCTAssertEqual(renderer.heldEnqueueCount, 0)
        XCTAssertEqual(renderer.snapshot.maximumEnqueueCallDepth, 1)
        XCTAssertEqual(action.callCount, 1)
    }
    func testSynchronousReadinessAnchorPreparationReplaysOnceWithoutAnotherInput() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.reentrant-anchor")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let preparation = SynchronousAudioAnchorPreparation(executor: executor)
        let failures = LockedAudioFailures(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { error, generation in
                failures.append(error, generation: generation)
            },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            clockMode: .externallyManaged,
            readinessSink: { change, generation in
                readiness.append(change, generation: generation)
                preparation.receive(change)
            }
        )
        let generation = MediaGeneration(rawValue: 1)
        let island = AudioContinuityIslandID(rawValue: 1)
        preparation.install(pipeline, island: island)
        try perform(on: executor) {
            try pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: generation,
                fingerprint: self.fingerprint(1)
            )
            pipeline.activateContinuityIsland(island, generation: generation)
        }
        let renderer = try XCTUnwrap(renderers.snapshot.first)
        let sample = try makeSample(id: 1, pts: .zero)
        let expectedEnd = CMTimeAdd(
            CMSampleBufferGetOutputPresentationTimeStamp(sample.sampleBuffer),
            CMSampleBufferGetOutputDuration(sample.sampleBuffer)
        )
        let initialFlushCount = renderer.snapshot.operations.filter { $0 == "flush" }.count
        renderer.configureReadiness(ready: true, sufficient: true)

        // The real shared gate calls prepareAnchor synchronously from the first
        // .available callback. No later packet or synthetic ready callback may
        // be needed to refill the queue that this preparation just flushed.
        try perform(on: executor) { try pipeline.enqueue(sample) }
        drain(executor)

        let prepared = preparation.snapshot
        XCTAssertEqual(prepared.count, 1)
        XCTAssertNil(prepared.error)
        let before = try XCTUnwrap(prepared.coverageBefore)
        XCTAssertEqual(before.generation, generation)
        XCTAssertEqual(before.continuityIslandID, island)
        XCTAssertEqual(before.firstPTS, .zero)
        XCTAssertEqual(before.endPTS, expectedEnd)
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count,
            initialFlushCount + 1)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS, [.zero, .zero])
        XCTAssertEqual(renderer.snapshot.pendingPTS, [.zero])
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available, .invalidated, .available])
        XCTAssertTrue(failures.snapshot.isEmpty)
        let after = try XCTUnwrap(pipeline.acceptedCoverage)
        XCTAssertEqual(after.epoch, before.epoch)
        XCTAssertEqual(after.generation, before.generation)
        XCTAssertEqual(after.continuityIslandID, before.continuityIslandID)
        XCTAssertGreaterThan(after.queueEpisode, before.queueEpisode)
        XCTAssertEqual(after.firstPTS, before.firstPTS)
        XCTAssertEqual(after.endPTS, before.endPTS)
    }
    func testPrepareAnchorInvalidatesRunningTimelineReadinessUntilRendererReprerolls() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.anchor-preroll")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { _, _ in },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { sample in
                [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
            },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            clockMode: .externallyManaged,
            readinessSink: { change, generation in
                readiness.append(change, generation: generation)
            }
        )
        let generation = MediaGeneration(rawValue: 1)
        let island = AudioContinuityIslandID(rawValue: 1)
        try perform(on: executor) {
            try pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: generation,
                fingerprint: self.fingerprint(1)
            )
            pipeline.activateContinuityIsland(island, generation: generation)
        }
        let renderer = try XCTUnwrap(renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 1, timescale: 2)
            ))
        }
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available])
        try perform(on: executor) {
            pipeline.setSharedTimelineOpened(true)
        }

        // prepareAnchor performs a destructive renderer flush. Model the real
        // renderer's post-flush state before the call returns: the old startup
        // preroll must not survive onto the replayed queue.
        renderer.configureReadiness(ready: true, sufficient: false)
        try perform(on: executor) {
            try pipeline.prepareAnchor(at: .zero, in: island)
        }

        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .invalidated]
        )

        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 2),
                duration: CMTime(value: 1, timescale: 2)
            ))
        }
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .invalidated, .available]
        )
    }
    func testExternallyManagedAutomaticFlushReplaysFiveSecondBurstFromCurrentClock() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.external-flush-time")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { _, _ in },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { sample in
                [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
            },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            clockMode: .externallyManaged
        )
        try perform(on: executor) {
            try pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                fingerprint: self.fingerprint(1)
            )
            pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
        }
        let renderer = try XCTUnwrap(renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        let packetDuration = CMTime(value: 1_024, timescale: 44_100)
        for index in 0..<216 {
            try perform(on: executor) {
                try pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    pts: CMTimeMultiply(packetDuration, multiplier: Int32(index)),
                    duration: packetDuration
                ))
            }
        }
        let initialEnqueueCount = renderer.snapshot.enqueuedPTS.count
        XCTAssertEqual(initialEnqueueCount, 216)

        let blockerEntered = DispatchSemaphore(value: 0)
        let unblockExecutor = DispatchSemaphore(value: 0)
        executor.submit {
            blockerEntered.signal()
            _ = unblockExecutor.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 2), .success)

        let capturedTime = CMTime(value: 2, timescale: 1)
        let executionTime = CMTime(value: 3, timescale: 1)
        synchronizer.setCurrentTime(capturedTime)
        renderer.emit(.automaticFlush(CMTime(value: 1, timescale: 1)))
        executor.submit { synchronizer.setCurrentTime(executionTime) }
        unblockExecutor.signal()
        drain(executor)

        let replayed = Array(renderer.snapshot.enqueuedPTS.dropFirst(initialEnqueueCount))
        let first = try XCTUnwrap(replayed.first)
        XCTAssertGreaterThan(CMTimeCompare(first, CMTimeSubtract(executionTime, packetDuration)), 0)
        XCTAssertLessThanOrEqual(CMTimeCompare(first, executionTime), 0)
        XCTAssertTrue(synchronizer.rateSnapshot.isEmpty)
    }
    func testFlushInvalidatesReadinessAndRequiresFreshPreroll() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)

        // A real renderer reports no startup preroll once it has been flushed.
        renderer.configureReadiness(ready: true, sufficient: false)
        harness.pipeline.flush(to: MediaGeneration(rawValue: 2))
        drain(harness.executor)
        performWithoutThrow(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 2)
            )
        }

        // The preroll latch must not survive a flush: the renderer is empty again,
        // so readiness has to be re-earned rather than inherited.
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1),
                generation: MediaGeneration(rawValue: 2)
            ))
        }
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
    }
    func testCompressedStartupWaitsForRendererSufficiencyAcrossOutputConfigurationRecovery() throws {
        let harness = try makeHarness(codec: .ac3)
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: false)

        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        for id in 1...5 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    codec: .ac3,
                    pts: CMTime(value: Int64((id - 1) * 30), timescale: 1_000),
                    duration: CMTime(value: 30, timescale: 1_000)
                ))
            }
        }
        drain(harness.executor)

        XCTAssertEqual(compressed.snapshot.enqueuedPTS.count, 5)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        compressed.emit(.outputConfigurationChanged)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(compressed.snapshot.operations.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(harness.pipeline.recoveryCount, 1)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        compressed.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 6,
                codec: .ac3,
                pts: CMTime(value: 150, timescale: 1_000),
                duration: CMTime(value: 30, timescale: 1_000)
            ))
        }
        drain(harness.executor)

        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
    }
    func testCompressedRouteBecomesReadyWhenMinimumCompressedPrerollIsEnqueuedEvenIfSufficientFlagIsFalse() throws {
        let harness = try makeHarness(codec: .ac3)
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: false)

        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        for id in 1...10 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    codec: .ac3,
                    pts: CMTime(value: Int64((id - 1) * 30), timescale: 1_000),
                    duration: CMTime(value: 30, timescale: 1_000)
                ))
            }
        }
        drain(harness.executor)

        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
    }
    func testCompressedRoutePrerollAdaptsToBluetoothOutputLatency() throws {
        let harness = try makeHarness(codec: .ac3)
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: false)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .bluetooth,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 0.20,
            ioBufferDuration: 0.01
        ))
        drain(harness.executor)

        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        // 10 samples * 30ms = 300ms < required (200ms + 10ms + 250ms = 460ms)
        for id in 1...10 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    codec: .ac3,
                    pts: CMTime(value: Int64((id - 1) * 30), timescale: 1_000),
                    duration: CMTime(value: 30, timescale: 1_000)
                ))
            }
        }
        drain(harness.executor)

        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        // 6 more samples: total 16 * 30ms = 480ms >= 460ms
        for id in 11...16 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    codec: .ac3,
                    pts: CMTime(value: Int64((id - 1) * 30), timescale: 1_000),
                    duration: CMTime(value: 30, timescale: 1_000)
                ))
            }
        }
        drain(harness.executor)

        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
    }
    func test实际接纳前没有覆盖且连续压缩样本延伸到各自结尾() throws {
        // 撤销 accepted 后的覆盖更新，或把尚未送入 renderer 的输入当作覆盖，都会失败。
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        let observer: any AudioRendererCoverageObserving = harness.pipeline
        let frameDuration = CMTime(value: 1_024, timescale: 48_000)
        let firstSample = try makeSample(id: 1, pts: CMTime(value: 1, timescale: 1), duration: frameDuration)
        XCTAssertEqual(CMTimeCompare(CMSampleBufferGetOutputDuration(firstSample.sampleBuffer), frameDuration), 0,
            "AAC 夹具的实际输出时长必须与 48000 Hz 的 1024 帧一致")
        XCTAssertNil(observer.acceptedCoverage)

        renderer.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(firstSample)
        }
        XCTAssertNil(observer.acceptedCoverage, "保留队列中的样本尚未成为 renderer 覆盖")

        renderer.configureReadiness(ready: true)
        renderer.fireReady()
        drain(harness.executor)
        let first = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(first.generation, MediaGeneration(rawValue: 1))
        XCTAssertEqual(first.continuityIslandID, AudioContinuityIslandID(rawValue: 1))
        XCTAssertEqual(CMTimeCompare(first.firstPTS, CMTime(value: 1, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(first.endPTS, CMTime(value: 49_024, timescale: 48_000)), 0)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 49_024, timescale: 48_000),
                duration: frameDuration
            ))
        }
        let continuous = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(continuous.epoch, first.epoch)
        XCTAssertEqual(CMTimeCompare(continuous.firstPTS, CMTime(value: 1, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(continuous.endPTS, CMTime(value: 50_048, timescale: 48_000)), 0,
            "覆盖结尾必须包含连续样本的实际 duration")
    }
    func test暂时背压不能把尚未接纳的样本计入覆盖结尾() throws {
        // 若 backpressured 分支也推进覆盖，第二个样本会提前把结尾推到两帧结尾。
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        let observer: any AudioRendererCoverageObserving = harness.pipeline
        let frameDuration = CMTime(value: 1_024, timescale: 48_000)
        let firstSample = try makeSample(id: 1, pts: CMTime(value: 2, timescale: 1), duration: frameDuration)
        let secondSample = try makeSample(id: 2, pts: CMTime(value: 97_024, timescale: 48_000), duration: frameDuration)
        XCTAssertEqual(CMTimeCompare(CMSampleBufferGetOutputDuration(firstSample.sampleBuffer), frameDuration), 0)
        XCTAssertEqual(CMTimeCompare(CMSampleBufferGetOutputDuration(secondSample.sampleBuffer), frameDuration), 0)
        renderer.configureReadiness(ready: true)
        renderer.configureEnqueueResults([.accepted, .backpressured, .accepted])
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(firstSample)
            try harness.pipeline.enqueue(secondSample)
        }
        let held = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(CMTimeCompare(held.firstPTS, CMTime(value: 2, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(held.endPTS, CMTime(value: 97_024, timescale: 48_000)), 0,
            "背压期间保留的第二个样本不能扩展实际覆盖")

        renderer.fireReady()
        drain(harness.executor)
        let accepted = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(accepted.epoch, held.epoch)
        XCTAssertEqual(CMTimeCompare(accepted.firstPTS, CMTime(value: 2, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(accepted.endPTS, CMTime(value: 98_048, timescale: 48_000)), 0,
            "解除背压后只有成功接纳才可延伸覆盖")
    }
    func test清空切岛和更换渲染器不能继承旧接纳覆盖() throws {
        // 遗漏自动 flush、切岛、generation flush 或 replacement 的覆盖失效都会失败。
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        let observer: any AudioRendererCoverageObserving = harness.pipeline
        let frameDuration = CMTime(value: 1_024, timescale: 48_000)
        let firstSample = try makeSample(id: 1, pts: CMTime(value: 1, timescale: 1), duration: frameDuration)
        XCTAssertEqual(CMTimeCompare(CMSampleBufferGetOutputDuration(firstSample.sampleBuffer), frameDuration), 0)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(firstSample)
        }
        _ = try XCTUnwrap(observer.acceptedCoverage)

        renderer.configureReadiness(ready: false)
        renderer.emit(.automaticFlush(CMTime(value: 1, timescale: 1)))
        drain(harness.executor)
        XCTAssertNil(observer.acceptedCoverage, "系统清空物理队列后历史接纳不再证明当前覆盖")
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)
        XCTAssertNil(observer.acceptedCoverage, "重播仍受背压时不能恢复旧覆盖")
        renderer.configureReadiness(ready: true)
        renderer.fireReady()
        drain(harness.executor)
        _ = try XCTUnwrap(observer.acceptedCoverage)

        let secondIsland = AudioContinuityIslandID(rawValue: 2)
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(secondIsland, generation: MediaGeneration(rawValue: 1))
        }
        XCTAssertNil(observer.acceptedCoverage, "新的连续岛不能继承上一岛的覆盖")
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 4, timescale: 1),
                duration: frameDuration,
                continuityIslandID: secondIsland
            ))
        }
        let second = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(second.continuityIslandID, secondIsland)
        XCTAssertEqual(CMTimeCompare(second.firstPTS, CMTime(value: 4, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(second.endPTS, CMTime(value: 193_024, timescale: 48_000)), 0)

        let nextGeneration = MediaGeneration(rawValue: 2)
        let thirdIsland = AudioContinuityIslandID(rawValue: 3)
        try perform(on: harness.executor) {
            harness.pipeline.flush(to: nextGeneration)
            harness.pipeline.activateContinuityIsland(thirdIsland, generation: nextGeneration)
        }
        XCTAssertNil(observer.acceptedCoverage, "generation flush 必须撤销旧 epoch 的接纳证据")
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 3,
                pts: CMTime(value: 6, timescale: 1),
                duration: frameDuration,
                generation: nextGeneration,
                continuityIslandID: thirdIsland
            ))
        }
        let current = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertNotEqual(current.epoch, second.epoch)
        XCTAssertEqual(current.generation, nextGeneration)
        XCTAssertEqual(current.continuityIslandID, thirdIsland)
        XCTAssertEqual(CMTimeCompare(current.firstPTS, CMTime(value: 6, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(current.endPTS, CMTime(value: 289_024, timescale: 48_000)), 0)

        renderer.emit(.failed("接纳覆盖更换渲染器"))
        drain(harness.executor)
        XCTAssertNil(observer.acceptedCoverage, "旧 renderer 进入移除过程即不再具有当前覆盖")
        harness.synchronizer.completeRemoval(index: harness.synchronizer.removalCount - 1, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertNil(observer.acceptedCoverage, "新 renderer 尚未接纳重播前覆盖必须为空")
        renderer.fireReady()
        drain(harness.executor)
        XCTAssertNil(observer.acceptedCoverage, "旧 renderer 的迟到 ready 不能恢复新 renderer 的覆盖")

        replacement.configureReadiness(ready: true)
        replacement.fireReady()
        drain(harness.executor)
        let replayed = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(replayed.generation, nextGeneration)
        XCTAssertEqual(replayed.continuityIslandID, thirdIsland)
        XCTAssertEqual(CMTimeCompare(replayed.firstPTS, CMTime(value: 6, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(replayed.endPTS, CMTime(value: 289_024, timescale: 48_000)), 0)
    }
    func testPCM覆盖使用实际输出样本时间而不是压缩输入时间() throws {
        // 若沿用压缩 parser 输入的 1 秒起点和 1 秒 duration，覆盖会错误落在 [1, 2]。
        let harness = makeCapabilityHarness(initialRouteCategory: .hdmi)
        harness.decodeCapability.supported = false
        harness.decoderFactory.pushBody = { _ in
            [
                try self.makePCMBuffer(pts: CMTime(value: 5, timescale: 1), frameCount: 12_000),
                try self.makePCMBuffer(pts: CMTime(value: 21, timescale: 4), frameCount: 6_000),
            ]
        }
        let observer: any AudioRendererCoverageObserving = harness.pipeline
        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                self.makeRenderConfiguration(codec: .aac, extradata: Data([0x11, 0x90]), fingerprint: self.fingerprint(1)),
                generation: MediaGeneration(rawValue: 1)
            )
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1), generation: MediaGeneration(rawValue: 1)
            )
        }
        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertNil(observer.acceptedCoverage)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.configureEnqueueResults([.accepted, .backpressured, .accepted])
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }
        let firstPCM = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(CMTimeCompare(firstPCM.firstPTS, CMTime(value: 5, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(firstPCM.endPTS, CMTime(value: 21, timescale: 4)), 0,
            "48000 Hz 的 12000 帧实际覆盖四分之一秒，第二个 PCM 样本尚未接纳")

        renderer.fireReady()
        drain(harness.executor)
        let allPCM = try XCTUnwrap(observer.acceptedCoverage)
        XCTAssertEqual(allPCM.epoch, firstPCM.epoch)
        XCTAssertEqual(allPCM.generation, MediaGeneration(rawValue: 1))
        XCTAssertEqual(allPCM.continuityIslandID, AudioContinuityIslandID(rawValue: 1))
        XCTAssertEqual(CMTimeCompare(allPCM.firstPTS, CMTime(value: 5, timescale: 1)), 0)
        XCTAssertEqual(CMTimeCompare(allPCM.endPTS, CMTime(value: 43, timescale: 8)), 0,
            "后续 6000 帧再增加八分之一秒，结尾不能取压缩输入或未接纳队列")
    }
}
