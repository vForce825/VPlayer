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

final class AudioRenderPipelineRecoveryAndFallbackTests: XCTestCase, AudioRenderPipelineTestSupport, @unchecked Sendable {
    func testNativeAudioRendererRepeatedFailuresKeepFirstDiagnosticAcrossObservationRestart() throws {
        let renderer = SystemAudioRenderer(identity: .init(rawValue: 1), mediaKind: .compressed)
        let firstError = NSError(domain: "AudioRenderer.First", code: -84,
            userInfo: [NSLocalizedDescriptionKey: "渲染器首次原始异常"])
        let subsequentError = NSError(domain: "AudioRenderer.Later", code: -85,
            userInfo: [NSLocalizedDescriptionKey: "渲染器后续异常"])
        let firstEvent = renderer.recordedFailureEvent(firstError)
        renderer.startObserving { _ in }
        renderer.stopObserving()
        renderer.startObserving { _ in }
        defer { renderer.stopObserving() }
        let repeatedEvent = renderer.recordedFailureEvent(subsequentError)

        guard case .failedWithDiagnostic(let firstReason, let firstDiagnostic) = firstEvent,
              case .failedWithDiagnostic(let repeatedReason, let repeatedDiagnostic) = repeatedEvent else {
            return XCTFail("原生 renderer 首错必须携带有界诊断")
        }
        XCTAssertEqual(firstReason, "AudioRenderer.First:-84")
        XCTAssertEqual(repeatedReason, firstReason)
        XCTAssertEqual(repeatedDiagnostic, firstDiagnostic)
        XCTAssertTrue(repeatedDiagnostic.summary.contains("渲染器首次原始异常"))
        XCTAssertFalse(repeatedDiagnostic.summary.contains("AudioRenderer.Later"))
        XCTAssertFalse(repeatedDiagnostic.summary.contains("渲染器后续异常"))
    }
    func testAudioRendererPipelinePreservesKnownFormatFailure() throws {
        let harness = try makeHarness()
        harness.decoderFactory.pushBody = { _ in
            throw PlaybackCoreError.audioFormatDescription(-77)
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed, in: harness, reason: "renderer:-1"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.failures.snapshot.map(\.error), [.audioFormatDescription(-77)])
    }
    func testAudioRendererPipelinePreservesUnknownErrorDetails() throws {
        let harness = try makeHarness()
        harness.decoderFactory.pushBody = { _ in
            throw NSError(domain: "AudioRenderer.Test", code: -75,
                userInfo: [NSLocalizedDescriptionKey: "音频回调原始异常"])
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed, in: harness, reason: "renderer:-1"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let error = try XCTUnwrap(harness.failures.snapshot.first?.error)
        let failure = PlaybackController.failure(for: error)
        XCTAssertTrue(failure.userMessage.contains("NSError"))
        XCTAssertTrue(failure.userMessage.contains("AudioRenderer.Test"))
        XCTAssertTrue(failure.userMessage.contains("-75"))
        XCTAssertTrue(failure.userMessage.contains("音频回调原始异常"))
        XCTAssertEqual(harness.failures.snapshot.count, 1)
    }
    func testNativeAudioRendererFailureKeepsDiagnosticsAndRecoveryPolicy() throws {
        let harness = try makeHarness()
        let nativeError = NSError(domain: "AudioRenderer.Test", code: -83,
            userInfo: [NSLocalizedDescriptionKey: "系统音频渲染器原始异常"])
        let nativeEvent = SystemAudioRenderer.failureEvent(nativeError)
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        compressed.emit(nativeEvent)
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(retry.mediaKind, .compressed)
        retry.emit(nativeEvent)
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(pcm.mediaKind, .linearPCM)
        pcm.emit(nativeEvent)
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        harness.synchronizer.completeRemoval(index: 2, didRemove: true)
        drain(harness.executor)
        let pcmRetry = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(pcmRetry.mediaKind, .linearPCM)
        pcmRetry.emit(nativeEvent)
        drain(harness.executor)

        let error = try XCTUnwrap(harness.failures.snapshot.first?.error)
        let failure = PlaybackController.failure(for: error)
        XCTAssertTrue(failure.userMessage.contains("NSError"))
        XCTAssertTrue(failure.userMessage.contains("AudioRenderer.Test"))
        XCTAssertTrue(failure.userMessage.contains("系统音频渲染器原始异常"))
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.pcmFallbackCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.lastCompressedRendererFailure?.domain, "AudioRenderer.Test")
        XCTAssertEqual(harness.pipeline.diagnostics.lastCompressedRendererFailure?.code, -83)
        XCTAssertEqual(harness.failures.snapshot.count, 1)
    }
    func testAutomaticFlushOriginTrackerRetainsOnlyCurrentTicket() {
        var tracker = AudioAutomaticFlushProgressOriginTracker()
        let first = AudioRendererProgressTicket(rawValue: 1)
        let second = AudioRendererProgressTicket(rawValue: 2)

        tracker.markCurrent(first)
        tracker.markCurrent(second)
        XCTAssertEqual(tracker.retainedTicketCount, 1)
        XCTAssertFalse(tracker.consumeIfCurrent(first))
        XCTAssertEqual(tracker.retainedTicketCount, 1)
        XCTAssertTrue(tracker.consumeIfCurrent(second))
        XCTAssertEqual(tracker.retainedTicketCount, 0)
    }
    func testAutomaticFlushReplayDoesNotResetUniqueMediaProgressAge() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        harness.diagnosticsClock.set(10)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1)
            ))
        }

        harness.diagnosticsClock.set(20)
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)

        XCTAssertEqual(
            try XCTUnwrap(harness.pipeline.diagnostics.lastRendererProgressAgeSeconds),
            10,
            accuracy: 0.001
        )

        harness.diagnosticsClock.set(25)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1)
            ))
        }
        XCTAssertEqual(harness.pipeline.diagnostics.lastAcceptedPTSSeconds, 2)
        XCTAssertEqual(harness.pipeline.diagnostics.lastRendererProgressAgeSeconds, 0)
    }
    func testPCMRecoveryReplayDoesNotResetUniqueMediaProgressAge() throws {
        let harness = try makeHarness()
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true)
        harness.diagnosticsClock.set(10)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 1, timescale: 1)
            ))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "unique-progress"
        )
        harness.synchronizer.completeRemoval(
            index: transition.removalIndex,
            didRemove: true
        )
        drain(harness.executor)
        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(ready: true)
        pcm.fireReady()
        drain(harness.executor)

        harness.diagnosticsClock.set(20)
        pcm.emit(.automaticFlush(.zero))
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(
            try XCTUnwrap(harness.pipeline.diagnostics.lastRendererProgressAgeSeconds),
            10,
            accuracy: 0.001
        )

        harness.diagnosticsClock.set(25)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1)
            ))
        }
        XCTAssertEqual(harness.pipeline.diagnostics.lastAcceptedPTSSeconds, 2)
        XCTAssertEqual(harness.pipeline.diagnostics.lastRendererProgressAgeSeconds, 0)
    }
    func testReplacementWindowPublishesPendingWorkBeforeRendererReattaches() throws {
        let harness = try makeHarness()
        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .ac3),
                codec: .ac3,
                generation: MediaGeneration(rawValue: 2),
                fingerprint: self.fingerprint(2)
            )
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 2),
                generation: MediaGeneration(rawValue: 2)
            )
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                codec: .ac3,
                pts: CMTime(value: 2, timescale: 1),
                generation: MediaGeneration(rawValue: 2),
                continuityIslandID: AudioContinuityIslandID(rawValue: 2)
            ))
        }

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.pendingSampleCount, 1)
        XCTAssertFalse(harness.pipeline.diagnostics.rendererRequestArmed)
    }
    func testPumpDiagnosticsExposePendingBackpressureRearmAndMonotonicProgress() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)
        harness.diagnosticsClock.set(10)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 7, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }

        var diagnostics = harness.pipeline.diagnostics
        XCTAssertEqual(diagnostics.pendingSampleCount, 1)
        XCTAssertTrue(diagnostics.rendererRequestArmed)
        XCTAssertEqual(diagnostics.rendererBackpressureCount, 1)
        XCTAssertEqual(diagnostics.rendererRequestRearmCount, 0)
        XCTAssertNil(diagnostics.lastAcceptedPTSSeconds)
        XCTAssertNil(diagnostics.lastRendererProgressAgeSeconds)

        harness.diagnosticsClock.set(12)
        renderer.configureReadiness(ready: true)
        renderer.fireReady()
        drain(harness.executor)

        diagnostics = harness.pipeline.diagnostics
        XCTAssertEqual(diagnostics.pendingSampleCount, 0)
        XCTAssertFalse(diagnostics.rendererRequestArmed)
        XCTAssertEqual(diagnostics.lastAcceptedPTSSeconds, 7)
        XCTAssertEqual(diagnostics.lastRendererProgressAgeSeconds, 0)

        harness.diagnosticsClock.set(15.25)
        XCTAssertEqual(
            try XCTUnwrap(harness.pipeline.diagnostics.lastRendererProgressAgeSeconds),
            3.25,
            accuracy: 0.001
        )

        renderer.configureEnqueueResults([.backpressured, .accepted])
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 8, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }

        diagnostics = harness.pipeline.diagnostics
        XCTAssertEqual(diagnostics.pendingSampleCount, 1)
        XCTAssertTrue(diagnostics.rendererRequestArmed)
        XCTAssertEqual(diagnostics.rendererBackpressureCount, 2)
        XCTAssertEqual(diagnostics.rendererRequestRearmCount, 1)

        harness.diagnosticsClock.set(20)
        renderer.fireReady()
        drain(harness.executor)
        diagnostics = harness.pipeline.diagnostics
        XCTAssertEqual(diagnostics.pendingSampleCount, 0)
        XCTAssertFalse(diagnostics.rendererRequestArmed)
        XCTAssertEqual(diagnostics.lastAcceptedPTSSeconds, 8)
        XCTAssertEqual(diagnostics.lastRendererProgressAgeSeconds, 0)
    }
    func testDiagnosticsCountAcceptedRecoveryTriggersTransactionsAndSuppression() throws {
        let harness = try makeHarness(initialRouteCategory: .airPlay)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)

        renderer.emit(.outputConfigurationChanged)
        drain(harness.executor)
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1
        ))
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.diagnostics.outputConfigurationTriggerCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.routeChangeTriggerCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.recoveryTransactionCount, 0)

        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.diagnostics.recoveryTransactionCount, 1)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 2
        ))
        renderer.emit(.outputConfigurationChanged)
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.diagnostics.routeChangeTriggerCount, 2)
        XCTAssertEqual(harness.pipeline.diagnostics.outputConfigurationTriggerCount, 2)
        XCTAssertEqual(harness.pipeline.diagnostics.suppressedCorrelatedTriggerCount, 2)

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushTriggerCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.recoveryTransactionCount, 1)
        XCTAssertEqual(harness.pipeline.recoveryCount, 1)
    }
    func testDiagnosticsCountCompressedRetryAndRepeatedFailureFallback() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }

        first.emit(.failed("diagnostics:first"))
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.pcmFallbackCount, 0)
        XCTAssertNil(harness.pipeline.diagnostics.lastFallbackReason)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        retry.emit(.failed("diagnostics:second"))
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.pcmFallbackCount, 1)
        XCTAssertEqual(
            harness.pipeline.diagnostics.lastFallbackReason,
            .repeatedCompressedRendererFailure
        )
    }
    func testDiagnosticsMeasureStartupWaitAndTrackCurrentRendererState() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: false)
        harness.diagnosticsClock.set(10)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }

        harness.diagnosticsClock.set(14.25)
        XCTAssertEqual(harness.pipeline.diagnostics.startupWaitingSeconds, 4.25, accuracy: 0.001)
        XCTAssertTrue(harness.pipeline.diagnostics.rendererReady)
        XCTAssertFalse(harness.pipeline.diagnostics.rendererSufficient)

        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 2))
        }
        harness.diagnosticsClock.set(30)
        XCTAssertEqual(harness.pipeline.diagnostics.startupWaitingSeconds, 4.25, accuracy: 0.001)
        XCTAssertTrue(harness.pipeline.diagnostics.rendererReady)
        XCTAssertTrue(harness.pipeline.diagnostics.rendererSufficient)

        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: MediaGeneration(rawValue: 2),
                fingerprint: self.fingerprint(2)
            )
        }
        XCTAssertEqual(harness.pipeline.diagnostics.startupWaitingSeconds, 0)
        XCTAssertFalse(harness.pipeline.diagnostics.rendererReady)
        XCTAssertFalse(harness.pipeline.diagnostics.rendererSufficient)
    }
    func testDiagnosticsPreserveSanitizedCompressedFailureAndBoundedContextThroughFallback() throws {
        let fingerprint = MediaFormatFingerprint(bytes: Data([0xD1, 0xA6]))
        let harness = try makeHarness(
            codec: .eac3,
            initialRouteCategory: .airPlay,
            fingerprint: fingerprint
        )
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        first.configureReadiness(ready: true, sufficient: false)
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .routeConfigurationChange,
            revision: 42
        ))
        drain(harness.executor)
        for index in 0..<2 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    codec: .eac3,
                    pts: CMTime(value: Int64(index), timescale: 4),
                    duration: CMTime(value: 1, timescale: 4)
                ))
            }
        }

        var diagnostics = harness.pipeline.diagnostics
        XCTAssertEqual(diagnostics.activeCodec, .eac3)
        XCTAssertEqual(
            diagnostics.formatFingerprint?.value,
            "eea9bca7f67751f7ba2ceb32cb8527428fe406ce2d0f14485c9401c2da3e0388"
        )
        XCTAssertEqual(diagnostics.outputCategory, .hdmi)
        XCTAssertEqual(diagnostics.routeRevision, 42)
        XCTAssertEqual(diagnostics.mediaGeneration, MediaGeneration(rawValue: 1))
        XCTAssertEqual(diagnostics.acceptedCompressedMediaDurationSeconds, 0.5, accuracy: 0.001)
        XCTAssertNil(diagnostics.lastCompressedRendererFailure)

        first.emit(.failed("AVFoundationErrorDomain:-11819"))
        drain(harness.executor)
        diagnostics = harness.pipeline.diagnostics
        XCTAssertEqual(diagnostics.lastCompressedRendererFailure?.domain, "AVFoundationErrorDomain")
        XCTAssertEqual(diagnostics.lastCompressedRendererFailure?.code, -11819)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        retry.emit(.failed("NSOSStatusErrorDomain:-12911"))
        drain(harness.executor)

        diagnostics = harness.pipeline.diagnostics
        XCTAssertEqual(diagnostics.lastCompressedRendererFailure?.domain, "NSOSStatusErrorDomain")
        XCTAssertEqual(diagnostics.lastCompressedRendererFailure?.code, -12911)
        XCTAssertEqual(diagnostics.activeCodec, .eac3)
        XCTAssertEqual(diagnostics.outputCategory, .hdmi)
        XCTAssertEqual(diagnostics.routeRevision, 42)
        XCTAssertEqual(diagnostics.mediaGeneration, MediaGeneration(rawValue: 1))
        XCTAssertEqual(diagnostics.acceptedCompressedMediaDurationSeconds, 0.5, accuracy: 0.001)
        XCTAssertEqual(diagnostics.pcmFallbackCount, 1)
        XCTAssertEqual(diagnostics.lastFallbackReason, .repeatedCompressedRendererFailure)
    }
    func testFirstCompressedFailureRecreatesCompressedRendererAndReplaysWithoutPCMProbe() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        first.configureReadiness(ready: true)
        for id in 1...3 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    pts: CMTime(value: Int64(id), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1)
                ))
            }
        }
        first.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 4,
                pts: CMTime(value: 4, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }
        let stopsBeforeFailure = first.snapshot.stopRequestCount

        first.emit(.failed("compressed:first"))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(first.snapshot.stopRequestCount, stopsBeforeFailure + 1)
        XCTAssertEqual(first.snapshot.observationStopCount, 1)

        harness.synchronizer.setCurrentTime(CMTime(value: 2, timescale: 1))
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true)
        replacement.fireReady()
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertEqual(replacement.snapshot.enqueuedPTS, [
            CMTime(value: 2, timescale: 1),
            CMTime(value: 3, timescale: 1),
            CMTime(value: 4, timescale: 1),
        ])
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testSecondCompressedFailureForSameAttemptFallsBackToPCMExactlyOnce() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        first.emit(.failed("compressed:first"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        retry.emit(.failed("compressed:second"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)

        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed, .compressed, .linearPCM,
        ])
        XCTAssertEqual(harness.decoderFactory.snapshot.count, 1)
        XCTAssertEqual(harness.support.formatIDSnapshot, [kAudioFormatLinearPCM])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testNewGenerationStartsFreshCompressedRetryAttempt() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        first.emit(.failed("generation:old"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        performWithoutThrow(on: harness.executor) {
            harness.pipeline.flush(to: MediaGeneration(rawValue: 2))
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 2)
            )
        }
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                generation: MediaGeneration(rawValue: 2)
            ))
        }
        retry.emit(.failed("generation:new"))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed, .compressed, .compressed,
        ])
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testNewFingerprintStartsFreshCompressedRetryAttemptForSameGeneration() throws {
        let harness = try makeHarness(fingerprint: fingerprint(1))
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        first.emit(.failed("fingerprint:old"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        try perform(on: harness.executor) {
            try harness.pipeline.configure(
                format: try self.makeFormat(codec: .aac),
                codec: .aac,
                generation: MediaGeneration(rawValue: 1),
                fingerprint: self.fingerprint(2)
            )
        }
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        let reconfigured = try XCTUnwrap(harness.renderers.snapshot.last)
        try perform(on: harness.executor) {
            harness.pipeline.activateContinuityIsland(
                AudioContinuityIslandID(rawValue: 1),
                generation: MediaGeneration(rawValue: 1)
            )
            try harness.pipeline.enqueue(try self.makeSample(id: 2))
        }

        reconfigured.emit(.failed("fingerprint:new"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 3)
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
        harness.synchronizer.completeRemoval(index: 2, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed, .compressed, .compressed, .compressed,
        ])
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testNewRouteRevisionStartsFreshCompressedRetryAttemptAndInvalidatesPendingRecovery() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        first.emit(.failed("route:old"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1
        ))
        drain(harness.executor)
        retry.emit(.failed("route:new"))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed, .compressed, .compressed,
        ])
        XCTAssertEqual(
            replacement.snapshot.operations.filter { $0 == "flush" }.count,
            1,
            "the replacement owns one replay independent of the invalidated route collection"
        )
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testStaleFailureCallbackFromRemovedCompressedRendererCannotConsumeRetryBudget() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let staleHandler = try XCTUnwrap(first.captureEventHandler())
        first.emit(.failed("current"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        staleHandler(.failed("stale"))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)

        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        retry.emit(.failed("current:second"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)

        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed, .compressed, .linearPCM,
        ])
        XCTAssertEqual(harness.decoderFactory.snapshot.count, 1)
        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testRunningCompressedRetryInvalidatesReadinessUntilReplacementPrerollsUnderExternalClock() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.retry-running")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { _, _ in },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            clockMode: .externallyManaged,
            readinessSink: { change, generation in
                readiness.append(change, generation: generation)
            }
        )
        synchronizer.setRate(1, time: CMTime(value: 7, timescale: 1))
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
            pipeline.setSharedTimelineOpened(true)
        }
        let first = try XCTUnwrap(renderers.snapshot.first)
        first.configureReadiness(ready: true, sufficient: true)
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 7, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available])
        let rateSnapshot = synchronizer.rateSnapshot

        first.emit(.failed("running"))
        drain(executor)
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted]
        )
        XCTAssertEqual(synchronizer.rateSnapshot.map(\.0), rateSnapshot.map(\.0))

        synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(executor)
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted]
        )
        XCTAssertEqual(synchronizer.rateSnapshot.map(\.0), rateSnapshot.map(\.0))
        XCTAssertEqual(renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])

        let replacement = try XCTUnwrap(renderers.snapshot.last)
        replacement.configureReadiness(ready: true, sufficient: true)
        replacement.fireReady()
        drain(executor)

        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted, .available]
        )
    }
    func testRunningCompressedRetryPausesStandaloneClockAndReanchorsReplacement() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        first.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: CMTime(value: 7, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
            harness.pipeline.setSharedTimelineOpened(true)
        }
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)

        let runningTime = CMTime(value: 7, timescale: 1)
        harness.synchronizer.setRate(1, time: runningTime)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.count, 1)
        XCTAssertEqual(harness.synchronizer.rate, 1)

        first.emit(.failed("running:standalone"))
        drain(harness.executor)

        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.count, 2)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.last?.0, 0)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.last?.1, runningTime)
        XCTAssertEqual(harness.synchronizer.rate, 0)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.count, 2)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])

        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true, sufficient: true)
        replacement.fireReady()
        drain(harness.executor)

        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.count, 3)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.last?.0, 1)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.last?.1, runningTime)
        XCTAssertEqual(harness.synchronizer.rate, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testStartupCompressedRetryRequiresReplacementToEarnFreshPreroll() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        first.configureReadiness(ready: true, sufficient: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        first.emit(.failed("startup"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true, sufficient: false)
        replacement.fireReady()
        drain(harness.executor)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)

        replacement.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10)
            ))
        }
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
    }
    func testCompressedRetryRemovalFailureIsTerminalButReplacementConstructionCanUsePCM() throws {
        do {
            let harness = try makeHarness()
            let first = try XCTUnwrap(harness.renderers.snapshot.first)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1))
            }
            first.emit(.failed("remove"))
            drain(harness.executor)
            harness.synchronizer.completeRemoval(index: 0, didRemove: false)
            drain(harness.executor)
            XCTAssertEqual(harness.failures.snapshot.map(\.error), [
                .audioRendererFailed(AudioRenderPipeline.removalFailedError),
            ])
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
            XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
        }

        do {
            let harness = try makeHarness()
            let first = try XCTUnwrap(harness.renderers.snapshot.first)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1))
            }
            harness.renderers.configureNextCreateError(
                .audioRendererFailed("retry.create"),
                for: .compressed
            )
            first.emit(.failed("create"))
            drain(harness.executor)
            harness.synchronizer.completeRemoval(index: 0, didRemove: true)
            drain(harness.executor)
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
                .compressed, .linearPCM,
            ])
            XCTAssertEqual(harness.decoderFactory.snapshot.count, 1)
        }

        do {
            let harness = try makeHarness()
            let first = try XCTUnwrap(harness.renderers.snapshot.first)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1))
            }
            harness.synchronizer.configureNextAttachError(
                .audioRendererFailed("retry.attach")
            )
            first.emit(.failed("attach"))
            drain(harness.executor)
            harness.synchronizer.completeRemoval(index: 0, didRemove: true)
            drain(harness.executor)
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
                .compressed, .compressed, .linearPCM,
            ])
            XCTAssertEqual(harness.decoderFactory.snapshot.count, 1)
        }
    }
    func testRepeatedPCMRendererFailureIsTerminalAndNeverSwitchesBackToCompressed() throws {
        let harness = try makeHarness()
        let first = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        first.emit(.failed("compressed:first"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let retry = try XCTUnwrap(harness.renderers.snapshot.last)
        retry.emit(.failed("compressed:second"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)

        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        let repeatedPCMHandler = try XCTUnwrap(pcm.captureEventHandler())
        pcm.emit(.failed("pcm:terminal"))
        drain(harness.executor)
        repeatedPCMHandler(.failed("pcm:repeated"))
        drain(harness.executor)

        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        XCTAssertEqual(harness.synchronizer.removalCount, 3)
        harness.synchronizer.completeRemoval(index: 2, didRemove: true)
        drain(harness.executor)
        let pcmRetry = try XCTUnwrap(harness.renderers.snapshot.last)
        pcmRetry.emit(.failed("pcm:terminal"))
        drain(harness.executor)
        repeatedPCMHandler(.failed("pcm:stale"))
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .unexpected(stage: "audio.renderer.recovery", diagnostic:
                ErrorDiagnosticSnapshot(typeName: "音频输出", message: "pcm:terminal")),
        ])
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed, .compressed, .linearPCM, .linearPCM,
        ])
        XCTAssertEqual(harness.synchronizer.removalCount, 3)
    }
    func testAsyncFailureWaitsForSuccessfulRemovalThenReplaysPCMAndAnchorsExactlyOnce() throws {
        let harness = try makeHarness()
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true)
        let sample = try makeSample(
            id: 44,
            pts: CMTime(value: 1001, timescale: 30000),
            duration: CMTime(value: 1024, timescale: 48000)
        )
        try perform(on: harness.executor) { try harness.pipeline.enqueue(sample) }
        compressed.fireReady()
        drain(harness.executor)

        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "AVFoundationErrorDomain:-11800"
        )
        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertEqual(harness.renderers.snapshot.count, 2, "PCM replacement must wait for removal")
        XCTAssertEqual(harness.synchronizer.rateSnapshot.last?.0, 0)
        XCTAssertEqual(transition.retryRenderer.snapshot.stopRequestCount, 1)
        XCTAssertEqual(transition.retryRenderer.snapshot.observationStopCount, 1)

        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)
        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(ready: true, sufficient: true)
        pcm.fireReady()
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(harness.synchronizer.attachedSnapshot, [
            compressed.identity, transition.retryRenderer.identity, pcm.identity,
        ])
        XCTAssertEqual(compressed.snapshot.enqueuedFormatIDs, [kAudioFormatMPEG4AAC])
        XCTAssertEqual(
            pcm.snapshot.enqueuedFormatIDs,
            [kAudioFormatLinearPCM],
            "fallback renderer did not become ready"
        )
        XCTAssertEqual(harness.decoderFactory.snapshot.first?.pushedIDSnapshot, [44])
        XCTAssertEqual(pcm.snapshot.enqueuedPTS, [sample.presentationTimeStamp])
        XCTAssertEqual(harness.synchronizer.rateSnapshot.last?.0, 1)
        XCTAssertEqual(harness.synchronizer.rateSnapshot.last?.1, sample.presentationTimeStamp)
    }
    func testPCMRouteDropsOneInvalidCompressedPacketAndContinuesDecoding() throws {
        let harness = try makeHarness()
        let invalidPacketError: Int32 = -1_094_995_529
        harness.decoderFactory.pushBody = { sample in
            if sample.id == 2 {
                throw PlaybackCoreError.audioFallbackDecode(invalidPacketError)
            }
            return [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        for id in 1...3 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: UInt64(id)))
            }
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-pcm-invalid-packet"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.first)
        XCTAssertEqual(decoder.pushedIDSnapshot, [1, 2, 3])
        XCTAssertEqual(decoder.flushCountSnapshot, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
    }
    func testPCMRouteTerminatesOnNinthConsecutiveInvalidCompressedPacket() throws {
        let harness = try makeHarness()
        let invalidPacketError: Int32 = -1_094_995_529
        harness.decoderFactory.pushBody = { _ in
            throw PlaybackCoreError.audioFallbackDecode(invalidPacketError)
        }
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        for id in 1...9 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: UInt64(id)))
            }
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-pcm-invalid-packets"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let decoder = try XCTUnwrap(harness.decoderFactory.snapshot.first)
        XCTAssertEqual(decoder.pushedIDSnapshot, Array(1...9))
        XCTAssertEqual(decoder.flushCountSnapshot, 8)
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .audioFallbackDecode(invalidPacketError),
        ])
    }
    func testFalseRemovalAndDecoderAndSecondRendererFailuresEachEmitOneExactError() throws {
        do {
            let harness = try makeHarness()
            let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1))
            }
            let transition = try beginFallbackAfterCompressedRetry(
                initialRenderer: compressed,
                in: harness,
                reason: "renderer:-1"
            )
            XCTAssertEqual(harness.synchronizer.removalCount, 2)
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
                .compressed, .compressed,
            ])
            XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)

            harness.synchronizer.completeRemoval(
                index: transition.removalIndex,
                didRemove: false
            )
            drain(harness.executor)
            harness.synchronizer.completeRemoval(
                index: transition.removalIndex,
                didRemove: false
            )
            drain(harness.executor)

            XCTAssertEqual(harness.failures.snapshot.map(\.error), [
                .audioRendererFailed(AudioRenderPipeline.removalFailedError),
            ])
            XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
                .compressed, .compressed,
            ])
            XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
            XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        }

        do {
            let harness = try makeHarness()
            harness.decoderFactory.createError = .audioFallbackDecode(-12_345)
            let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1))
            }
            let transition = try beginFallbackAfterCompressedRetry(
                initialRenderer: compressed,
                in: harness,
                reason: "renderer:-1"
            )
            harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
            drain(harness.executor)
            XCTAssertEqual(harness.failures.snapshot.map(\.error), [.audioFallbackDecode(-12_345)])
        }

        do {
            let harness = try makeHarness()
            let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(id: 1))
            }
            let transition = try beginFallbackAfterCompressedRetry(
                initialRenderer: compressed,
                in: harness,
                reason: "renderer:-1"
            )
            harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
            drain(harness.executor)
            let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
            pcm.emit(.failed("PCMDomain:-9"))
            pcm.emit(.failed("PCMDomain:-9"))
            compressed.emit(.failed("stale"))
            drain(harness.executor)
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
            let pcmRemoval = harness.synchronizer.removalCount - 1
            harness.synchronizer.completeRemoval(index: pcmRemoval, didRemove: true)
            drain(harness.executor)
            let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
            replacement.emit(.failed("PCMDomain:-9"))
            drain(harness.executor)
            XCTAssertEqual(harness.failures.snapshot.map(\.error), [
                .unexpected(stage: "audio.renderer.recovery",
                    diagnostic: ErrorDiagnosticSnapshot(typeName: "音频输出", message: "PCMDomain:-9")),
            ])
        }
    }
    func testAutomaticFlushOutputAndRouteSignalsRecoverExactlyOnceOnCompressedRenderer() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        for id in 1...3 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id), pts: CMTime(value: Int64(id), timescale: 1)
                ))
            }
        }
        renderer.fireReady()
        drain(harness.executor)

        renderer.emit(.outputConfigurationChanged)
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1
        ))
        renderer.emit(.automaticFlush(CMTime(value: 2, timescale: 1)))
        drain(harness.executor)

        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(harness.pipeline.recoveryCount, 1)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testSecondAutomaticFlushRefillsPhysicalQueueWithoutRebuilding() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let initialEnqueueCount = renderer.snapshot.enqueuedPTS.count
        let expectedPendingPTS = renderer.snapshot.pendingPTS
        XCTAssertFalse(expectedPendingPTS.isEmpty)

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        let firstReplayCount = renderer.snapshot.enqueuedPTS.count
        XCTAssertEqual(renderer.snapshot.pendingPTS, expectedPendingPTS)
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)

        XCTAssertEqual(firstReplayCount, initialEnqueueCount + 1)
        XCTAssertEqual(renderer.snapshot.pendingPTS, expectedPendingPTS,
                       "相同 flushTime 的第二次清空也必须补回实际队列")
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, firstReplayCount + 1)
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 2)
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testAutomaticFlushBackpressureSkipsExpiredAC3WhenSharedClockAdvances() throws {
        for flushCount in 1...2 {
            let harness = try makeHarness(
                codec: .ac3,
                initialRouteCategory: .hdmi,
                clockMode: .externallyManaged
            )
            let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
            renderer.configureReadiness(ready: true, sufficient: true)
            for index in 0..<4 {
                try perform(on: harness.executor) {
                    try harness.pipeline.enqueue(try self.makeSample(
                        id: UInt64(index + 1),
                        codec: .ac3,
                        pts: CMTime(value: Int64(index * 32), timescale: 1_000),
                        duration: CMTime(value: 32, timescale: 1_000)
                    ))
                }
            }
            try perform(on: harness.executor) {
                harness.pipeline.setSharedTimelineOpened(true)
            }
            harness.synchronizer.setCurrentTime(CMTime(value: 16, timescale: 1_000))
            renderer.configureReadiness(ready: false)
            for _ in 0..<flushCount {
                renderer.emit(.automaticFlush(.zero))
                drain(harness.executor)
            }
            XCTAssertTrue(renderer.snapshot.pendingPTS.isEmpty)

            // 视频和共享时钟在音频输出阻塞时继续前进，边界上已结束的帧也不能晚送。
            harness.synchronizer.setCurrentTime(CMTime(value: 64, timescale: 1_000))
            renderer.configureReadiness(ready: true, sufficient: true)
            renderer.fireReady()
            drain(harness.executor)

            XCTAssertEqual(renderer.snapshot.pendingPTS, [
                CMTime(value: 64, timescale: 1_000),
                CMTime(value: 96, timescale: 1_000),
            ])
            XCTAssertEqual(harness.pipeline.recoveryCount, UInt64(flushCount))
            XCTAssertTrue(harness.synchronizer.rateSnapshot.isEmpty)
            XCTAssertEqual(harness.pipeline.route, .systemCompressed)
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
        }
    }
    func testLiveRecoveryKeepsExpiredAnchorHistoryWithoutSendingItToAudioOutput() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            harness.pipeline.updateRecoveryFloor(CMTime(value: 1, timescale: 2))
            for index in 0..<3 {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(index + 1),
                    pts: CMTime(value: Int64(index), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1)
                ))
            }
            harness.pipeline.setSharedTimelineOpened(true)
        }
        harness.synchronizer.setCurrentTime(CMTime(value: 2, timescale: 1))
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.pendingPTS, [CMTime(value: 2, timescale: 1)])
        try perform(on: harness.executor) {
            XCTAssertEqual(harness.pipeline.retainedReplaySampleIDs, [1, 3])
            harness.pipeline.setSharedTimelineOpened(false)
            harness.synchronizer.setCurrentTime(.zero)
            try harness.pipeline.prepareAnchor(
                at: CMTime(value: 1, timescale: 2),
                in: AudioContinuityIslandID(rawValue: 1)
            )
        }
        XCTAssertEqual(renderer.snapshot.pendingPTS, [.zero, CMTime(value: 2, timescale: 1)])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testNormalLateCompressedInputIsStillSubmittedWithoutRecovery() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            harness.pipeline.setSharedTimelineOpened(true)
            harness.synchronizer.setCurrentTime(CMTime(value: 33, timescale: 1_000))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 32, timescale: 1_000)
            ))
        }
        XCTAssertEqual(renderer.snapshot.pendingPTS, [.zero])
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testClosedSharedTimelinePreservesCompressedPrerollBeforeReanchor() throws {
        let harness = try makeHarness(clockMode: .externallyManaged)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1, pts: .zero, duration: CMTime(value: 1, timescale: 1)
            ))
        }
        // 旧时钟位置不能裁掉新播放尚未重锚的起播音频。
        harness.synchronizer.setCurrentTime(CMTime(value: 10, timescale: 1))
        renderer.configureReadiness(ready: true, sufficient: true)
        renderer.fireReady()
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.pendingPTS, [.zero])
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testOutputConfigurationCorrelatedWithAutomaticFlushDoesNotReplayBeforeProgressDeadline() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        let replayedCount = renderer.snapshot.enqueuedPTS.count
        renderer.emit(.outputConfigurationChanged)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.enqueuedPTS.count, replayedCount)
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(harness.pipeline.recoveryCount, 1)
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
    }
    func testDeadlineWithoutMediaProgressRebuildsCompressedRendererOnce() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 1)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
        guard harness.synchronizer.removalCount == 1 else { return }
        harness.synchronizer.completeRemoval(didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testSharedSynchronizerAdvanceAfterAutomaticFlushStillRebuildsCompressed() throws {
        let harness = try makeHarness()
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

        harness.synchronizer.setCurrentTime(CMTime(value: 1, timescale: 2))
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testNewAcceptedInputAfterAutomaticFlushStillRebuildsWithoutRendererConsumption()
        throws {
        let harness = try makeHarness()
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

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 10, timescale: 1)
            ))
        }
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 1)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
    }
    func testReceiverStyleHealthyAutoFlushDoesNotInventNoOutputFailure() throws {
        let harness = try makeHarness(canObserveConsumption: false)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.holdEnqueueCompletions = true
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1, pts: .zero,
                duration: CMTime(value: 10, timescale: 1)))
        }
        renderer.completeEnqueue(.accepted)
        drain(harness.executor)
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        XCTAssertEqual(renderer.heldEnqueueCount, 1)
        renderer.completeEnqueue(.accepted)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReceiverStyleHealthyReplacementDoesNotInventPCMFailure() throws {
        let harness = try makeHarness(canObserveConsumption: false)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1, pts: .zero,
                duration: CMTime(value: 10, timescale: 1)))
        }
        renderer.emit(.failed("Receiver.Explicit:-1"))
        drain(harness.executor)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true)
        replacement.holdEnqueueCompletions = true
        replacement.fireReady()
        drain(harness.executor)
        XCTAssertEqual(replacement.heldEnqueueCount, 1)
        replacement.completeEnqueue(.accepted)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testSilentAlwaysAcceptingRendererCannotClearAutomaticFlushBaseline() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, sufficient: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 10, timescale: 1)
            ))
        }
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)

        harness.synchronizer.setCurrentTime(CMTime(value: 1, timescale: 2))
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 10, timescale: 1)
            ))
        }
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 1)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testPostReplayBackpressureThenCurrentReadyKeepsCompressed() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10)
            ))
        }
        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        XCTAssertTrue(harness.pipeline.diagnostics.rendererRequestArmed)

        renderer.fireReady()
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 0)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testImmediateReadyWithoutPostResetAcceptanceAndBackpressureIsNotConsumption()
        throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: false)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 10, timescale: 1)
            ))
        }

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        renderer.configureReadiness(ready: true)
        renderer.fireReady()
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 1)
    }
    func testReadyCallbackCapturedBeforeRecoveryFlushCannotClearNewBaseline() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10),
                duration: CMTime(value: 10, timescale: 1)
            ))
        }
        let staleReady = try XCTUnwrap(renderer.captureReadyHandler())
        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        staleReady()
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 1)
    }
    func testStaleReadyCannotSuppressCurrentCallbackWhileExecutorIsBlocked() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10)
            ))
        }
        let staleReady = try XCTUnwrap(renderer.captureReadyHandler())

        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        let currentReady = try XCTUnwrap(renderer.captureReadyHandler())

        let blockerEntered = DispatchSemaphore(value: 0)
        let releaseExecutor = DispatchSemaphore(value: 0)
        harness.executor.submit {
            blockerEntered.signal()
            _ = releaseExecutor.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 2), .success)

        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        staleReady()
        for _ in 0..<100 { currentReady() }
        releaseExecutor.signal()
        drain(harness.executor)

        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(
            renderer.snapshot.enqueuedPTS.filter {
                $0 == CMTime(value: 2, timescale: 10)
            }.count,
            1,
            "the current registration must process its callback storm exactly once"
        )
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 0)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testCurrentReadyStormCannotBePerturbedByLaterStaleCallbacks() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10)
            ))
        }
        let staleReady = try XCTUnwrap(renderer.captureReadyHandler())

        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        let currentReady = try XCTUnwrap(renderer.captureReadyHandler())

        let blockerEntered = DispatchSemaphore(value: 0)
        let releaseExecutor = DispatchSemaphore(value: 0)
        harness.executor.submit {
            blockerEntered.signal()
            _ = releaseExecutor.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 2), .success)

        renderer.configureReadiness(ready: true, maximumEnqueuesPerCallback: 1)
        for _ in 0..<100 { currentReady() }
        for _ in 0..<100 { staleReady() }
        releaseExecutor.signal()
        drain(harness.executor)

        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(
            renderer.snapshot.enqueuedPTS.filter {
                $0 == CMTime(value: 2, timescale: 10)
            }.count,
            1
        )
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(harness.pipeline.diagnostics.automaticFlushNoProgressCount, 0)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testReplacementNoProgressFallsBackOnlyAfterItsOwnDeadline() throws {
        let harness = try makeHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        original.emit(.automaticFlush(.zero))
        drain(harness.executor)

        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        guard harness.synchronizer.removalCount == 1 else { return }
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true)
        replacement.fireReady()
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        harness.recoveryScheduler.advance(by: .milliseconds(999))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        harness.recoveryScheduler.advance(by: .milliseconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        guard harness.synchronizer.removalCount == 2 else { return }
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(
            harness.pipeline.diagnostics.lastFallbackReason,
            .compressedRendererNoProgressAfterRebuild
        )
    }
    func testProgressDeadlineTicketExhaustionTerminatesWithoutPCMOrCrash() throws {
        let harness = try makeHarness(progressDeadlineTicketStart: UInt64.max)
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 10, timescale: 1)
            ))
        }

        original.emit(.automaticFlush(.zero))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)

        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .audioRendererFailed(AudioRenderPipeline.progressTicketExhaustedError),
        ])
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed,
            .compressed,
        ])
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.pcmFallbackCount, 0)
    }
    func testReplacementSharedClockAndInputMotionStillFallsBackAtItsDeadline() throws {
        let harness = try makeHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 1,
                pts: .zero,
                duration: CMTime(value: 10, timescale: 1)
            ))
        }
        original.emit(.automaticFlush(.zero))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)

        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true)
        replacement.fireReady()
        drain(harness.executor)

        harness.synchronizer.setCurrentTime(CMTime(value: 1, timescale: 2))
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 1, timescale: 1),
                duration: CMTime(value: 10, timescale: 1)
            ))
        }
        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertEqual(
            harness.pipeline.diagnostics.lastFallbackReason,
            .compressedRendererNoProgressAfterRebuild
        )
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
    }
    func testAutomaticFlushWithoutLocalMediaNeverConsumesRebuildBudget() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)

        renderer.emit(.automaticFlush(.zero))
        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: .seconds(2))
        drain(harness.executor)

        XCTAssertTrue(renderer.snapshot.operations.filter { $0 == "flush" }.isEmpty)
        XCTAssertEqual(harness.pipeline.recoveryCount, 0)
        XCTAssertEqual(harness.synchronizer.removalCount, 0)

        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        renderer.emit(.failed("after-empty-flush:-1"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        harness.synchronizer.completeRemoval(didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
    }
    func testAutomaticFlushPrunesExpiredOnlyReplayBeforeStartingProgressAttempt() throws {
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
        harness.synchronizer.setCurrentTime(CMTime(value: 2, timescale: 1))
        let readsBeforeRecovery = harness.synchronizer.currentTimeReadCount

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(
            harness.synchronizer.currentTimeReadCount - readsBeforeRecovery,
            1,
            "the replay eligibility check and recovery must share one playhead capture"
        )
        XCTAssertEqual(harness.pipeline.recoveryCount, 0)
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 0)

        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 0)
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 0)

        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 1),
                duration: CMTime(value: 1, timescale: 1)
            ))
        }
        renderer.emit(.failed("fresh:first"))
        drain(harness.executor)

        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
        XCTAssertTrue(harness.decoderFactory.snapshot.isEmpty)
    }
    func testRendererFailureAndNoProgressShareOneRebuildBudget() throws {
        let harness = try makeHarness()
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
        replacement.configureReadiness(ready: true)
        replacement.fireReady()
        drain(harness.executor)

        harness.recoveryScheduler.advance(by: .seconds(1))
        drain(harness.executor)

        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed, .compressed])
        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        guard harness.synchronizer.removalCount == 2 else { return }
        harness.synchronizer.completeRemoval(index: 1, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [
            .compressed, .compressed, .linearPCM,
        ])
        XCTAssertEqual(harness.pipeline.diagnostics.compressedRendererRetryCount, 1)
    }
    func testExternallyClockedFallbackInvalidatesReadinessUntilPCMReplacementPrerolls() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.external-clock")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let decoderFactory = FakePCMAudioDecoderFactory { sample in
            [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
        }
        let routeMonitor = FakeAudioRouteMonitor()
        let support = FakeAudioFormatSupportChecker()
        let failures = LockedAudioFailures(executor: executor)
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { error, generation in failures.append(error, generation: generation) },
            rendererFactory: renderers,
            decoderFactory: decoderFactory,
            routeMonitor: routeMonitor,
            decodeCapabilityChecker: support,
            pcmOutputValidator: support,
            clockMode: .externallyManaged,
            readinessSink: { change, generation in readiness.append(change, generation: generation) }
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
            try pipeline.enqueue(try self.makeSample(id: 1))
        }
        let compressed = try XCTUnwrap(renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: true)
        compressed.fireReady()
        drain(executor)
        try perform(on: executor) {
            pipeline.setSharedTimelineOpened(true)
        }

        compressed.emit(.automaticFlush(CMTime(value: 1, timescale: 10)))
        drain(executor)
        compressed.fireReady()
        drain(executor)
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            renderers: renderers,
            synchronizer: synchronizer,
            executor: executor,
            reason: "force-fallback"
        )
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10)
            ))
        }
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted, .rendererReplacementStarted]
        )
        synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(executor)
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted, .rendererReplacementStarted]
        )
        let pcm = try XCTUnwrap(renderers.snapshot.last)
        pcm.configureReadiness(ready: true, sufficient: true)
        pcm.fireReady()
        drain(executor)

        XCTAssertTrue(synchronizer.rateSnapshot.isEmpty)
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [
                .available,
                .rendererReplacementStarted,
                .rendererReplacementStarted,
                .available,
            ]
        )
        XCTAssertTrue(failures.snapshot.isEmpty)
    }
    func testExternallyClockedFallbackInvalidatesImmediatelyWhenReplacementCannotPreroll() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.external-timeout")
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
        let compressed = try XCTUnwrap(renderers.snapshot.first)
        compressed.configureReadiness(ready: true, sufficient: true)
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(id: 1))
        }
        compressed.fireReady()
        drain(executor)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available])
        try perform(on: executor) {
            pipeline.setSharedTimelineOpened(true)
        }

        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            renderers: renderers,
            synchronizer: synchronizer,
            executor: executor,
            reason: "force-fallback-timeout"
        )
        try perform(on: executor) {
            try pipeline.enqueue(try self.makeSample(
                id: 2,
                pts: CMTime(value: 2, timescale: 10)
            ))
        }
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted, .rendererReplacementStarted]
        )

        synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(executor)
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(
            readiness.snapshot.map(\.change),
            [.available, .rendererReplacementStarted, .rendererReplacementStarted]
        )
        synchronizer.releaseRemoval(index: transition.removalIndex)
        synchronizer.releaseRemoval(index: 0)
    }
    func testConfigurationOnlyRecoveryWaitsForCollectionAndUsesExecutionPlayhead() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        for id in 1...3 {
            try perform(on: harness.executor) {
                try harness.pipeline.enqueue(try self.makeSample(
                    id: UInt64(id),
                    pts: CMTime(value: Int64(id), timescale: 1),
                    duration: CMTime(value: 1, timescale: 1)
                ))
            }
        }
        harness.synchronizer.setCurrentTime(CMTime(value: 1, timescale: 1))
        renderer.emit(.outputConfigurationChanged)
        drain(harness.executor)
        XCTAssertTrue(renderer.snapshot.operations.filter { $0 == "flush" }.isEmpty)

        harness.synchronizer.setCurrentTime(CMTime(value: 2, timescale: 1))
        harness.recoveryScheduler.advance(by: .milliseconds(119))
        drain(harness.executor)
        XCTAssertTrue(renderer.snapshot.operations.filter { $0 == "flush" }.isEmpty)

        harness.recoveryScheduler.advance(by: .milliseconds(1))
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(renderer.snapshot.enqueuedPTS.suffix(2), [
            CMTime(value: 2, timescale: 1),
            CMTime(value: 3, timescale: 1),
        ])
        XCTAssertEqual(harness.pipeline.recoveryCount, 1)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
    }
    func testSecondAutomaticFlushDuringSettleRefillsWithoutRebuildingCompressedRenderer() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }

        renderer.emit(.automaticFlush(.zero))
        drain(harness.executor)
        renderer.emit(.automaticFlush(CMTime(value: 1, timescale: 1)))
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 2)
        XCTAssertEqual(harness.pipeline.recoveryCount, 2)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
        XCTAssertEqual(harness.pipeline.route, .systemCompressed)
    }
    func testSecondAutomaticFlushSupersedesFirstQueuedRecoveryTransaction() throws {
        let harness = try makeHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let blockerEntered = DispatchSemaphore(value: 0)
        let releaseExecutor = DispatchSemaphore(value: 0)
        harness.executor.submit {
            blockerEntered.signal()
            _ = releaseExecutor.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 2), .success)

        renderer.emit(.automaticFlush(.zero))
        renderer.emit(.automaticFlush(CMTime(value: 1, timescale: 1)))
        releaseExecutor.signal()
        drain(harness.executor)

        XCTAssertEqual(
            renderer.snapshot.operations.filter { $0 == "flush" }.count,
            1,
            "the superseded first ticket must not flush after the second ticket becomes active"
        )
        XCTAssertEqual(harness.pipeline.recoveryCount, 1)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
    }
    func testAirPlayRouteConfigurationRevisionRecoversWithoutCategoryChange() throws {
        let harness = try makeHarness(initialRouteCategory: .airPlay)
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)

        XCTAssertEqual(harness.pipeline.recoveryCount, 0, "initial snapshot must only seed route context")
        XCTAssertTrue(renderer.snapshot.operations.filter { $0 == "flush" }.isEmpty)

        let firstChange = AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 1
        )
        harness.routeMonitor.emit(firstChange)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.settleDelay)
        drain(harness.executor)

        harness.routeMonitor.emit(firstChange)
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)
        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)

        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .airPlay,
            reason: .routeConfigurationChange,
            revision: 2
        ))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 2)
        XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        XCTAssertEqual(harness.renderers.snapshot.map(\.mediaKind), [.compressed])
    }
    func testExecutorIsolatedSettleDeadlinePrecedesLaterConfigurationEvent() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.deadline-boundary")
        let scheduler = ExecutorIsolatedManualAudioRecoveryScheduler(executor: executor)
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let pipeline = AudioRenderPipeline(
            synchronizer: synchronizer,
            executor: executor,
            failureSink: { _, _ in },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { _ in [] },
            routeMonitor: FakeAudioRouteMonitor(),
            decodeCapabilityChecker: FakeAudioFormatSupportChecker(),
            pcmOutputValidator: FakeAudioFormatSupportChecker(),
            recoveryScheduler: scheduler.schedule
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

        renderer.emit(.automaticFlush(.zero))
        drain(executor)
        XCTAssertEqual(pipeline.recoveryCount, 0)
        XCTAssertEqual(scheduler.pendingCount, 1)

        let blockerEntered = DispatchSemaphore(value: 0)
        let releaseExecutor = DispatchSemaphore(value: 0)
        executor.submit {
            blockerEntered.signal()
            releaseExecutor.wait()
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 2), .success)

        scheduler.runNextOnExecutor()
        renderer.emit(.outputConfigurationChanged)
        releaseExecutor.signal()
        drain(executor)

        XCTAssertEqual(pipeline.diagnostics.outputConfigurationTriggerCount, 1)
        XCTAssertEqual(
            pipeline.diagnostics.suppressedCorrelatedTriggerCount,
            1,
            "only the automatic flush without replay is suppressed; the later event is collected"
        )
        XCTAssertEqual(scheduler.pendingCount, 1)

        if scheduler.pendingCount == 1 {
            scheduler.runNextOnExecutor()
            drain(executor)
        }
        XCTAssertEqual(pipeline.recoveryCount, 1)
    }
    func testCollectionDeadlineAfterStopOrReconfigureCannotRecoverStaleRenderer() throws {
        do {
            let harness = try makeHarness()
            let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
            renderer.emit(.outputConfigurationChanged)
            drain(harness.executor)

            performWithoutThrow(on: harness.executor) { harness.pipeline.stop() }
            XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)
            harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
            drain(harness.executor)

            XCTAssertEqual(renderer.snapshot.operations.filter { $0 == "flush" }.count, 1)
            XCTAssertEqual(harness.pipeline.recoveryCount, 0)
            XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        }

        do {
            let harness = try makeHarness()
            let first = try XCTUnwrap(harness.renderers.snapshot.first)
            first.emit(.outputConfigurationChanged)
            drain(harness.executor)

            try perform(on: harness.executor) {
                try harness.pipeline.configure(
                    format: try self.makeFormat(codec: .ac3),
                    codec: .ac3,
                    generation: MediaGeneration(rawValue: 2),
                    fingerprint: self.fingerprint(2)
                )
            }
            harness.synchronizer.completeRemoval(didRemove: true)
            drain(harness.executor)
            let replacement = try XCTUnwrap(harness.renderers.snapshot.last)

            harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
            drain(harness.executor)

            XCTAssertEqual(first.snapshot.operations.filter { $0 == "flush" }.count, 1)
            XCTAssertTrue(replacement.snapshot.operations.filter { $0 == "flush" }.isEmpty)
            XCTAssertEqual(harness.pipeline.recoveryCount, 0)
            XCTAssertTrue(harness.support.checkSnapshot.isEmpty)
        }
    }
    func testPCMRouteReevaluationUsesDecodedFormatAndRecoversWithoutTerminalError() throws {
        let harness = try makeHarness()
        harness.support.requireRouteMatchingFormat = true
        let compressed = try XCTUnwrap(harness.renderers.snapshot.first)
        compressed.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1))
        }
        let transition = try beginFallbackAfterCompressedRetry(
            initialRenderer: compressed,
            in: harness,
            reason: "force-pcm"
        )
        harness.synchronizer.completeRemoval(index: transition.removalIndex, didRemove: true)
        drain(harness.executor)

        let pcm = try XCTUnwrap(harness.renderers.snapshot.last)
        pcm.configureReadiness(ready: true)
        pcm.fireReady()
        drain(harness.executor)
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(
            category: .hdmi,
            reason: .newDeviceAvailable,
            revision: 1
        ))
        drain(harness.executor)
        harness.recoveryScheduler.advance(by: AudioRecoveryCoordinator.collectionDelay)
        drain(harness.executor)

        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        XCTAssertEqual(harness.support.checkSnapshot.last?.0, .ffmpegPCM)
        XCTAssertEqual(harness.support.formatIDSnapshot.last, kAudioFormatLinearPCM)
        XCTAssertEqual(harness.decoderFactory.snapshot.first?.flushCountSnapshot, 1)
        XCTAssertGreaterThanOrEqual(pcm.snapshot.operations.filter { $0 == "flush" }.count, 1)
    }
    func testPCMRendererFailureDuringBluetoothSwitchRebuildsReplaysAndReanchors() throws {
        let harness = try makePCMRecoveryHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        let oldDecoder = try XCTUnwrap(harness.decoderFactory.snapshot.first)
        original.configureReadiness(ready: true)
        try perform(on: harness.executor) {
            try harness.pipeline.enqueue(try self.makeSample(id: 1, pts: CMTime(value: 1, timescale: 1)))
        }
        XCTAssertEqual(original.snapshot.enqueuedPTS.count, 1)
        harness.routeMonitor.emit(AudioOutputRouteSnapshot(category: .bluetooth,
            reason: .newDeviceAvailable, revision: 1))
        drain(harness.executor)
        original.emit(.failedWithDiagnostic(reason: "AVFoundationErrorDomain:-11847", diagnostic:
            ErrorDiagnosticSnapshot(NSError(domain: "AVFoundationErrorDomain", code: -11_847))))
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertFalse(harness.pipeline.isReadyForPlayback)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        XCTAssertNotEqual(replacement.identity, original.identity)
        XCTAssertEqual(oldDecoder.destroyCountSnapshot, 1)
        XCTAssertEqual(harness.decoderFactory.snapshot.count, 2)
        replacement.configureReadiness(ready: true, sufficient: true)
        replacement.fireReady()
        drain(harness.executor)
        XCTAssertEqual(replacement.snapshot.enqueuedPTS.map(CMTimeGetSeconds), [1])
        XCTAssertTrue(harness.pipeline.isReadyForPlayback)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        XCTAssertEqual(harness.pipeline.route, .ffmpegPCM)
    }
    func testPCMRecoveryPublishesReadinessWithoutMovingTheSharedClock() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.audio.pcm-recovery-clock")
        let synchronizer = FakeAudioSynchronizer()
        let renderers = FakeAudioRendererFactory()
        let readiness = LockedAudioReadinessChanges(executor: executor)
        let failures = LockedAudioFailures(executor: executor)
        let support = FakeAudioFormatSupportChecker()
        support.compressedSupported = false
        let pipeline = AudioRenderPipeline(synchronizer: synchronizer, executor: executor,
            failureSink: { error, generation in failures.append(error, generation: generation) },
            rendererFactory: renderers,
            decoderFactory: FakePCMAudioDecoderFactory { sample in
                [try self.makePCMBuffer(pts: sample.presentationTimeStamp)]
            }, routeMonitor: FakeAudioRouteMonitor(), decodeCapabilityChecker: support,
            pcmOutputValidator: support, clockMode: .externallyManaged,
            readinessSink: { change, generation in readiness.append(change, generation: generation) })
        synchronizer.setRate(1, time: CMTime(value: 7, timescale: 1))
        try perform(on: executor) {
            try pipeline.configure(self.makeRenderConfiguration(codec: .aac,
                extradata: Data([0x11, 0x90]), fingerprint: self.fingerprint(1)),
                generation: MediaGeneration(rawValue: 1))
            pipeline.activateContinuityIsland(AudioContinuityIslandID(rawValue: 1), generation: MediaGeneration(rawValue: 1))
            pipeline.setSharedTimelineOpened(true)
        }
        let original = try XCTUnwrap(renderers.snapshot.first)
        original.configureReadiness(ready: true, sufficient: true)
        try perform(on: executor) {
            try pipeline.enqueue(self.makeSample(id: 1, pts: CMTime(value: 7, timescale: 1)))
        }
        XCTAssertTrue(pipeline.isReadyForPlayback)
        let originalRates = synchronizer.rateSnapshot.map(\.0)
        original.emit(.failed("bluetooth-switch"))
        drain(executor)
        XCTAssertFalse(pipeline.isReadyForPlayback)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available, .rendererReplacementStarted])
        synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(executor)
        XCTAssertFalse(pipeline.isReadyForPlayback)
        let replacement = try XCTUnwrap(renderers.snapshot.last)
        replacement.configureReadiness(ready: true, sufficient: true)
        replacement.fireReady()
        drain(executor)
        XCTAssertEqual(replacement.snapshot.enqueuedPTS.map(CMTimeGetSeconds), [7])
        XCTAssertTrue(pipeline.isReadyForPlayback)
        XCTAssertEqual(readiness.snapshot.map(\.change), [.available, .rendererReplacementStarted, .available])
        XCTAssertEqual(synchronizer.rateSnapshot.map(\.0), originalRates,
            "音频只发布重锚信号，公共音视频时钟仍由上层控制")
        XCTAssertTrue(failures.snapshot.isEmpty)
    }
    func testPCMRendererFailureBeforeRouteNotificationIsBoundedAndKeepsSystemDiagnostic() throws {
        let harness = try makePCMRecoveryHarness()
        let original = try XCTUnwrap(harness.renderers.snapshot.first)
        let diagnostic = ErrorDiagnosticSnapshot(NSError(domain: "AVFoundationErrorDomain", code: -11_847))
        original.emit(.failedWithDiagnostic(reason: "AVFoundationErrorDomain:-11847", diagnostic: diagnostic))
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.emit(.failedWithDiagnostic(reason: "AVFoundationErrorDomain:-11847", diagnostic: diagnostic))
        drain(harness.executor)
        replacement.emit(.failed("duplicate"))
        original.emit(.failed("stale"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [
            .unexpected(stage: "audio.renderer.recovery", diagnostic: diagnostic),
        ])
    }
    func testPCMEnqueueFailureUsesTheSameBoundedRecovery() throws {
        let harness = try makePCMRecoveryHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        renderer.holdEnqueueCompletions = true
        try perform(on: harness.executor) { try harness.pipeline.enqueue(try self.makeSample(id: 1)) }
        XCTAssertEqual(renderer.heldEnqueueCount, 1)
        renderer.failEnqueue(NSError(domain: "AVFoundationErrorDomain", code: -11_847))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testSynchronousEnqueueFailureDoesNotSubmitAgainToRetiringRenderer() throws {
        for pcm in [false, true] {
            let harness = try pcm ? makePCMRecoveryHarness() : makeHarness()
            let original = try XCTUnwrap(harness.renderers.snapshot.first)
            original.configureReadiness(ready: true)
            original.configureNextEnqueueError(NSError(domain: "AVFoundationErrorDomain", code: -11_847))
            try perform(on: harness.executor) { try harness.pipeline.enqueue(try self.makeSample(id: 1)) }
            drain(harness.executor)
            XCTAssertEqual(harness.synchronizer.removalCount, 1)
            XCTAssertTrue(original.snapshot.enqueuedPTS.isEmpty, "同步失败后不可继续向退休 renderer 提交")
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
            guard harness.synchronizer.removalCount == 1 else { continue }
            harness.synchronizer.completeRemoval(index: 0, didRemove: true)
            drain(harness.executor)
            let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
            XCTAssertNotEqual(replacement.identity, original.identity)
            replacement.configureReadiness(ready: true, sufficient: true)
            replacement.fireReady()
            drain(harness.executor)
            XCTAssertEqual(replacement.snapshot.enqueuedPTS.count, 1, "旧 submission 不可阻塞新 renderer 的重放")
            XCTAssertTrue(harness.failures.snapshot.isEmpty)
        }
    }
    func testStopDuringPCMRecoveryCannotAttachAReplacement() throws {
        let harness = try makePCMRecoveryHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.emit(.failed("route-change"))
        drain(harness.executor)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
        try perform(on: harness.executor) { harness.pipeline.stop() }
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.count, 1)
        XCTAssertEqual(harness.decoderFactory.snapshot.first?.destroyCountSnapshot, 1)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testFlushDuringPCMRecoveryUsesNewGenerationAndRearmsItsRetryBudget() throws {
        let harness = try makePCMRecoveryHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.configureReadiness(ready: true)
        try perform(on: harness.executor) { try harness.pipeline.enqueue(try self.makeSample(id: 1)) }
        renderer.emit(.failed("route-change"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        guard harness.synchronizer.removalCount == 1 else { return }
        let generation = MediaGeneration(rawValue: 2)
        try perform(on: harness.executor) {
            harness.pipeline.flush(to: generation)
            harness.pipeline.activateContinuityIsland(AudioContinuityIslandID(rawValue: 1), generation: generation)
            try harness.pipeline.enqueue(try self.makeSample(id: 2, pts: CMTime(value: 2, timescale: 1), generation: generation))
        }
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        let replacement = try XCTUnwrap(harness.renderers.snapshot.last)
        replacement.configureReadiness(ready: true)
        replacement.fireReady()
        drain(harness.executor)
        XCTAssertEqual(replacement.snapshot.enqueuedPTS.map(CMTimeGetSeconds), [2])
        replacement.emit(.failed("next-generation-route-change"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 2)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
    func testPCMRecoveryRemovalFailureIsTerminalExactlyOnce() throws {
        let harness = try makePCMRecoveryHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.emit(.failed("route-change"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        guard harness.synchronizer.removalCount == 1 else { return }
        harness.synchronizer.completeRemoval(index: 0, didRemove: false)
        harness.synchronizer.completeRemoval(index: 0, didRemove: false)
        drain(harness.executor)
        XCTAssertEqual(harness.failures.snapshot.map(\.error), [.audioRendererFailed(AudioRenderPipeline.removalFailedError)])
        XCTAssertEqual(harness.renderers.snapshot.count, 1)
    }
    func testAudioSessionResetDuringPCMRecoveryMergesIntoOneReplacement() throws {
        let harness = try makePCMRecoveryHarness()
        let renderer = try XCTUnwrap(harness.renderers.snapshot.first)
        renderer.emit(.failed("route-change"))
        drain(harness.executor)
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        guard harness.synchronizer.removalCount == 1 else { return }
        try perform(on: harness.executor) { harness.pipeline.recoverFromAudioSessionReset() }
        XCTAssertEqual(harness.synchronizer.removalCount, 1)
        harness.synchronizer.completeRemoval(index: 0, didRemove: true)
        drain(harness.executor)
        XCTAssertEqual(harness.renderers.snapshot.count, 2)
        XCTAssertEqual(harness.decoderFactory.snapshot.count, 2)
        XCTAssertTrue(harness.failures.snapshot.isEmpty)
    }
}
