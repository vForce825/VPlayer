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

final class AudioRenderPipelineLifecycleAndRouteTests: XCTestCase, AudioRenderPipelineTestSupport, @unchecked Sendable {
    func testAwaitedStopCompletesExactlyOnceAfterRemovalSuccessFailureAndRepeatedCalls() async throws {
        for didRemove in [true, false] {
            let harness = try makeHarness()
            let completions = LockedAudioCompletionCount()
            let first = Task {
                await harness.pipeline.stopAwaitingRendererRemoval()
                completions.increment()
            }
            let second = Task {
                await harness.pipeline.stopAwaitingRendererRemoval()
                completions.increment()
            }

            try await eventually { harness.synchronizer.removalCount == 1 }
            XCTAssertEqual(completions.value, 0)
            harness.synchronizer.completeRemoval(didRemove: didRemove)
            await first.value
            await second.value
            XCTAssertEqual(completions.value, 2)
            XCTAssertEqual(harness.synchronizer.removalCount, 1)

            harness.synchronizer.completeRemoval(didRemove: didRemove)
            drain(harness.executor)
            XCTAssertEqual(completions.value, 2)
            await harness.pipeline.stopAwaitingRendererRemoval()
            XCTAssertEqual(harness.synchronizer.removalCount, 1)
        }
    }
    func testAwaitedStopDeadlineCompletesWhenSynchronizerNeverCallsBack() async throws {
        let harness = try makeHarness()
        let completions = LockedAudioCompletionCount()
        let stop = Task {
            await harness.pipeline.stopAwaitingRendererRemoval()
            completions.increment()
        }
        try await eventually { harness.synchronizer.removalCount == 1 }

        harness.recoveryScheduler.advance(by: .seconds(2))
        drain(harness.executor)
        await stop.value
        XCTAssertEqual(completions.value, 1)

        harness.synchronizer.completeRemoval(didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(completions.value, 1)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
    }
    func testAwaitedStopHandlesNoRendererAndPendingConfigureRemovalWithoutCreatingReplacement() async throws {
        let unconfigured = try makeHarness(configure: false)
        await unconfigured.pipeline.stopAwaitingRendererRemoval()
        XCTAssertEqual(unconfigured.synchronizer.removalCount, 0)

        let pending = try makeHarness()
        try perform(on: pending.executor) {
            try pending.pipeline.configure(
                format: try self.makeFormat(codec: .ac3),
                codec: .ac3,
                generation: MediaGeneration(rawValue: 2),
                fingerprint: self.fingerprint(2)
            )
        }
        XCTAssertEqual(pending.synchronizer.removalCount, 1)
        let stopsBefore = pending.routeMonitor.stopCountSnapshot
        let completion = LockedAudioCompletionCount()
        let stop = Task {
            await pending.pipeline.stopAwaitingRendererRemoval()
            completion.increment()
        }
        try await eventually { pending.routeMonitor.stopCountSnapshot > stopsBefore }
        drain(pending.executor)
        XCTAssertEqual(completion.value, 0)

        pending.synchronizer.completeRemoval(didRemove: true)
        await stop.value
        XCTAssertEqual(completion.value, 1)
        XCTAssertEqual(pending.renderers.snapshot.count, 1)
    }
    func testSynchronousStopStronglyRetainsCleanupUntilAsynchronousRemovalCallback() async throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.stop-retention")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let decoderFactory = FakePCMAudioDecoderFactory { _ in [] }
        let routeMonitor = FakeAudioRouteMonitor()
        let support = FakeAudioFormatSupportChecker()
        let failures = LockedAudioFailures(executor: executor)
        weak var weakPipeline: AudioRenderPipeline?

        do {
            let pipeline = AudioRenderPipeline(
                synchronizer: synchronizer,
                executor: executor,
                failureSink: { error, generation in failures.append(error, generation: generation) },
                rendererFactory: renderers,
                decoderFactory: decoderFactory,
                routeMonitor: routeMonitor,
                decodeCapabilityChecker: support,
                pcmOutputValidator: support
            )
            weakPipeline = pipeline
            try perform(on: executor) {
                try pipeline.configure(
                    format: try self.makeFormat(codec: .aac),
                    codec: .aac,
                    generation: MediaGeneration(rawValue: 1),
                    fingerprint: self.fingerprint(1)
                )
                pipeline.stop()
            }
        }

        XCTAssertNotNil(weakPipeline)
        XCTAssertEqual(synchronizer.removalCount, 1)
        synchronizer.completeRemoval(didRemove: true)
        drain(executor)
        synchronizer.releaseRemoval()
        try await eventually { weakPipeline == nil }
    }
    func testCompletionAwareProtocolRequirementDefaultsToLegacySynchronousStop() async {
        let legacy: any AudioRenderPipelineProtocol = LegacySynchronousAudioPipeline()
        await legacy.stopAwaitingRendererRemoval()
        XCTAssertEqual((legacy as? LegacySynchronousAudioPipeline)?.stopCount, 1)
        XCTAssertEqual(legacy.diagnostics, .zero)
    }
    func testReplacementConstructionOrAttachFailureFallsBackWithoutRemovingMissingRenderer() throws {
        for failure in ["create", "attach"] {
            let harness = try makeHarness()
            let original = try XCTUnwrap(harness.renderers.snapshot.first)
            original.configureReadiness(ready: true)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1))
            }
            original.emit(.failed("original:\(failure)"))
            drain(harness.executor)
            if failure == "create" {
                harness.renderers.configureNextCreateError(
                    .audioRendererFailed("replacement.create"),
                    for: .compressed
                )
            } else {
                harness.synchronizer.configureNextAttachError(
                    .audioRendererFailed("replacement.attach")
                )
            }

            harness.synchronizer.completeRemoval(index: 0, didRemove: true)
            drain(harness.executor)

            XCTAssertEqual(harness.synchronizer.removalCount, 1)
            XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
            XCTAssertEqual(harness.renderers.snapshot.last?.mediaKind, .linearPCM)
            XCTAssertEqual(harness.decoderFactory.snapshot.count, 1)
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
        }
    }
    func testInitialCompressedAttachFailureRollsBackUnattachedCandidate() throws {
        let harness = try makeHarness(configure: false)
        let expected = PlaybackCoreError.audioRendererFailed("initial.compressed.attach")
        harness.synchronizer.configureNextAttachError(expected)

        assertCoreError(expected) {
            try perform(on: harness.executor) {
                try harness.pipeline.configure(
                    format: try self.makeFormat(codec: .aac),
                    codec: .aac,
                    generation: MediaGeneration(rawValue: 1),
                    fingerprint: self.fingerprint(1)
                )
            }
        }

        let candidate = try XCTUnwrap(harness.renderers.snapshot.first)
        XCTAssertEqual(candidate.snapshot.observationStartCount, 1)
        XCTAssertEqual(candidate.snapshot.observationStopCount, 1)
        XCTAssertNil(candidate.captureEventHandler())
        XCTAssertTrue(harness.synchronizer.attachedSnapshot.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        performWithoutThrow(on: harness.executor) { harness.pipeline.stop() }
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
    }
    func testUnavailableDecoderPCMRendererCreateFailureDestroysStagedDecoder() throws {
        let harness = makeCapabilityHarness()
        harness.decodeCapability.supported = false
        let expected = PlaybackCoreError.audioRendererFailed("initial.pcm.create")
        harness.renderers.configureNextCreateError(expected, for: .linearPCM)

        assertCoreError(expected) {
            try perform(on: harness.executor) {
                try harness.pipeline.configure(
                    self.makeRenderConfiguration(
                        codec: .aac,
                        extradata: Data([0x12, 0x10]),
                        fingerprint: self.fingerprint(1)
                    ),
                    generation: MediaGeneration(rawValue: 1)
                )
            }
        }

        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.first)
        XCTAssertEqual(decoder.destroyCountSnapshot, 1)
        XCTAssertTrue(harness.renderers.snapshot.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        performWithoutThrow(on: harness.executor) { harness.pipeline.stop() }
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(decoder.destroyCountSnapshot, 1)
    }
    func testUnavailableDecoderPCMRendererAttachFailureRollsBackStagedResources() throws {
        let harness = makeCapabilityHarness()
        harness.decodeCapability.supported = false
        let expected = PlaybackCoreError.audioRendererFailed("initial.pcm.attach")
        harness.synchronizer.configureNextAttachError(expected)

        assertCoreError(expected) {
            try perform(on: harness.executor) {
                try harness.pipeline.configure(
                    self.makeRenderConfiguration(
                        codec: .aac,
                        extradata: Data([0x12, 0x10]),
                        fingerprint: self.fingerprint(1)
                    ),
                    generation: MediaGeneration(rawValue: 1)
                )
            }
        }

        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.first)
        let candidate = try XCTUnwrap(harness.renderers.snapshot.first)
        XCTAssertEqual(decoder.destroyCountSnapshot, 1)
        XCTAssertEqual(candidate.snapshot.observationStopCount, 1)
        XCTAssertNil(candidate.captureEventHandler())
        XCTAssertTrue(harness.synchronizer.attachedSnapshot.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        performWithoutThrow(on: harness.executor) { harness.pipeline.stop() }
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(decoder.destroyCountSnapshot, 1)
    }
    func testPCMFallbackAttachFailureRollsBackStagedResourcesAndEmitsExactError() throws {
        let harness = try makeHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: original,
            in: harness,
            reason: "fallback-attach"
        )
        let expected = PlaybackCoreError.audioRendererFailed("fallback.pcm.attach")
        harness.synchronizer.configureNextAttachError(expected)

        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.first)
        let candidate = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(candidate.mediaKind, .linearPCM)
        XCTAssertEqual(candidate.snapshot.observationStopCount, 1)
        XCTAssertNil(candidate.captureEventHandler())
        XCTAssertEqual(decoder.destroyCountSnapshot, 1)
        XCTAssertEqual(harness.failures.snapshot, [
            AudioFailureRecord(error: expected, generation: MediaGeneration(rawValue: 1)),
        ])

        performWithoutThrow(on: harness.executor) { harness.pipeline.stop() }
        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertEqual(decoder.destroyCountSnapshot, 1)
    }
    func testUnavailableLocalSystemDecoderStartsDirectlyOnPCM() throws {
        let harness = makeCapabilityHarness(initialRouteCategory: .hdmi)
        harness.decodeCapability.supported = false

        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                self.makeRenderConfiguration(
                    codec: .aac,
                    extradata: Data([0xDE, 0xAD]),
                    fingerprint: self.fingerprint(1)
                ),
                generation: MediaGeneration(rawValue: 1)
            )
        }

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.linearPCM])
        XCTAssertEqual(harness.decoderFactory.creationSnapshot.map(\.extradata), [Data([0xDE, 0xAD])])
        XCTAssertEqual(harness.pipeline.diagnostics.lastFallbackReason, .systemDecoderUnavailable)
        XCTAssertEqual(harness.decodeCapability.formatIDSnapshot, [kAudioFormatMPEG4AAC])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testAvailableLocalDecoderStartsCompressedRegardlessOfOutputRoute() throws {
        for category in [AudioOutputRouteCategory.hdmi, .airPlay, .other, .none] {
            let harness = makeCapabilityHarness(initialRouteCategory: category)
            harness.decodeCapability.supported = true

            try perform(on: harness.executor) {
                try harness.pipeline.configure(
                    self.makeRenderConfiguration(
                        codec: .aac,
                        extradata: Data([0xCA, 0xFE]),
                        fingerprint: self.fingerprint(1)
                    ),
                    generation: MediaGeneration(rawValue: 1)
                )
            }

            XCTAssertEqual(harness.pipeline.route, .systemCompressed)
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
            XCTAssertTrue(harness.decoderFactory.creationSnapshot.isEmpty)
            XCTAssertEqual(harness.decodeCapability.formatIDSnapshot, [kAudioFormatMPEG4AAC])
        }
    }
    func testPCMDecoderReceivesOriginalExtradataNotSystemMagicCookie() throws {
        let sourceExtradata = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let harness = makeCapabilityHarness()
        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                self.makeRenderConfiguration(
                    codec: .aac,
                    extradata: sourceExtradata,
                    fingerprint: self.fingerprint(1)
                ),
                generation: MediaGeneration(rawValue: 1)
            )
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
        }
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        original.emit(.failed("first:-1"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.emit(.failed("second:-2"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(harness.decoderFactory.creationSnapshot.map(\.extradata), [sourceExtradata])
        XCTAssertNotEqual(sourceExtradata, Data([0x11, 0x90]))
    }
    func testPCMValidatorChecksEveryDecodedOutputDescription() throws {
        let harness = makeCapabilityHarness()
        harness.decoderFactory.pushBody = { sample in
            [
                try self.makePCMBuffer(pts: sample.presentationTimeStamp),
                try self.makePCMBuffer(pts: CMTimeAdd(
                    sample.presentationTimeStamp,
                    CMTime(value: 1, timescale: 48_000)
                )),
            ]
        }
        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                self.makeRenderConfiguration(
                    codec: .aac,
                    extradata: Data([0x12, 0x10]),
                    fingerprint: self.fingerprint(1)
                ),
                generation: MediaGeneration(rawValue: 1)
            )
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
        }
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        original.emit(.failed("first:-1"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.emit(.failed("second:-2"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.pcmValidator.formatIDSnapshot, [
            kAudioFormatLinearPCM,
            kAudioFormatLinearPCM,
        ])
    }
    func testReconfigureWaitsForRemovalAndLatestConfigurationWinsStaleCompletions() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)

        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .ac3),
                codec: .ac3,
                generation: MediaGeneration(rawValue: 2),
                fingerprint: self.fingerprint(2)
            )
        }
        XCTAssertEqual(harness.renderers.snapshot.count, 1)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(first.snapshot.stopRequestCount, 0)
        XCTAssertEqual(harness.synchronizer.attachedSnapshot, [first.identity])

        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .mp2),
                codec: .mp2,
                generation: MediaGeneration(rawValue: 3),
                fingerprint: self.fingerprint(3)
            )
        }
        XCTAssertEqual(harness.renderers.snapshot.count, 1)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)

        harness.synchronizer.completeRemoval(didRemove: true)
        drain(harness.executor)
        harness.synchronizer.completeRemoval(didRemove: true)
        drain(harness.executor)

        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(harness.renderers.snapshot.count, 2)
        XCTAssertEqual(harness.synchronizer.attachedSnapshot, [first.identity, replacement.identity])
        replacement.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 3)
            )
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                codec: .mp2,
                generation: MediaGeneration(rawValue: 2)
            ))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 3,
                codec: .mp2,
                generation: MediaGeneration(rawValue: 3)
            ))
        }
        replacement.fireReady()
        drain(harness.executor)
        XCTAssertEqual(replacement.snapshot.enqueuedFormatIDs, [kAudioFormatMPEGLayer2])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReconfigureRemovalFailureEmitsOnceAndNeverAttachesSuccessor() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .ac3),
                codec: .ac3,
                generation: MediaGeneration(rawValue: 2),
                fingerprint: self.fingerprint(2)
            )
        }

        XCTAssertEqual(harness.renderers.snapshot.count, 1)
        harness.synchronizer.completeRemoval(didRemove: false)
        harness.synchronizer.completeRemoval(didRemove: false)
        drain(harness.executor)

        XCTAssertEqual(harness.failures.snapshot, [
            AudioFailureRecord(
                error: .audioRendererFailed(AudioRenderPipeline.removalFailedError),
                generation: MediaGeneration(rawValue: 2)
            ),
        ])
        XCTAssertEqual(harness.renderers.snapshot.count, 1)
        XCTAssertEqual(harness.synchronizer.attachedSnapshot, [first.identity])
    }
    func testStopRemovalStaysTrackedThroughConfigureAndFalseCompletionIsConsistent() throws {
        do {
            let harness = try makeHarness()
            performWithoutThrow(on: harness.executor) {
                harness.pipeline.stop()
                harness.pipeline.stop()
            }
            XCTAssertEqual(harness.synchronizer.removalCount, 1)
            harness.synchronizer.completeRemoval(didRemove: false)
            harness.synchronizer.completeRemoval(didRemove: false)
            drain(harness.executor)
            XCTAssertTrue(harness.failures.snapshot.isEmpty, "stop-only removal failure is silent")
            XCTAssertEqual(harness.renderers.snapshot.count, 1)
            XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        }

        do {
            let harness = try makeHarness()
            let first = try XCTUnwrap(harness.renderers.snapshot.first)
            performWithoutThrow(on: harness.executor) { harness.pipeline.stop() }
            try perform(on: harness.executor) {
                try harness.pipeline.configure(
                    format: try self.makeFormat(codec: .ac3),
                    codec: .ac3,
                    generation: MediaGeneration(rawValue: 2),
                    fingerprint: self.fingerprint(2)
                )
            }
            XCTAssertEqual(harness.synchronizer.removalCount, 1)
            XCTAssertEqual(harness.renderers.snapshot.count, 1)

            harness.synchronizer.completeRemoval(didRemove: true)
            harness.synchronizer.completeRemoval(didRemove: true)
            drain(harness.executor)

            let successor = try XCTUnwrap(harness.renderers.snapshot.last)
            XCTAssertEqual(harness.renderers.snapshot.count, 2)
            XCTAssertEqual(harness.synchronizer.attachedSnapshot, [first.identity, successor.identity])
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
        }

        do {
            let harness = try makeHarness()
            let first = try XCTUnwrap(harness.renderers.snapshot.first)
            performWithoutThrow(on: harness.executor) { harness.pipeline.stop() }
            try perform(on: harness.executor) {
                try harness.pipeline.configure(
                    format: try self.makeFormat(codec: .mp2),
                    codec: .mp2,
                    generation: MediaGeneration(rawValue: 2),
                    fingerprint: self.fingerprint(2)
                )
            }
            XCTAssertEqual(harness.synchronizer.removalCount, 1)
            XCTAssertEqual(harness.renderers.snapshot.count, 1)

            harness.synchronizer.completeRemoval(didRemove: false)
            harness.synchronizer.completeRemoval(didRemove: false)
            drain(harness.executor)

            XCTAssertEqual(harness.failures.snapshot, [
                AudioFailureRecord(
                    error: .audioRendererFailed(AudioRenderPipeline.removalFailedError),
                    generation: MediaGeneration(rawValue: 2)
                ),
            ])
            XCTAssertEqual(harness.renderers.snapshot.count, 1)
            XCTAssertEqual(harness.synchronizer.attachedSnapshot, [first.identity])
        }
    }
    func testFlushDuringFallbackRemovalNeverResurrectsFailedRendererAndCompletesPCM() throws {
        let harness = try makeHarness()
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        compressed.fireReady()
        drain(harness.executor)
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-pcm"
        )
        let retryBeforeTimelineReset = transition.retryRenderer.snapshot
        XCTAssertEqual(retryBeforeTimelineReset.requestCount, 1)
        XCTAssertEqual(retryBeforeTimelineReset.observationStartCount, 2,
            "The retry receiver was observed at installation and after its replay queue reset")

        performWithoutThrow(on: harness.executor) {
            harness.pipeline.flush(to: MediaGeneration(rawValue: 2))
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 2)
            )
        }
        XCTAssertEqual(
            transition.retryRenderer.snapshot.requestCount,
            1,
            "compressed renderer was not removed"
        )
        XCTAssertEqual(transition.retryRenderer.snapshot.observationStartCount,
                       retryBeforeTimelineReset.observationStartCount,
                       "A pending removal cannot install another receiver observation")
        XCTAssertEqual(harness.renderers.snapshot.count, 2)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10),
                generation: MediaGeneration(rawValue: 2)
            ))
        }
        XCTAssertEqual(compressed.snapshot.enqueuedPTS.count, 1)

        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)
        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(ready: true)
        pcm.fireReady()
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(harness.renderers.snapshot.count, 3)
        XCTAssertEqual(harness.decoderFactory.snapshot.first?.pushedIDSnapshot, [2])
        XCTAssertEqual(
            pcm.snapshot.enqueuedFormatIDs,
            [kAudioFormatLinearPCM],
            "fallback renderer did not become ready"
        )
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        XCTAssertEqual(
            compressed.snapshot.requestCount,
            0,
            "compressed renderer was not removed"
        )
        XCTAssertEqual(compressed.snapshot.observationStartCount, 1)
    }
    func testRouteSnapshotEqualityIncludesLatencyAndIOBufferDuration() {
        let baseline = AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 4,
            outputLatency: 0.200,
            ioBufferDuration: 0.020
        )

        XCTAssertNotEqual(baseline, AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 4,
            outputLatency: 0.250,
            ioBufferDuration: 0.020
        ))
        XCTAssertNotEqual(baseline, AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 4,
            outputLatency: 0.200,
            ioBufferDuration: 0.030
        ))
    }
    func testLegacyRouteSnapshotMarksCompletePortsUnknownWhileExplicitEmptyIsKnownNone() {
        let legacyAirPlay = AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .initial,
            revision: 0
        )
        let legacyHDMI = AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .initial,
            revision: 0
        )
        let knownNone = AudioOutputRouteSnapshot(
            ports: [],
            category: .none,
            reason: .initial,
            revision: 0
        )

        XCTAssertNil(legacyAirPlay.ports)
        XCTAssertEqual(legacyAirPlay.category, .airPlay)
        XCTAssertNil(legacyHDMI.ports)
        XCTAssertEqual(legacyHDMI.category, .hdmi)
        XCTAssertEqual(knownNone.ports, [])
        XCTAssertEqual(knownNone.category, .none)
    }
    func testOutputConfigurationChangeResamplesAndPublishesFreshRouteSnapshot() throws {
        let harness = try makeHarness(initialRouteCategory: .airPlay)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        let refreshed = AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 0.450,
            ioBufferDuration: 0.025
        )
        harness.routeMonitor.setNextResampleSnapshot(refreshed)

        renderer.emit(.outputConfigurationChanged)
        drain(harness.executor)

        XCTAssertEqual(harness.routeMonitor.resampleCountSnapshot, 1)
        XCTAssertEqual(harness.pipeline.currentRouteSnapshot, refreshed)
        XCTAssertEqual(harness.pipeline.diagnostics.routeRevision, refreshed.revision)
        XCTAssertEqual(harness.pipeline.anchorLeadTime.seconds, 0.575, accuracy: 0.001)
    }
    func testNoOutputRouteFailsExactlyAtDeadlineOnce() throws {
        let harness = try makeHarness(initialRouteCategory: .none)

        harness.recoveryScheduler.advance(by: .milliseconds(2_999))
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        harness.recoveryScheduler.advance(by: .milliseconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot, [
            AudioFailureRecord(
                error: .audioRendererFailed("audio.output-route.unavailable"),
                generation: MediaGeneration(rawValue: 1)
            ),
        ])

        harness.recoveryScheduler.advance(by: .seconds(30))
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.count, 1)
    }
    func testUsableRouteCancelsNoOutputRouteDeadline() throws {
        let harness = try makeHarness(initialRouteCategory: .none)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .newDeviceAvailable,
            revision: 1
        ))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(3))
        drain(harness.executor)

        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testConfigureInvalidatesOldNoOutputRouteTicketIdentity() throws {
        let harness = try makeHarness(initialRouteCategory: .none)

        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: MediaGeneration(rawValue: 2),
                fingerprint: self.fingerprint(2)
            )
        }
        harness.recoveryScheduler.advance(by: .seconds(3))
        drain(harness.executor)

        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testStopAndRendererReplacementInvalidateNoOutputRouteTickets() throws {
        do {
            let harness = try makeHarness(initialRouteCategory: .none)
            try perform(on: harness.executor) { harness.pipeline.stop() }
            harness.recoveryScheduler.advance(by: .seconds(3))
            drain(harness.executor)
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
        }

        do {
            let harness = try makeHarness(initialRouteCategory: .none)
            let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
            renderer.configureReadiness(ready: true)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: 1,
                    pts: .zero,
                    duration: CMTime(value: 10, timescale: 1)
                ))
            }
            renderer.emit(.automaticFlush(.zero))
            drain(harness.executor)
            harness.recoveryScheduler.advance(by: .seconds(1))
            drain(harness.executor)
            XCTAssertEqual(harness.synchronizer.removalCount, 1)
            harness.recoveryScheduler.advance(by: .seconds(2))
            drain(harness.executor)
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
        }
    }
    func testCompressedRetryCreatesFreshNoRouteDeadlineForReplacementIdentity() throws {
        let harness = try makeHarness(initialRouteCategory: .none)
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 1)
            ))
        }

        original.emit(.failed("retry:first"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertNotEqual(replacement.identity, original.identity)
        replacement.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        replacement.fireReady()
        drain(harness.executor)
        replacement.fireReady()
        drain(harness.executor)

        harness.recoveryScheduler.advance(by: .milliseconds(2_999))
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        harness.recoveryScheduler.advance(by: .milliseconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .audioRendererFailed("audio.output-route.unavailable"),
        ])
        harness.recoveryScheduler.advance(by: .seconds(30))
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.count, 1)
    }
    func testUsableRouteCancelsCompressedReplacementNoRouteDeadline() throws {
        let harness = try makeHarness(initialRouteCategory: .none)
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 1)
            ))
        }
        original.emit(.failed("retry:first"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        replacement.fireReady()
        drain(harness.executor)
        replacement.fireReady()
        drain(harness.executor)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .newDeviceAvailable,
            revision: 1
        ))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(3))
        drain(harness.executor)

        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testPCMFallbackCreatesFreshNoRouteDeadlineForReplacementIdentity() throws {
        let harness = try makeHarness(initialRouteCategory: .none)
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: original,
            in: harness,
            reason: "fallback"
        )
        harness.synchronizer.completeRemoval(
            index: transition.removalIndex,
            didRemove: true
        )
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(replacement.mediaKind, .linearPCM)
        XCTAssertNotEqual(replacement.identity, original.identity)

        harness.recoveryScheduler.advance(by: .milliseconds(2_999))
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        harness.recoveryScheduler.advance(by: .milliseconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .audioRendererFailed("audio.output-route.unavailable"),
        ])
        harness.recoveryScheduler.advance(by: .seconds(30))
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.count, 1)
    }
    func testUsableRouteCancelsPCMReplacementNoRouteDeadline() throws {
        let harness = try makeHarness(initialRouteCategory: .none)
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: original,
            in: harness,
            reason: "fallback"
        )
        harness.synchronizer.completeRemoval(
            index: transition.removalIndex,
            didRemove: true
        )
        drain(harness.executor)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .newDeviceAvailable,
            revision: 1
        ))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(3))
        drain(harness.executor)

        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testAudioSessionResetRebuildsCompressedRendererWithoutChangingGeneration() throws {
        let harness = try makeHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            harness.pipeline.recoverFromAudioSessionReset()
        }

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertNotEqual(replacement.identity, original.identity)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testAudioSessionResetDestroysAndRecreatesPCMDecoderAndRenderer() throws {
        let harness = try makeHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let fallback = try beginFallbackAfterCompressedRetry(
            initialRenderer: original,
            in: harness,
            reason: "reset"
        )
        harness.synchronizer.completeRemoval(index: fallback.removalIndex, didRemove: true)
        drain(harness.executor)
        let pcmRenderer = try XCTUnwrap(harness.renderers.snapshot.last)
        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.last)

        try perform(on: harness.executor) {
            harness.pipeline.recoverFromAudioSessionReset()
        }
        XCTAssertEqual(harness.synchronizer.removalCount, fallback.removalIndex + 2)
        harness.synchronizer.completeRemoval(
            index: fallback.removalIndex + 1,
            didRemove: true
        )
        drain(harness.executor)

        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(replacement.mediaKind, .linearPCM)
        XCTAssertNotEqual(replacement.identity, pcmRenderer.identity)
        XCTAssertEqual(decoder.destroyCountSnapshot, 1)
        XCTAssertEqual(harness.decoderFactory.snapshot.count, 2)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testAudioSessionResetDuringFallbackRemovalPreservesPCMTarget() throws {
        let harness = try makeHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let fallback = try beginFallbackAfterCompressedRetry(
            initialRenderer: original,
            in: harness,
            reason: "reset"
        )

        try perform(on: harness.executor) {
            harness.pipeline.recoverFromAudioSessionReset()
        }
        harness.synchronizer.completeRemoval(index: fallback.removalIndex, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.renderers.snapshot.last?.mediaKind, .linearPCM)
        XCTAssertEqual(harness.decoderFactory.snapshot.count, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testUsableRouteTimingOrCategoryChangesPublishAnchorTimingChange() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio-route-timing")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let routeMonitor = FakeAudioRouteMonitor(initialCategory: .airPlay)
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { _, _ in },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
            routeMonitor: routeMonitor,
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            recoveryScheduler: ManualAudioRecoveryScheduler().schedule,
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
        }

        routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1,
            outputLatency: 0.400,
            ioBufferDuration: 0.020
        ))
        drain(executor)
        routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .routeConfigurationChange,
            revision: 2,
            outputLatency: 0.400,
            ioBufferDuration: 0.020
        ))
        drain(executor)
        let renderer = try XCTUnwrap(renderers.snapshot.first)
        routeMonitor.setNextResampleSnapshot(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .routeConfigurationChange,
            revision: 3,
            outputLatency: 0.400,
            ioBufferDuration: 0.020
        ))
        renderer.emit(.outputConfigurationChanged)
        renderer.emit(.automaticFlush(.zero))
        drain(executor)
        routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .none,
            reason: .oldDeviceUnavailable,
            revision: 4
        ))
        drain(executor)

        XCTAssertEqual(readiness.snapshot, [
            AudioReadinessRecord(
                change: .anchorTimingChanged(routeRevision: 1),
                generation: MediaGeneration(rawValue: 1)
            ),
            AudioReadinessRecord(
                change: .anchorTimingChanged(routeRevision: 2),
                generation: MediaGeneration(rawValue: 1)
            ),
            AudioReadinessRecord(
                change: .outputRouteUnavailable,
                generation: MediaGeneration(rawValue: 1)
            ),
        ])
    }
    func testPipelineRejectsRouteSnapshotRevisionRollback() throws {
        let harness = try makeHarness(initialRouteCategory: .airPlay)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        let change = AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1
        )
        harness.routeMonitor.emit(change)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.settleDelay)
        drain(harness.executor)
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .initial,
            revision: 0
        ))
        harness.routeMonitor.emit(change)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            1,
            "revision rollback must not make a previously consumed snapshot appear new"
        )
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
    }
    func testCompressedRouteNeverConsultsSupportWhilePCMRouteStillValidatesOutput() throws {
        let harness = try makeHarness()
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        harness.support.compressedSupported = false
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .newDeviceAvailable,
            revision: 1
        ))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)

        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-pcm"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)

        harness.support.pcmSupported = false
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .newDeviceAvailable,
            revision: 2
        ))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .audioRendererFailed(AudioRenderPipeline.unsupportedPCMError),
        ])
        XCTAssertEqual(harness.renderers.snapshot.count, 3)
    }
    func testOldCallbacksAfterConfigureFlushStopAndRemovalAreHarmless() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        first.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let staleReadyHandler = try XCTUnwrap(first.captureReadyHandler())
        first.emit(.failed("first"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)

        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .ac3),
                codec: .ac3,
                generation: MediaGeneration(rawValue: 2),
                fingerprint: self.fingerprint(2)
            )
        }
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        staleReadyHandler()
        first.fireReady()
        first.emit(.automaticFlush(.zero))
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        performWithoutThrow(on: harness.executor) {
            harness.pipeline.flush(to: MediaGeneration(rawValue: 3))
            harness.pipeline.stop()
            harness.pipeline.stop()
        }
        first.fireReady()
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .newDeviceAvailable,
            revision: 1
        ))
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testBluetoothRouteUpdatesDiagnosticOutputCategoryAndAnchorLeadTime() throws {
        let harness = try makeHarness(initialRouteCategory: .hdmi)
        XCTAssertEqual(harness.pipeline.diagnostics.outputCategory, .hdmi)
        XCTAssertEqual(harness.pipeline.anchorLeadTime.seconds, 0.100, accuracy: 0.001)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .bluetooth,
            reason: .newDeviceAvailable,
            revision: 1,
            outputLatency: 0.200,
            ioBufferDuration: 0.020
        ))
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.diagnostics.outputCategory, .bluetooth)
        XCTAssertEqual(harness.pipeline.diagnostics.routeRevision, 1)
        XCTAssertEqual(harness.pipeline.anchorLeadTime.seconds, 0.320, accuracy: 0.001)
    }
    func testAirPlayRouteWithAC3FallsBackToPCMWithUnsupportedRouteReason() throws {
        let harness = try makeHarness(codec: .ac3, initialRouteCategory: .hdmi)
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: true)

        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertEqual(harness.pipeline.diagnostics.pcmFallbackCount, 0)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 2
        ))
        drain(harness.executor)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(harness.pipeline.diagnostics.pcmFallbackCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.lastFallbackReason, .unsupportedRoute)
    }
    func testRunningAirPlayAC3FallbackClosesSharedTimelineUntilPCMPrerolls() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.airplay-ac3")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let routeMonitor = FakeAudioRouteMonitor(initialCategory: .hdmi)
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let support = FakeAudioFormatSupportChecker()
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { _, _ in },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { sample in
                [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
            },
            routeMonitor: routeMonitor,
            decodeCapabilityChecker: support,
            pcmOutputValidator: support,
            clockMode: .externallyManaged,
            readinessSink: { change, generation in
                readiness.append(change, generation: generation)
            }
        )
        try perform(on: executor) {
            try pipeline.configure(
                format: try self.makeFormat(codec: .ac3),
                codec: .ac3,
                generation: MediaGeneration(rawValue: 1),
                fingerprint: self.fingerprint(1)
            )
            pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
        }
        let compressed = try XCTUnwrap(renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: true)
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(id: 1, codec: .ac3))
            pipeline.setSharedTimelineOpened(true)
        }
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available])

        routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 2
        ))
        drain(executor)

        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted]
        )

        synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(executor)
        let pcm = try XCTUnwrap(renderers.snapshot.last)
        XCTAssertEqual(pcm.mediaKind, .linearPCM)
        XCTAssertFalse(pipeline.isReadyForPlayback)

        pcm.configureReadiness(ready: true, sufficient: true)
        pcm.fireReady()
        drain(executor)

        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [
                .available,
                .rendererReplacementStarted,
                .available,
            ]
        )
    }
    func testInitialAirPlayRouteWithAC3FallsBackToPCMWithUnsupportedRouteReason() throws {
        let harness = try makeHarness(codec: .ac3, initialRouteCategory: .airPlay)
        drain(harness.executor)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(harness.pipeline.diagnostics.pcmFallbackCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.lastFallbackReason, .unsupportedRoute)
    }
}
