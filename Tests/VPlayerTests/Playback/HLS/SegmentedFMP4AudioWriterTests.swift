// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import UniformTypeIdentifiers
import VideoToolbox
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class SegmentedFMP4AudioWriterTests: SegmentedFMP4WriterTestCase {
    func testAACFixtureEpochCopiesAndSlicesPreserveRecordedOutputTiming() throws {
        let explicit = try Task17Fixtures.aacEpoch(bufferCount: 3)
        let calculated = try Task17Fixtures.aacEpoch(
            buffers: (0..<3).map {
                try Task17Fixtures.aacBuffer(pts: CMTime(value: Int64($0 * 1_024), timescale: 48_000))
            }, workspace: AACCalibrationWorkspace())
        XCTAssertEqual(explicit.outputTimings.count, explicit.buffers.count)
        XCTAssertTrue(calculated.outputTimings.isEmpty)

        for complete in [explicit, calculated] {
            let variants: [(epoch: AACEncodedEpoch, range: Range<Int>)] = [
                (try Task17AACEndpointFixtures.copyEpoch(complete), 0..<3),
                (Task17AACEndpointFixtures.prefix(complete, bufferCount: 2), 0..<2),
                (Task17TerminalAACChunk.make(complete, range: 1..<3), 1..<3),
                (Task17Fixtures.replacingAACCounts(complete,
                    totalDecodedFrames: complete.totalDecodedFrames), 0..<3),
            ]
            for (epoch, range) in variants {
                XCTAssertEqual(epoch.buffers.count, range.count)
                XCTAssertEqual(epoch.outputTimings.count,
                    complete.outputTimings.isEmpty ? 0 : range.count)
                for (index, sourceIndex) in range.enumerated() {
                    let outputTiming: WriterInputOutputTiming
                    if epoch.outputTimings.isEmpty {
                        outputTiming = .calculated
                    } else {
                        outputTiming = try XCTUnwrap(epoch.outputTimings.dropFirst(index).first)
                    }
                    let wrapped = try SampleBufferBuilder.makeWriterInputSample(
                        epoch.buffers[index], lifetime: WriterInputLifetime(),
                        outputTiming: outputTiming)
                    let expected = CMSampleBufferGetOutputPresentationTimeStamp(complete.buffers[sourceIndex])
                    let actual = CMSampleBufferGetOutputPresentationTimeStamp(wrapped)
                    XCTAssertEqual(actual.value, expected.value)
                    XCTAssertEqual(actual.timescale, expected.timescale)
                    XCTAssertEqual(actual.flags, expected.flags)
                    XCTAssertEqual(actual.epoch, expected.epoch)
                }
            }
        }
    }

    func testSourceAACFrozenModePreservesPayloadAndDoesNotAcquireEncoderAuthority() async throws {
        let copies = HLSAudioCopyOwnership(maximumCompressedBytes: 1_048_576,
            maximumPCMBytes: 1_024, capacity: 64)
        let timeline = HLSTimelineCoordinator(hlsAudioCopyOwnership: copies)
        let tracks = DemuxTrackSet(selectedProgramID: nil, video: nil,
            audio: .init(streamIndex: 1, codec: .aac, timeBase: MediaRational(num: 1, den: 44_100)!,
                sampleRate: 44_100, channelLayout: .init(channelCount: 1, nativeMask: 4),
                extradata: Data([0x12, 0x08])))
        _ = try timeline.consume(.tracks(tracks))
        let payload = Data([0x21, 0x10, 0x56, 0xE5])
        let events = try timeline.consume(.packet(.init(streamIndex: 1, codec: .audio(.aac), data: payload,
            presentationTimeStamp: CMTime(value: 441_000, timescale: 44_100), decodeTimeStamp: .invalid,
            duration: .invalid, isKey: true, isCorrupt: false)))
        let timed = try XCTUnwrap(events.compactMap {
            if case let .audioSample(value) = $0 { return value }; return nil
        }.first)
        let binding = Task17Fixtures.binding(seed: 96_901)
        let configuration = try SourceAACWriterConfiguration(first: timed,
            source: .init(codec: .aac, profile: 1, sampleRate: 44_100, channelCount: 1, channelMask: 4,
                decoderConfiguration: Data([0x12, 0x08]), priming: .explicit(leadingSamples: 0, trailingSamples: 0),
                service: .independentMain, formatValidated: true), binding: binding)
        let source = try SourceAACAccessUnit(timed: timed, configuration: configuration, binding: binding)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1)))
        try boundary.registerAudioRendition(binding.renditionIdentity, accessUnit: .aac(sampleRate: 44_100),
            firstPhysicalStart: configuration.firstPresentationTime.cmTime,
            firstEffectiveStart: configuration.firstPresentationTime.cmTime)
        let factory = Task17FakeSystemWriterFactory(defersInitializationCallback: true)
        let relay = SegmentReportRelay(binding: binding, limits: .audio, capacity: 8, objectSink: { _ in })
        let writer = try SegmentedFMP4Writer(binding: binding, trackKind: .aac,
            sourceFormatHint: configuration.sourceFormatHint, boundarySession: boundary.session,
            compressedFormatConfiguration: nil, relay: relay, systemFactory: factory,
            sourceAACConfiguration: configuration)
        XCTAssertNil(writer.aacTerminalBinding)
        XCTAssertNil(writer.aacRenditionTerminalBinding)
        XCTAssertNotNil(writer.sourceAACTerminalBinding)
        try writer.start(at: CMTime(value: 999, timescale: 1))
        try await writer.appendSourceAACAwaitingReadiness(source, boundary: boundary)
        let native = try XCTUnwrap(factory.lastWriter)
        XCTAssertEqual(native.appendCount, 1)
        var alias: CMBlockBuffer? = try native.makeInputBlockAlias(at: 0)
        XCTAssertEqual(try nativeSamplePayloadDigest(XCTUnwrap(alias)), Data(SHA256.hash(data: payload)))
        do { try await writer.appendSourceAACAwaitingReadiness(source, boundary: boundary); XCTFail("Replay must fail") }
        catch { XCTAssertEqual(error as? SourceAACFailure, .sourceMismatch) }
        _ = await writer.cancelAwaitingCompletion()
        native.releaseInputSamples()
        XCTAssertEqual(writer.usage.liveInputCount, 1)
        XCTAssertNil(writer.sourceAACTerminalBinding?.finalSeal)
        alias = nil
        XCTAssertEqual(writer.usage.liveInputCount, 0)
        timeline.retireCompressedGeneration()
    }

    func testAsyncCompressedBackpressureRetainsClaimUntilNativeCancellationReturns() async throws {
        let harness = try Task17AC3Harness(seed: 92_101)
        let accessUnit = try harness.makeAccessUnit(presentationTimeStamp: .zero)
        let lease = try XCTUnwrap(accessUnit.directLeaseIdentity)
        let bundle = try XCTUnwrap(accessUnit.directBundleIdentity)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 92_101, kind: .ac3,
            sourceFormatHint: Task17Fixtures.compressedAudioFormat(for: accessUnit),
            compressedFormatConfiguration: accessUnit.formatConfiguration, factory: factory)
        try writer.start(at: .zero)
        let native = try XCTUnwrap(factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "Compressed append waits for receiver")
        let cancelled = expectation(description: "Receiver observes cancellation")
        native.observeAsyncAppend(entered: { entered.fulfill() },
            cancellation: { cancelled.fulfill() }, deferCancellationReturn: true)
        let ticket = try Task17Fixtures.compressedTicket(accessUnit: accessUnit, writer: writer)
        let coordinator = harness.coordinator
        let submission = accessUnit.writerSubmission
        let append = Task { [writer, submission, coordinator, ticket] in
            try await writer.appendCompressedAwaitingReadiness(submission,
                coordinator: coordinator, ticket: ticket)
        }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(native.appendCount, 0)
        XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 1)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 1)
        XCTAssertEqual(harness.coordinator.branchLeaseState(lease),
                       .transferred(.compressedAccessUnit(bundle)))
        append.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertNil(writer.terminalReceipt)
        XCTAssertEqual(harness.coordinator.branchLeaseState(lease),
                       .transferred(.compressedAccessUnit(bundle)))
        native.completeAsyncCancellation(returnSuccess: true)
        do { try await append.value; XCTFail("Late native success must not commit a cancelled ticket") }
        catch is CancellationError {}
        XCTAssertEqual(writer.terminalReceipt?.terminalReason, .cancelled)
        XCTAssertEqual(writer.terminalReceipt?.inputCount, 0)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertNil(harness.coordinator.branchLeaseState(lease))
        XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), 0)
    }

    func testAsyncAACBatchFinishWaitsForEverySampleThenRejectsUnauthenticatedCallback() async throws {
        // This inspection adapter can prove append/finish order, but cannot mint the
        // native callback capsule required for a successful AAC publication terminal.
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 2)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 92_102, kind: .aac,
            sourceFormatHint: XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let native = try XCTUnwrap(factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        native.pauseBeforeAsyncAppend(ordinal: 2)
        let firstEntered = expectation(description: "First batch sample waits for receiver")
        let secondEntered = expectation(description: "Second batch sample waits for receiver")
        let entries = Task17LockedCounter()
        native.observeAsyncAppend(entered: {
            entries.increment()
            if entries.value == 1 { firstEntered.fulfill() }
            else { secondEntered.fulfill() }
        })
        let append = Task { try await writer.appendAACEncodedEpochAwaitingReadiness(epoch,
            coordinator: boundary) }
        await fulfillment(of: [firstEntered], timeout: 2)
        let finish = Task { try await writer.finish() }
        // Observe finish registration directly through the lane-synchronized DEBUG accessor.
        let finishRegistered = try await waitUntilWriterCondition(timeout: .seconds(2), pollInterval: .milliseconds(1)) {
            writer.isFinishRequestedForTesting
        }
        XCTAssertTrue(finishRegistered, "Finish must be registered before the first append resumes")
        XCTAssertEqual(native.appendCount, 0)
        XCTAssertFalse(native.calls.contains(.markFinished))
        XCTAssertFalse(native.calls.contains(.finish))
        native.setReadyForMoreMediaData(true)
        await fulfillment(of: [secondEntered], timeout: 2)
        XCTAssertEqual(native.appendCount, 1)
        XCTAssertFalse(native.calls.contains(.markFinished),
                       "Finishing the first sample must not close an admitted batch")
        XCTAssertFalse(native.calls.contains(.finish))
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 2)
        XCTAssertNil(writer.terminalReceipt)
        native.setReadyForMoreMediaData(true)
        try await append.value
        await assertWriterThrowsError(try await finish.value) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .systemFailure,
                           "Synthetic callbacks must not acquire native AAC publication authority")
        }
        let terminal = try XCTUnwrap(writer.terminalReceipt)
        XCTAssertEqual(terminal.terminalReason, .failed)
        XCTAssertEqual(terminal.inputCount, 2)
        XCTAssertEqual(native.appendCount, 2)
        XCTAssertEqual(native.calls, [.start, .append, .append, .markFinished, .finish, .cancel])
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
    }

    func testRealAACBatchFinishPreservesSuccessfulTerminalAndAllAcceptedInputs() async throws {
        let epoch = try await Task17Fixtures.realAACEncodedEpoch()
        XCTAssertGreaterThan(epoch.buffers.count, 1)
        let collector = Task17ObjectCollector()
        let writer = try Task17Fixtures.makeWriter(seed: 92_106, kind: .aac,
            sourceFormatHint: XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            collector: collector)
        let boundary = try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        defer { writer.requestCancellation() }
        let append = Task { try await writer.appendAACEncodedEpochAwaitingReadiness(epoch,
            coordinator: boundary) }
        // Observe cumulative admission, since native aliases may be released before
        // this task resumes. The separate gated inspection test proves the exact
        // suspended interleaving without wrapping the real adapter's provenance.
        _ = try await waitUntilWriterCondition(timeout: .seconds(5), pollInterval: .milliseconds(1)) {
            writer.usage.inputAllocationCount > 0 || writer.terminalReceipt != nil
        }
        XCTAssertGreaterThan(writer.usage.inputAllocationCount, 0)
        let finish = Task { try await writer.finish() }
        try await append.value
        let terminal = try await finish.value
        XCTAssertEqual(terminal.terminalReason, .finished)
        XCTAssertEqual(terminal.inputCount, epoch.buffers.count)
        XCTAssertEqual(terminal.initializationCallbackCount, 1)
        XCTAssertGreaterThan(terminal.mediaCallbackCount, 0)
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertEqual(writer.usage.inputAllocationCount, UInt64(epoch.buffers.count))
        XCTAssertEqual(writer.usage.inputReleaseCount, writer.usage.inputAllocationCount)
        let media = collector.objects.filter { $0.kind == .media }
        XCTAssertEqual(media.count, terminal.mediaCallbackCount)
        for object in media {
            let evidence = try XCTUnwrap(object.publicationEvidence)
            XCTAssertEqual(evidence.format.codec, "mp4a.40.2")
            XCTAssertTrue(evidence.matches(object))
        }
    }

    func testAsyncAACBatchBetweenSampleFailureFailsWaitingFinishWithoutClosingNativeInput() async throws {
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 2)
        let factory = Task17FakeSystemWriterFactory(blocksCancel: true)
        let writer = try Task17Fixtures.makeWriter(seed: 92_104, kind: .aac,
            sourceFormatHint: XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let native = try XCTUnwrap(factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "First admitted AAC sample suspended")
        native.observeAsyncAppend(entered: { entered.fulfill() })
        let append = Task { try await writer.appendAACEncodedEpochAwaitingReadiness(epoch,
            coordinator: boundary) }
        await fulfillment(of: [entered], timeout: 2)
        // This is outside the in-flight first sample. The next ticket must reject it,
        // exercising the batch owner's between-sample failure path rather than native append.
        XCTAssertEqual(CMSampleBufferSetOutputPresentationTimeStamp(epoch.buffers[1],
            newValue: CMTime(value: 1_000, timescale: 1)), noErr)
        let finishEntered = expectation(description: "Finish joins the admitted batch")
        let finish = Task {
            finishEntered.fulfill()
            return try await writer.finish()
        }
        await fulfillment(of: [finishEntered], timeout: 2)
        native.setReadyForMoreMediaData(true)
        XCTAssertEqual(native.waitUntilCancelEntered(timeout: .now() + 2), .success)
        XCTAssertFalse(native.calls.contains(.markFinished))
        XCTAssertFalse(native.calls.contains(.finish))
        XCTAssertEqual(native.appendCount, 1)
        XCTAssertNil(writer.terminalReceipt)
        native.releaseBlockedCancel()
        await assertWriterThrowsError(try await append.value)
        await assertWriterThrowsError(try await finish.value)
        XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
        XCTAssertEqual(writer.terminalReceipt?.inputCount, 1)
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
    }

    func testAsyncAACBatchSuffixFailureCannotCommitCumulativeSnapshot() async throws {
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 2)
        let factory = Task17FakeSystemWriterFactory(rejectAppendOrdinal: 2)
        let writer = try Task17Fixtures.makeWriter(seed: 92_103, kind: .aac,
            sourceFormatHint: XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        do {
            try await writer.appendAACEncodedEpochAwaitingReadiness(epoch, coordinator: boundary)
            XCTFail("A rejected suffix must fail the complete batch")
        } catch {
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .systemFailure)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 2)
        XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
        XCTAssertEqual(writer.terminalReceipt?.inputCount, 1)
        XCTAssertNil(writer.aacTerminalBinding?.endpointAuthority)
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
    }

    func testAsyncAACAcceptsEmptyAttachmentsLeftByRemovingTrim() async throws {
        let source = try Task17Fixtures.aacBuffer(pts: CMTime(value: 10, timescale: 1))
        Task17Fixtures.setTrim(source, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, samples: 128)
        CMRemoveAttachment(source, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart)
        XCTAssertEqual(CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault,
            target: source, attachmentMode: kCMAttachmentMode_ShouldPropagate).map(CFDictionaryGetCount) ?? 0, 0)
        let outputTiming = try WriterInputOutputTiming.settingExplicit(CMTime(value: 10, timescale: 1), on: source)
        let epoch = try Task17Fixtures.aacEpoch(buffers: [source], workspace: AACCalibrationWorkspace(),
            outputTimings: [outputTiming])
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 92_030, kind: .aac,
            sourceFormatHint: CMSampleBufferGetFormatDescription(source), factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        defer { writer.requestCancellation() }
        let native = try XCTUnwrap(factory.lastWriter)
        try await writer.appendAACEncodedEpochAwaitingReadiness(epoch, coordinator: boundary)
        XCTAssertEqual(native.appendCount, 1)
        XCTAssertNil(writer.terminalReceipt)
        XCTAssertEqual(writer.usage.inputAllocationCount, 1)
        XCTAssertEqual(writer.usage.inputReleaseCount, 0)
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 1)

        // This adapter proves exact input admission, but cannot authenticate AAC
        // publication callbacks. Retire the accepted input without synthetic finish.
        let terminal = await writer.cancelAwaitingCompletion()
        XCTAssertEqual(terminal.terminalReason, .cancelled)
        XCTAssertEqual(terminal.inputCount, 1)
        XCTAssertEqual(terminal.mediaCallbackCount, 0)
        XCTAssertEqual(native.calls, [.start, .append, .cancel])
        XCTAssertEqual(native.retainedInputSampleCount, 0)
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertEqual(writer.usage.inputReleaseCount, 1)
    }

    func testAsyncAudioBranchCancellationRetainsPumpLeaseUntilNativeReturns() async throws {
        let request = try AACRenditionRequest(layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "async-aac-cancellation")
        let calibration = try await AACPrimingCalibrator().calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 92_006, kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(), factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let gate = HLSDataPlaneAdmission(capacity: 1,
            maximumBytes: AudioRenditionBranch.maximumPumpOutputBytes)
        let branch = AudioRenditionBranch(encoder: encoder, writer: writer,
            coordinator: boundary, admission: gate)
        let native = try XCTUnwrap(factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "AAC append 已挂起")
        let cancelled = expectation(description: "AAC native 收到取消")
        native.observeAsyncAppend(entered: { entered.fulfill() },
            cancellation: { cancelled.fulfill() }, deferCancellationReturn: true)
        let samples = (0..<(16_384 * 2)).map { sin(Float($0) * 0.003125) * 0.25 }
        let pump = Task { try await branch.pumpAwaitingWriter(.pcm(samples)) }
        await fulfillment(of: [entered], timeout: 3)
        let original = try XCTUnwrap(branch.pendingEmissionIdentity)
        branch.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(gate.usage.count, 1)
        XCTAssertEqual(branch.pendingEmissionIdentity, original)
        XCTAssertNil(writer.terminalReceipt)
        native.completeAsyncCancellation(returnSuccess: true)
        do { _ = try await pump.value; XCTFail("取消不得提交 emission") }
        catch is CancellationError {}
        XCTAssertEqual(gate.usage.count, 0)
        XCTAssertNil(branch.pendingEmissionIdentity)
        XCTAssertNil(branch.firstCommittedEmissionIdentity)
        XCTAssertEqual(writer.terminalReceipt?.inputCount, 0)
        XCTAssertEqual(native.appendCount, 1)
    }

#if DEBUG
    func testCompressedLive384EnvelopeSurvivesPredecessorFinishDeinitAndRejects385th() async throws {
        for kind in [SegmentedFMP4TrackKind.ac3, .eac3] {
            let seed: UInt64 = kind == .ac3 ? 80_200 : 80_300
            let ac3Frame = kind == .ac3 ? try await Task17NativeRetentionFixtures.ac3Frame() : nil
            let eac3Frames = kind == .eac3 ? try Task17NativeRetentionFixtures.eac3Frames() : nil
            let ac3 = kind == .ac3 ? try Task17AC3Harness(seed: seed, fixtureFrame: ac3Frame) : nil
            let eac3 = kind == .eac3 ? try Task17EAC3Harness(seed: seed, fixtureFrames: eac3Frames) : nil
            let semantic = ac3?.coordinator ?? eac3!.coordinator
            func unit(_ index: Int) throws -> CompressedAudioAccessUnit {
                let pts = CMTime(value: Int64(index * 1_536), timescale: 48_000)
                if let ac3 { return try ac3.makeAccessUnit(presentationTimeStamp: pts) }
                return try eac3!.makeSixMemberAccessUnit(presentationBase: pts)
            }
            let firstUnit = try unit(0)
            let format = try Task17NativeRetentionFixtures.audioFormat(for: firstUnit)
            let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
            let factory = AVAssetSegmentedFMP4SystemWriterFactory()
            var first: SegmentedFMP4Writer? = try Task17Fixtures.makeWriter(seed: seed,
                kind: kind, sourceFormatHint: format, boundary: boundary,
                compressedFormatConfiguration: firstUnit.formatConfiguration, factory: factory,
                ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 384), releaseTransfersImmediately: true)
            let weakFirst = TestWeakReference(first)
            let aliases = Task17RetainedNativeInputAliases(capacity: 32)
            defer { aliases.releaseAll() }
            try first!.observeNativeInputAliasesForTesting { aliases.retainReference(to: $0) }
            let binding = first!.binding
            try boundary.registerAudioRendition(binding.renditionIdentity,
                accessUnit: kind == .ac3 ? .ac3(sampleRate: 48_000)
                    : .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536), firstEffectiveStart: .zero)
            try first!.start(at: .zero)
            var oldUnits: [CompressedAudioAccessUnit] = []
            for index in 0..<32 {
                let input = index == 0 ? firstUnit : try unit(index)
                oldUnits.append(input)
                try await first!.appendCompressedAwaitingReadiness(input.writerSubmission, coordinator: semantic,
                    ticket: boundary.issueCompressedAudioAppend(for: input, writerBinding: binding))
            }
            XCTAssertEqual(aliases.count, 32)
            let pending = try unit(32)
            await assertWriterThrowsError(try await first!.appendCompressedAwaitingReadiness(pending.writerSubmission, coordinator: semantic,
                ticket: boundary.issueCompressedAudioAppend(for: pending, writerBinding: binding))) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
            }
            let continuation = try await first!.finishWriterWindow()
            first = nil
            XCTAssertNil(weakFirst.value)
            XCTAssertEqual(semantic.liveCompressedWriterSubmissionCount, 32)
            let nextBinding = Task17Fixtures.rolloverBinding(from: binding, writerIdentity: .init(rawValue: seed + 1))
            let nextFactory = Task17FakeSystemWriterFactory()
            let next = try Task17Fixtures.makeWriter(seed: seed + 1, kind: kind,
                writerBinding: nextBinding, sourceFormatHint: format, boundary: boundary,
                compressedFormatConfiguration: firstUnit.formatConfiguration, factory: nextFactory,
                ownershipLimits: .init(rolloverThreshold: 383, hardCapacity: 384),
                writerWindowContinuation: continuation, releaseTransfersImmediately: true)
            try next.start(at: .zero)
            for index in 32..<384 {
                let input = index == 32 ? pending : try unit(index)
                try next.appendCompressed(input.writerSubmission, coordinator: semantic,
                    ticket: boundary.issueCompressedAudioAppend(for: input, writerBinding: nextBinding))
            }
            XCTAssertEqual(semantic.liveCompressedWriterSubmissionCount, 384)
            XCTAssertEqual(next.usage.liveInputCount, 384, "predecessor aliases share the successor input domain")
            XCTAssertEqual(semantic.claimedCompressedWriterSubmissionCount, 384)
            XCTAssertEqual(AudioServiceRegistryCapacity.authoritativeAdmittedProofs, 3_472)
            let rejected = try unit(384)
            let rejectedTicket = try boundary.issueCompressedAudioAppend(for: rejected, writerBinding: nextBinding)
            let before = boundary.usage
            XCTAssertThrowsError(try next.appendCompressed(rejected.writerSubmission, coordinator: semantic,
                ticket: rejectedTicket)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
            }
            XCTAssertEqual(nextFactory.lastWriter?.appendCount, 352)
            XCTAssertEqual(semantic.liveCompressedWriterSubmissionCount, 384)
            XCTAssertEqual(boundary.usage, before)
            XCTAssertNil(rejectedTicket.committedBoundary)
            XCTAssertNil(next.terminalReceipt)
            XCTAssertEqual(aliases.count, 32)
            aliases.releaseAll()
            XCTAssertEqual(semantic.liveCompressedWriterSubmissionCount, 352)
            for old in oldUnits {
                let leases = try old.aggregationProof?.orderedAggregationLeaseIdentities.values
                    ?? [try XCTUnwrap(old.directLeaseIdentity)]
                XCTAssertEqual(leases.count, kind == .ac3 ? 1 : 6)
                for lease in leases { XCTAssertNil(semantic.branchLeaseState(lease)) }
                XCTAssertEqual(old.confirmWriterInputLastUse(using: semantic), 0)
            }
            try next.appendCompressed(rejected.writerSubmission, coordinator: semantic,
                ticket: boundary.issueCompressedAudioAppend(for: rejected, writerBinding: nextBinding))
            XCTAssertEqual(semantic.liveCompressedWriterSubmissionCount, 353)
            _ = next.cancel()
            XCTAssertEqual(semantic.liveCompressedWriterSubmissionCount, 0)
            XCTAssertEqual(semantic.claimedCompressedWriterSubmissionCount, 385)
        }
    }
#endif

    func testValidAC3SubmissionReleasesAtLastNativeAliasBeforeWriterTerminal() async throws {
        let harness = try Task17AC3Harness(seed: 800)
        let accessUnit = try harness.makeAccessUnit(presentationTimeStamp: .zero)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 800,
            kind: .ac3,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: accessUnit),
            compressedFormatConfiguration: accessUnit.formatConfiguration,
            factory: factory
        )
        try writer.start(at: .zero)
        try writer.appendCompressed(
            accessUnit.writerSubmission,
            coordinator: harness.coordinator,
            ticket: try Task17Fixtures.compressedTicket(accessUnit: accessUnit, writer: writer)
        )
        XCTAssertEqual(factory.lastWriter?.appendCount, 1)
        XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 1)
        XCTAssertEqual(
            harness.coordinator.branchLeaseState(try XCTUnwrap(accessUnit.directLeaseIdentity)),
            .transferred(.compressedAccessUnit(try XCTUnwrap(accessUnit.directBundleIdentity)))
        )

        let native = try XCTUnwrap(factory.lastWriter)
        var alias: CMBlockBuffer? = try native.makeInputBlockAlias(at: 0)
        native.releaseInputSamples()
        XCTAssertEqual(harness.coordinator.liveCompressedWriterSubmissionCount, 1)
        XCTAssertEqual(writer.usage.liveInputCount, 1)
        XCTAssertNotNil(alias)
        alias = nil
        XCTAssertEqual(harness.coordinator.liveCompressedWriterSubmissionCount, 0)
        XCTAssertEqual(writer.usage.liveInputCount, 0)
        XCTAssertNil(writer.terminalReceipt)
        let receipt = try await writer.finish()
        XCTAssertEqual(receipt.terminalReason, .finished)
        XCTAssertNil(
            harness.coordinator.branchLeaseState(try XCTUnwrap(accessUnit.directLeaseIdentity)),
            "已完成的退役 proof 应移出有界注册表"
        )
        XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), 0)
    }

    func testCompressedExpectedIdentityMutationsAppendNothingAndKeepTransferredLease() throws {
        let harness = try Task17AC3Harness(seed: 900)
        let accessUnit = try harness.makeAccessUnit(presentationTimeStamp: .zero)
        let lease = try XCTUnwrap(accessUnit.directLeaseIdentity)
        let bundle = try XCTUnwrap(accessUnit.directBundleIdentity)
        let wrongConfiguration = CompressedAudioFormatConfiguration.eac3(
            try EAC3CompressedAudioConfiguration(
                sampleRate: 48_000,
                bsid: 16,
                bsmod: 0,
                audioCodingMode: 2,
                hasLFE: false,
                asvc: false,
                maximumDataRateKbps: 6_144
            )
        )
        let mutatedAdmissions = Task17Fixtures.mutatedDirectAdmissions(seed: 900)
        var variants: [CompressedAudioWriterSubmission] = []
        variants.append(CompressedAudioWriterSubmission(
            accessUnit: accessUnit,
            bundleIdentity: accessUnit.writerSubmission.bundleIdentity,
            admissionIdentity: mutatedAdmissions[0],
            payloadIdentity: accessUnit.payloadIdentity,
            payloadRange: accessUnit.payloadRange,
            payloadDigest: accessUnit.payloadDigest,
            formatConfiguration: accessUnit.formatConfiguration
        ))
        variants.append(CompressedAudioWriterSubmission(
            accessUnit: accessUnit,
            bundleIdentity: accessUnit.writerSubmission.bundleIdentity,
            admissionIdentity: accessUnit.admissionIdentity,
            payloadIdentity: .eac3(.init(rawValue: 1), EAC3OutputBackingOwnerIdentity()),
            payloadRange: accessUnit.payloadRange,
            payloadDigest: accessUnit.payloadDigest,
            formatConfiguration: accessUnit.formatConfiguration
        ))
        variants.append(CompressedAudioWriterSubmission(
            accessUnit: accessUnit,
            bundleIdentity: accessUnit.writerSubmission.bundleIdentity,
            admissionIdentity: accessUnit.admissionIdentity,
            payloadIdentity: accessUnit.payloadIdentity,
            payloadRange: AudioServiceByteRange(offset: 0, length: accessUnit.payloadRange.length - 1)!,
            payloadDigest: accessUnit.payloadDigest,
            formatConfiguration: accessUnit.formatConfiguration
        ))
        variants.append(CompressedAudioWriterSubmission(
            accessUnit: accessUnit,
            bundleIdentity: accessUnit.writerSubmission.bundleIdentity,
            admissionIdentity: accessUnit.admissionIdentity,
            payloadIdentity: accessUnit.payloadIdentity,
            payloadRange: accessUnit.payloadRange,
            payloadDigest: .zero,
            formatConfiguration: accessUnit.formatConfiguration
        ))
        variants.append(CompressedAudioWriterSubmission(
            accessUnit: accessUnit,
            bundleIdentity: accessUnit.writerSubmission.bundleIdentity,
            admissionIdentity: accessUnit.admissionIdentity,
            payloadIdentity: accessUnit.payloadIdentity,
            payloadRange: accessUnit.payloadRange,
            payloadDigest: accessUnit.payloadDigest,
            formatConfiguration: wrongConfiguration
        ))

        for (offset, variant) in variants.enumerated() {
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(910 + offset),
                kind: .ac3,
                sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: accessUnit),
                compressedFormatConfiguration: accessUnit.formatConfiguration,
                factory: factory
            )
            try writer.start(at: .zero)
            XCTAssertThrowsError(try writer.appendCompressed(
                variant,
                coordinator: harness.coordinator,
                ticket: try Task17Fixtures.compressedTicket(accessUnit: accessUnit, writer: writer)
            )) { error in
                XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .compressedIdentityMismatch)
            }
            XCTAssertEqual(factory.lastWriter?.appendCount, 0)
            XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 0)
            XCTAssertEqual(
                harness.coordinator.branchLeaseState(lease),
                .transferred(.compressedAccessUnit(bundle))
            )
            _ = writer.cancel()
        }
    }

    func testValidAggregatedEAC3SubmissionRetainsSixClaimsPastTerminalUntilLastAlias() async throws {
        let harness = try Task17EAC3Harness(seed: 1_200)
        let accessUnit = try harness.makeSixMemberAccessUnit()
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_200,
            kind: .eac3,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: accessUnit),
            compressedFormatConfiguration: accessUnit.formatConfiguration,
            factory: factory
        )
        try writer.start(at: .zero)
        try writer.appendCompressed(
            accessUnit.writerSubmission,
            coordinator: harness.coordinator,
            ticket: try Task17Fixtures.compressedTicket(accessUnit: accessUnit, writer: writer)
        )
        XCTAssertEqual(factory.lastWriter?.appendCount, 1)
        XCTAssertEqual(harness.states, Array(repeating: .transferred(
            .eac3AccessUnit(try XCTUnwrap(accessUnit.eac3BundleIdentity))
        ), count: 6))

        var alias: CMBlockBuffer? = try XCTUnwrap(factory.lastWriter).makeInputBlockAlias(at: 0)
        _ = try await writer.finish()
        XCTAssertEqual(harness.coordinator.liveCompressedWriterSubmissionCount, 1)
        XCTAssertEqual(writer.usage.liveInputCount, 1)
        XCTAssertNotNil(alias)
        alias = nil
        XCTAssertEqual(harness.coordinator.liveCompressedWriterSubmissionCount, 0)
        XCTAssertEqual(writer.usage.liveInputCount, 0)
        XCTAssertEqual(harness.states, Array<AudioServiceBranchLeaseState?>(repeating: nil, count: 6),
                       "六个已完成的退役 proof 均应移出有界注册表")
        XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), 0)
    }

    func testAACEndpointSameBufferAndMultiBufferReceiptsUseCheckedMapping() async throws {
        for (index, realFrameCount) in [128, 8_192].enumerated() {
            let epoch = try await Task17AACEndpointFixtures.realEpoch(
                realFrameCount: realFrameCount)
            if realFrameCount == 128 {
                XCTAssertEqual(epoch.buffers.count, 1,
                               "短流必须真实覆盖首尾 trim 共用一个 buffer")
                XCTAssertGreaterThan(epoch.leadingFrames, 0)
                XCTAssertGreaterThan(epoch.trailingFrames, 0)
            } else {
                XCTAssertGreaterThan(epoch.buffers.count, 1,
                                     "完整流必须真实覆盖多个 buffer")
            }
            let fixture = try await Task17AACEndpointFixtures.finished(
                seed: UInt64(1_400 + index), epoch: epoch)
            let receipt = try fixture.writer.makeAACEffectiveEndpointReceipt(
                epoch: fixture.epoch,
                initializationObject: fixture.initialization,
                mediaObjects: fixture.media)
            let expectedInputPhysical = try ExactMediaTime(
                CMSampleBufferGetPresentationTimeStamp(fixture.epoch.buffers[0]))
            let writtenPhysical = try ExactMediaTime(try XCTUnwrap(
                fixture.media.first?.report.earliestPresentationTimeStamp))
            let writtenEffective = try writtenPhysical.adding(ExactMediaTime(
                value: Int64(epoch.leadingFrames), timescale: 48_000))
            XCTAssertEqual(receipt.inputEffectiveBase, ExactMediaTime(value: 10, timescale: 1))
            XCTAssertEqual(receipt.inputPhysicalBase, expectedInputPhysical)
            XCTAssertEqual(receipt.writtenPhysicalBase, writtenPhysical)
            XCTAssertEqual(receipt.writtenEffectiveBase, writtenEffective)
            XCTAssertEqual(
                receipt.timelineOffset,
                try writtenPhysical.subtracting(expectedInputPhysical))
            XCTAssertEqual(receipt.realSampleCount, Int64(realFrameCount))
            XCTAssertEqual(receipt.totalDecodedFrames, Int64(epoch.totalDecodedFrames))
            XCTAssertEqual(receipt.leadingFrames, Int64(epoch.leadingFrames))
            XCTAssertEqual(receipt.trailingFrames, Int64(epoch.trailingFrames))
            XCTAssertEqual(
                receipt.trailingFrames,
                receipt.totalDecodedFrames - receipt.leadingFrames - receipt.realSampleCount
            )
            XCTAssertEqual(receipt.inputEvidenceCount, epoch.buffers.count)
            XCTAssertEqual(receipt.mappingReportIdentity, fixture.media[0].report.identity)
            XCTAssertEqual(
                receipt.lastEffectiveEnd,
                try writtenEffective.adding(ExactMediaTime(
                    value: Int64(realFrameCount), timescale: 48_000)))
            XCTAssertEqual(receipt.terminalPhysicalEnd,
                           try writtenPhysical.adding(ExactMediaTime(
                            value: Int64(epoch.totalDecodedFrames), timescale: 48_000)))
        }
    }

    func testAACEndpointRejectsTrimAndArithmeticMutationMatrix() async throws {
        let epoch = try await Task17AACEndpointFixtures.realEpoch()
        XCTAssertGreaterThan(epoch.buffers.count, 1)
        XCTAssertGreaterThan(epoch.trailingFrames, 0)
        for mutation in 0..<3 {
            let fixture = try await Task17AACEndpointFixtures.finished(
                seed: UInt64(1_500 + mutation), epoch: epoch)
            let supplied: AACEncodedEpoch
            switch mutation {
            case 0:
                supplied = Task17AACEndpointFixtures.replacingCounts(
                    fixture.epoch, real: fixture.epoch.realSampleCount + 1)
            case 1:
                CMRemoveAttachment(try XCTUnwrap(fixture.epoch.buffers.last),
                                   key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
                supplied = fixture.epoch
            default:
                Task17Fixtures.setTrim(fixture.epoch.buffers[0],
                    key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, samples: 1)
                supplied = fixture.epoch
            }
            XCTAssertThrowsError(try fixture.writer.makeAACEffectiveEndpointReceipt(
                epoch: supplied,
                initializationObject: fixture.initialization,
                mediaObjects: fixture.media)) { error in
                XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
            }
        }
    }

    func testAACEndpointRejectsInputOrCallbackIdentityReplacement() async throws {
        let epoch = try await Task17AACEndpointFixtures.realEpoch()
        let replacedInput = try await Task17AACEndpointFixtures.finished(seed: 1_600, epoch: epoch)
        let replacementEpoch = try await Task17AACEndpointFixtures.realEpoch()
        XCTAssertNotEqual(replacementEpoch.identity, epoch.identity)
        XCTAssertThrowsError(try replacedInput.writer.makeAACEffectiveEndpointReceipt(
            epoch: replacementEpoch,
            initializationObject: replacedInput.initialization,
            mediaObjects: replacedInput.media)) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
        }

        let replacedCallback = try await Task17AACEndpointFixtures.finished(seed: 1_601, epoch: epoch)
        let replacementObject = try Task17Fixtures.sealedObject(
            binding: Task17Fixtures.binding(seed: 1_699),
            kind: .media,
            logicalSequence: 0,
            bytes: Data([9, 9, 9]))
        XCTAssertThrowsError(try replacedCallback.writer.makeAACEffectiveEndpointReceipt(
            epoch: replacedCallback.epoch,
            initializationObject: replacedCallback.initialization,
            mediaObjects: [replacementObject])) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
        }

        let accepted = try await Task17AACEndpointFixtures.finished(seed: 1_610, epoch: epoch)
        let receipt = try accepted.writer.makeAACEffectiveEndpointReceipt(
            epoch: accepted.epoch,
            initializationObject: accepted.initialization,
            mediaObjects: accepted.media)
        XCTAssertThrowsError(try accepted.writer.makeAACEffectiveEndpointReceipt(
            epoch: accepted.epoch,
            initializationObject: accepted.initialization,
            mediaObjects: accepted.media)) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
        }
        XCTAssertEqual(receipt.writerReceiptIdentity, accepted.writer.terminalReceipt?.identity)
        XCTAssertEqual(accepted.writer.aacTerminalBinding?.endpointAuthority?.receipt,
                       receipt)
    }

    func testAACBatchLifetimeCountDoesNotConsumeLiveInputCapacity() async throws {
        for awaitsReadiness in [false, true] {
            let complete = try Task17Fixtures.aacEpoch(bufferCount: 3)
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeWriter(
                seed: awaitsReadiness ? 1_612 : 1_611, kind: .aac,
                sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(complete.buffers[0])),
                factory: factory, ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 2),
                releaseTransfersImmediately: true)
            defer { _ = writer.cancel() }
            let boundary = try Task17Fixtures.aacCoordinator(epoch: complete, writer: writer)
            try writer.start(at: CMTime(value: 10, timescale: 1))
            let native = try XCTUnwrap(factory.lastWriter)
            func append(_ epoch: AACEncodedEpoch) async throws {
                if awaitsReadiness {
                    try await writer.appendAACEncodedEpochAwaitingReadiness(epoch, coordinator: boundary)
                } else {
                    try writer.appendAACEncodedEpoch(epoch, coordinator: boundary)
                }
            }

            // Each submitted batch is still bounded before any preview or native append.
            let beforeOversizedBatch = writer.usage
            await assertWriterThrowsError(try await append(complete)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .inputEvidenceCapacityExceeded)
            }
            XCTAssertEqual(writer.usage, beforeOversizedBatch)
            XCTAssertEqual(native.appendCount, 0)

            try await append(Task17TerminalAACChunk.make(complete, range: 0..<1))
            var alias: CMBlockBuffer? = try native.makeInputBlockAlias(at: 0)
            native.releaseInputSamples()
            XCTAssertEqual(writer.usage.liveInputCount, 1, "The last native alias keeps its real charge")
            try await append(Task17TerminalAACChunk.make(complete, range: 1..<2))
            XCTAssertEqual(writer.usage.liveInputCount, 2)

            let last = Task17TerminalAACChunk.make(complete, range: 2..<3)
            let beforeFullAdmission = writer.usage
            let boundaryBeforeRejection = boundary.usage
            await assertWriterThrowsError(try await append(last)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
            }
            XCTAssertEqual(writer.usage, beforeFullAdmission)
            XCTAssertEqual(boundary.usage, boundaryBeforeRejection)
            XCTAssertEqual(native.appendCount, 2)
            XCTAssertNil(writer.terminalReceipt)

            // Only the second sample loses its last owner. The first alias stays paid.
            native.releaseInputSamples()
            XCTAssertEqual(writer.usage.liveInputCount, 1)
            try await append(last)
            XCTAssertEqual(writer.usage.liveInputCount, 2)
            XCTAssertEqual(writer.usage.inputAllocationCount, 3)
            XCTAssertEqual(writer.usage.inputReleaseCount, 1)
            XCTAssertEqual(writer.usage.segmentEvidenceCount, 3)
            XCTAssertEqual(factory.configurations.count, 1)
            await assertWriterThrowsError(try await writer.finish()) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .systemFailure,
                    "Synthetic AAC callbacks cannot acquire native publication authority")
            }
            let terminal = try XCTUnwrap(writer.terminalReceipt)
            XCTAssertEqual(terminal.terminalReason, .failed)
            XCTAssertEqual(terminal.inputCount, 3, "Cumulative accounting may exceed live capacity")
            XCTAssertEqual(writer.usage.segmentEvidenceCount, 0)
            XCTAssertEqual(writer.usage.liveInputCount, 1)
            XCTAssertNotNil(alias)
            alias = nil
            XCTAssertEqual(writer.usage.liveInputCount, 0)
            XCTAssertEqual(writer.usage.inputReleaseCount, 3)
        }
    }

    func testAACEncoderIdentityCannotChangeWithinWriterAndSameIdentityChunksSealEndpoint()
        async throws {
        let complete = try await Task17AACEndpointFixtures.realEpoch()
        XCTAssertGreaterThan(complete.buffers.count, 1)
        func chunk(_ index: Int, identity: AACEncoderIdentity) -> AACEncodedEpoch {
            let leading = index == 0 ? complete.leadingFrames : 0
            let trailing = index == complete.buffers.count - 1 ? complete.trailingFrames : 0
            let total = CMSampleBufferGetNumSamples(complete.buffers[index]) * 1_024
            return AACEncodedEpoch(
                identity: identity,
                buffers: [complete.buffers[index]],
                realSampleCount: total - leading - trailing,
                totalDecodedFrames: total,
                leadingFrames: leading,
                trailingFrames: trailing,
                actualLeadingPrimeFrames: UInt32(leading),
                actualTrailingPrimeFrames: UInt32(trailing),
                bandwidth: complete.bandwidth,
                packetLease: complete.packetLease,
                formatLease: complete.formatLease,
                outputTimings: complete.outputTimings.isEmpty ? [] : [complete.outputTimings[index]])
        }
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1)))
        let collector = Task17ObjectCollector()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_602,
            kind: .aac,
            sourceFormatHint: try XCTUnwrap(
                CMSampleBufferGetFormatDescription(complete.buffers[0])),
            boundary: boundary,
            collector: collector)
        try boundary.registerAudioRendition(
            writer.binding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: CMTime(value: 10, timescale: 1))
        try writer.start(at: CMTime(value: 10, timescale: 1))
        try await writer.appendAACEncodedEpochAwaitingReadiness(
            chunk(0, identity: complete.identity), coordinator: boundary)

        let foreignIdentity = try await Task17AACEndpointFixtures.realEpoch().identity
        let retainedBeforeRejection = writer.usage.retainedTerminalOwnershipCount
        await assertWriterThrowsError(try await writer.appendAACEncodedEpochAwaitingReadiness(
            chunk(1, identity: foreignIdentity), coordinator: boundary
        )) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure,
                           .aacEndpointMismatch)
        }
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, retainedBeforeRejection,
                       "同 media epoch 不得接纳另一 encoder identity 的输入")
        XCTAssertNil(writer.terminalReceipt)

        for index in 1..<complete.buffers.count {
            try await writer.appendAACEncodedEpochAwaitingReadiness(
                chunk(index, identity: complete.identity), coordinator: boundary)
        }
        _ = try await writer.finish()
        let terminalBinding = try XCTUnwrap(writer.aacTerminalBinding)
        let waiter = Task { try await terminalBinding.awaitEndpointAuthority() }
        let initialization = try XCTUnwrap(
            collector.objects.first { $0.kind == .initialization })
        let authority = try writer.makeAACEffectiveEndpointAuthority(
            epoch: complete,
            initializationObject: initialization,
            mediaObjects: collector.objects.filter { $0.kind == .media })
        let awaitedAuthority = try await waiter.value
        XCTAssertTrue(awaitedAuthority === authority)
        XCTAssertEqual(authority.receipt.inputEvidenceCount, complete.buffers.count)
        XCTAssertEqual(authority.receipt.encoderIdentity, complete.identity)
        XCTAssertEqual(authority.receipt.realSampleCount, 8_192)
        XCTAssertEqual(authority.receipt.totalDecodedFrames, Int64(complete.totalDecodedFrames))
    }

    func testRealIncrementalAACAppendsBeforeEOSAndWriterSealsEncoderReceipt() async throws {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task22-a-real-incremental")
        let calibration = try await calibrator.calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let format = try encoder.incrementalFormatDescription()
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_603,
            kind: .aac,
            sourceFormatHint: format,
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1),
            writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))

        var lastEmission: AACIncrementalEmission?
        for batch in 0..<40 {
            let samples = (0..<(1_024 * 2)).map { index in
                sin(Float(batch * 2_048 + index) * 0.003125) * 0.25
            }
            _ = try encoder.pumpSigned(.pcm(samples)) {
                lastEmission = $0
                _ = try writer.appendAACIncremental($0, coordinator: boundary)
            }
        }
        let preEOSAppendCount = try XCTUnwrap(factory.lastWriter).appendCount
        XCTAssertGreaterThan(preEOSAppendCount, 0,
                             "真实 writer 首次 append 必须早于 EOS")

        let terminal = try encoder.pumpSigned(.endOfStream) {
            _ = try writer.appendAACIncremental($0, coordinator: boundary)
        }
        let final = try XCTUnwrap(terminal.finalReceipt)
        let receipt = try writer.sealAACIncrementalStream(final)
        XCTAssertEqual(receipt.binding, writer.binding)
        XCTAssertEqual(receipt.encoderIdentity, encoder.identity)
        XCTAssertEqual(receipt.inputCount, final.emissionCount)
        XCTAssertEqual(receipt.inputDigest, final.cumulativeDigest)
        XCTAssertThrowsError(try writer.sealAACIncrementalStream(final))
        let appendCountAfterSeal = factory.lastWriter?.appendCount
        XCTAssertThrowsError(try writer.appendAACIncremental(
            try XCTUnwrap(lastEmission), coordinator: boundary))
        XCTAssertEqual(factory.lastWriter?.appendCount, appendCountAfterSeal,
                       "终态后拒绝必须发生在系统 append 之前")
    }

    func testIncrementalAACWriterRejectsDuplicateAndCrossWriterReplay() async throws {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task22-a-mutation")
        let calibration = try await calibrator.calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_604,
            kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(),
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        var first: AACIncrementalEmission?
        for batch in 0..<20 where first == nil {
            let samples = (0..<(1_024 * 2)).map { index in
                sin(Float(batch * 2_048 + index) * 0.00625) * 0.25
            }
            _ = try encoder.pumpSigned(.pcm(samples)) { first = $0 }
        }
        let emission = try XCTUnwrap(first)
        XCTAssertEqual(try writer.appendAACIncremental(
            emission, coordinator: boundary), .appended)
        XCTAssertThrowsError(try writer.appendAACIncremental(
            emission, coordinator: boundary))

        let foreignFactory = Task17FakeSystemWriterFactory()
        let foreignWriter = try Task17Fixtures.makeWriter(
            seed: 1_606,
            kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(),
            factory: foreignFactory)
        let foreignBoundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: foreignWriter)
        try foreignWriter.start(at: CMTime(value: 10, timescale: 1))
        XCTAssertThrowsError(try foreignWriter.appendAACIncremental(
            emission, coordinator: foreignBoundary))
        XCTAssertEqual(foreignFactory.lastWriter?.appendCount, 0,
                       "同一 live emission 不得换 writer 重放")
    }

    func testIncrementalAACSummaryKeepsQueriedPrimeIndependentFromTrim() throws {
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 2)
        let accounting = AACIncrementalStreamAccounting(
            encoderIdentity: epoch.identity,
            inputCount: 2,
            inputDigest: Data(repeating: 0x31, count: 32),
            realSampleCount: 1_280,
            totalDecodedFrames: 2_048,
            leadingFrames: 512,
            trailingFrames: 256
        )
        let summary = AACStreamSummary(
            identity: epoch.identity,
            realSampleCount: 1_280,
            totalDecodedFrames: 2_048,
            leadingFrames: 512,
            trailingFrames: 256,
            actualLeadingPrimeFrames: 2_112,
            actualTrailingPrimeFrames: 0,
            maximumRetainedPackets: 3,
            bandwidth: epoch.bandwidth
        )

        XCTAssertTrue(accounting.matches(summary: summary),
                      "queried prime 只记录真实 converter 值，不得替代 L/P")
    }

    func testIncrementalAACFailedSystemAppendDoesNotCommitAccounting() async throws {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task22-a-append-commit")
        let calibration = try await calibrator.calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_607,
            kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(),
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        var first: AACIncrementalEmission?
        for batch in 0..<20 where first == nil {
            let samples = (0..<(1_024 * 2)).map { index in
                sin(Float(batch * 2_048 + index) * 0.004375) * 0.25
            }
            _ = try encoder.pumpSigned(.pcm(samples)) { first = $0 }
        }
        let emission = try XCTUnwrap(first)
        factory.lastWriter?.rejectNextAppend()

        XCTAssertThrowsError(try writer.appendAACIncremental(
            emission, coordinator: boundary))
        XCTAssertEqual(factory.lastWriter?.appendCount, 1)
        XCTAssertEqual(writer.incrementalAACCommittedInputCount, 0,
                       "系统 append 失败不得提交 snapshot/ordinal/digest")
    }

    func testAACPostAppendRecordFailureAndLegacyBatchSuffixAreTerminal() async throws {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task22-a-post-record")
        let calibration = try await calibrator.calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        var first: AACIncrementalEmission?
        for batch in 0..<20 where first == nil {
            let samples = (0..<(1_024 * 2)).map { index in
                sin(Float(batch * 2_048 + index) * 0.004875) * 0.25
            }
            _ = try encoder.pumpSigned(.pcm(samples)) { first = $0 }
        }
        let emission = try XCTUnwrap(first)
        let incrementalFactory = Task17FakeSystemWriterFactory()
        let incremental = try Task17Fixtures.makeWriter(
            seed: 1_608,
            kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(),
            factory: incrementalFactory,
            recordAppendFailureOrdinal: 1)
        let incrementalBoundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: incremental)
        try incremental.start(at: CMTime(value: 10, timescale: 1))

        XCTAssertThrowsError(try incremental.appendAACIncremental(
            emission, coordinator: incrementalBoundary))
        XCTAssertEqual(incrementalFactory.lastWriter?.appendCount, 1)
        XCTAssertEqual(incremental.incrementalAACCommittedInputCount, 0)
        XCTAssertTrue(incrementalFactory.lastWriter?.isTerminal == true)
        XCTAssertThrowsError(try incremental.appendAACIncremental(
            emission, coordinator: incrementalBoundary))
        XCTAssertEqual(incrementalFactory.lastWriter?.appendCount, 1,
                       "后置记录失败后同一 emission 不得重放")

        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 3)
        let legacyFactory = Task17FakeSystemWriterFactory()
        let legacy = try Task17Fixtures.makeWriter(
            seed: 1_609,
            kind: .aac,
            sourceFormatHint: try XCTUnwrap(
                CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            factory: legacyFactory,
            recordAppendFailureOrdinal: 2)
        let legacyBoundary = try Task17Fixtures.aacCoordinator(
            epoch: epoch, writer: legacy)
        try legacy.start(at: CMTime(value: 10, timescale: 1))
        XCTAssertThrowsError(try legacy.appendAACEncodedEpoch(
            epoch, coordinator: legacyBoundary))
        XCTAssertEqual(legacyFactory.lastWriter?.appendCount, 2)
        XCTAssertTrue(legacyFactory.lastWriter?.isTerminal == true)
        XCTAssertThrowsError(try legacy.appendAACEncodedEpoch(
            epoch, coordinator: legacyBoundary))
        XCTAssertEqual(legacyFactory.lastWriter?.appendCount, 2,
                       "旧 batch 已提交前缀不得由整批 retry 重放")
    }

    func testIncrementalAACFirstEmissionRequiresEffectiveSample() {
        XCTAssertFalse(AACIncrementalStreamAccounting.firstEmissionIsValid(
            decodedFrames: 512, leadingFrames: 512, trailingFrames: 0))
        XCTAssertTrue(AACIncrementalStreamAccounting.firstEmissionIsValid(
            decodedFrames: 1_024, leadingFrames: 512, trailingFrames: 256),
            "合法短流允许首尾 trim 位于同一 buffer")
    }

    func testProductionAACBranchCrossesSixSecondBoundaryWithinPumpAndResumesForcedRollover() async throws {
        for forceRollover in [false, true] {
            let probe = HLSWriterAcceptanceProbe()
            let factory = Task17ObservedNativeSystemWriterFactory(acceptanceProbe: probe)
            let branch = try await exerciseProductionAACBranchRollover(
                forceRollover: forceRollover, probe: probe, factory: factory)
            // The scenario has released every strong branch/writer owner. Observe
            // real last-use callbacks, as in the source-AAC and Dolby native tests;
            // cancellation itself cannot promise this edge for external aliases.
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while (branch.value != nil || factory.liveOwnerCount != 0 || probe.snapshot.liveInputCount != 0)
                    && clock.now < deadline {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(1))))
            }
            let retired = probe.snapshot
            let diagnostic = "HLS_AAC_ROLLOVER_RETIREMENT stage=after-owner-release "
                + "forceRollover=\(forceRollover) windows=\(retired.nativeWriterCount) "
                + "liveOwners=\(factory.liveOwnerCount) probeLive=\(retired.liveInputCount) "
                + "probeBytes=\(retired.liveInputBytes) probeAccepted=\(retired.acceptedInputCount) "
                + "probeReleased=\(retired.releasedInputCount)"
            XCTAssertNil(branch.value, "The branch must release its physical writer; \(diagnostic)")
            XCTAssertEqual(factory.liveOwnerCount, 0,
                "All physical writer wrappers and native adapters must retire; \(diagnostic)")
            XCTAssertEqual(retired.liveInputCount, 0,
                "Native input aliases must retire after all owners release; \(diagnostic)")
            XCTAssertEqual(retired.liveInputBytes, 0, diagnostic)
            XCTAssertEqual(retired.releasedInputCount, retired.acceptedInputCount, diagnostic)
            XCTAssertEqual(retired.evidenceCount, 0, diagnostic)
            XCTAssertEqual(retired.pendingCallbacks, 0, diagnostic)
            print(diagnostic)
        }
    }

    func testCancelledAACBatchKeepsSixteenNativeAliasesChargedUntilTheirLastUse() async throws {
        // Ordinary bounded cancellation coverage: returning a terminal receipt
        // must not counterfeit the independent last-CMBlockBuffer release edge.
        let count = 16
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: count)
        let probe = HLSWriterAcceptanceProbe()
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 80_452, kind: .aac,
            sourceFormatHint: XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            factory: factory, acceptanceProbe: probe)
        let boundary = try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        try await writer.appendAACEncodedEpochAwaitingReadiness(epoch, coordinator: boundary)
        let native = try XCTUnwrap(factory.lastWriter)
        var aliases: [CMBlockBuffer] = try (0..<count).map { try native.makeInputBlockAlias(at: $0) }
        defer { aliases.removeAll() }
        let terminal = await writer.cancelAwaitingCompletion()
        XCTAssertEqual(terminal.terminalReason, .cancelled)
        XCTAssertEqual(terminal.inputCount, count)
        XCTAssertEqual(native.retainedInputSampleCount, 0)
        XCTAssertEqual(writer.usage.liveInputCount, count)
        XCTAssertEqual(writer.usage.inputReleaseCount, 0)
        XCTAssertEqual(probe.snapshot.liveInputCount, count)
        XCTAssertEqual(probe.snapshot.acceptedInputCount, UInt64(count))
        aliases.removeFirst(count - 1)
        XCTAssertEqual(aliases.count, 1)
        XCTAssertEqual(writer.usage.liveInputCount, 1)
        XCTAssertEqual(probe.snapshot.liveInputCount, 1)
        XCTAssertEqual(probe.snapshot.releasedInputCount, UInt64(count - 1))
        aliases.removeAll()
        XCTAssertEqual(writer.usage.liveInputCount, 0)
        XCTAssertEqual(writer.usage.inputReleaseCount, UInt64(count))
        XCTAssertEqual(probe.snapshot.liveInputCount, 0)
        XCTAssertEqual(probe.snapshot.releasedInputCount, probe.snapshot.acceptedInputCount)
        XCTAssertEqual(writer.terminalReceipt, terminal)
    }

    func testAudioBranchRetiresConsumedPumpPrefixWhileKeepingPumpLeaseAndNativeAliases() async throws {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "writer-consumed-pump-prefix")
        let calibration = try await calibrator.calibrate(plan: AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 80_400, kind: .aac,
            sourceFormatHint: encoder.incrementalFormatDescription(), factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let gate = HLSDataPlaneAdmission(capacity: 1,
            maximumBytes: AudioRenditionBranch.maximumPumpOutputBytes)
        let branch = AudioRenditionBranch(encoder: encoder, writer: writer,
            coordinator: boundary, admission: gate)
        let native = try XCTUnwrap(factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let first = expectation(description: "first pending emission")
        native.observeAsyncAppend(entered: { first.fulfill() })
        let pump = Task {
            try await branch.pumpAwaitingWriter(.pcm((0..<(16_384 * 2)).map {
                sin(Float($0) * 0.003125) * 0.25
            }))
        }
        await fulfillment(of: [first], timeout: 5)
        let before = try XCTUnwrap(branch.pendingMemoryUsage)
        let second = expectation(description: "second pending emission")
        native.observeAsyncAppend(entered: { second.fulfill() })
        native.pauseBeforeAsyncAppend(ordinal: 2)
        native.setReadyForMoreMediaData(true)
        await fulfillment(of: [second], timeout: 5)
        native.observeAsyncAppend(entered: {})
        let after = try XCTUnwrap(branch.pendingMemoryUsage)
        XCTAssertLessThan(after.actualFrozenAndMaterializedBytes, before.actualFrozenAndMaterializedBytes,
            "the consumed prefix must leave the batch even while its native sample stays alive")
        XCTAssertEqual(after.reservedBytes, before.reservedBytes)
        XCTAssertEqual(gate.usage.count, 1, "the independent pump lease covers the pending suffix")
        var alias: CMBlockBuffer? = try native.makeInputBlockAlias(at: 0)
        native.releaseInputSamples()
        XCTAssertEqual(writer.usage.liveInputCount, 2, "first alias and second in-flight append")
        XCTAssertNotNil(alias)
        alias = nil
        XCTAssertEqual(writer.usage.liveInputCount, 1)
        native.setReadyForMoreMediaData(true)
        _ = try await pump.value
        XCTAssertNil(branch.pendingMemoryUsage)
        XCTAssertEqual(gate.usage.count, 0)
        await branch.cancelAndAwait()
        XCTAssertEqual(writer.usage.liveInputCount, 0)
    }

    func testAudioBranchAcquiresPumpBudgetBeforeFillAndAppendsBeforeEOS() async throws {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task22-a-branch-admission")
        let calibration = try await calibrator.calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_605,
            kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(),
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let gate = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: AudioRenditionBranch.maximumPumpOutputBytes)
        let blocker = try XCTUnwrap(gate.acquire(
            bytes: AudioRenditionBranch.maximumPumpOutputBytes))
        let branch = AudioRenditionBranch(
            encoder: encoder,
            writer: writer,
            coordinator: boundary,
            admission: gate)
        let samples = (0..<(16_384 * 2)).map { index in
            sin(Float(index) * 0.003125) * 0.25
        }
        let native = try XCTUnwrap(factory.lastWriter)
        let entered = expectation(description: "AAC 原 emission 等待 writer")
        native.observeAsyncAppend(entered: { entered.fulfill() })
        let blockedPump = Task.detached {
            try await branch.pumpAwaitingWriter(.pcm(samples))
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(factory.lastWriter?.appendCount, 0,
                       "没有 pump 预算时不得先 Fill/append")
        XCTAssertNil(encoder.terminalFailure, "暂时背压不得终结 encoder")

        factory.lastWriter?.setReadyForMoreMediaData(false)
        blocker.release()
        await fulfillment(of: [entered], timeout: 3)
        native.observeAsyncAppend(entered: {})
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        XCTAssertEqual(writer.incrementalAACCommittedInputCount, 0,
                       "暂时不可写不得提前提交 snapshot/ordinal/digest")
        XCTAssertEqual(gate.usage.count, 1,
                       "原 signed emission 未提交前必须继续持有 pump lease")
        let pendingMemory = try XCTUnwrap(branch.pendingMemoryUsage)
        XCTAssertGreaterThan(pendingMemory.reservedBytes, 0)
        XCTAssertGreaterThan(pendingMemory.actualFrozenAndMaterializedBytes, 0)
        XCTAssertGreaterThanOrEqual(
            pendingMemory.reservedBytes,
            pendingMemory.actualFrozenAndMaterializedBytes,
            "整泵真实冻结/物化/description charge 必须由 Fill 前预留覆盖")
        let pending = try XCTUnwrap(branch.pendingEmissionIdentity)

        factory.lastWriter?.setReadyForMoreMediaData(true)
        let preEOS = try await blockedPump.value
        XCTAssertFalse(preEOS.waitingForWriter)
        XCTAssertEqual(branch.firstCommittedEmissionIdentity, pending,
                       "重试必须提交原对象，不得重新 Fill")
        XCTAssertTrue(preEOS.needsInput)
        XCTAssertGreaterThan(factory.lastWriter?.appendCount ?? 0, 0)
        let countBeforeUnavailable = factory.lastWriter?.appendCount
        let unavailable = try await branch.pumpAwaitingWriter(.unavailable)
        XCTAssertNil(unavailable.finalReceipt)
        XCTAssertEqual(factory.lastWriter?.appendCount, countBeforeUnavailable)

        let terminal = try await branch.pumpAwaitingWriter(.endOfStream)
        XCTAssertNotNil(terminal.finalReceipt)
        XCTAssertEqual(branch.writerReceipt?.inputCount,
                       terminal.finalReceipt?.emissionCount)
        XCTAssertLessThanOrEqual(
            branch.bufferedEmissionHighWatermark,
            AudioRenditionBranch.maximumEmissionsPerPump)
        XCTAssertEqual(gate.usage, .init(count: 0, bytes: 0, cancelled: false))
    }

    func testAudioBranchHidesPendingEOSReceiptUntilRetryAndCancelRetiresLease() async throws {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task22-a-eos-pending")
        let calibration = try await calibrator.calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_610,
            kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(),
            factory: factory)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: writer)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let gate = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: AACRenditionEncoder.maximumSignedPumpAllocationBytes)
        let branch = AudioRenditionBranch(
            encoder: encoder, writer: writer, coordinator: boundary,
            admission: gate)
        let samples = (0..<(4_096 * 2)).map { index in
            sin(Float(index) * 0.003875) * 0.25
        }
        _ = try branch.pump(.pcm(samples))
        factory.lastWriter?.setReadyForMoreMediaData(false)

        let waiting = try branch.pump(.endOfStream)
        XCTAssertTrue(waiting.waitingForWriter)
        XCTAssertNil(waiting.summary)
        XCTAssertNil(waiting.finalReceipt,
                     "writer 未接纳/封存 EOS 时不得向上泄露 final receipt")
        XCTAssertNil(branch.writerReceipt)
        XCTAssertEqual(gate.usage.count, 1)

        factory.lastWriter?.setReadyForMoreMediaData(true)
        let terminal = try XCTUnwrap(try branch.retryPending())
        XCTAssertNotNil(terminal.summary)
        XCTAssertNotNil(terminal.finalReceipt)
        XCTAssertNotNil(branch.writerReceipt)
        XCTAssertEqual(gate.usage.count, 0)

        let cancelCalibrator = AACPrimingCalibrator()
        let cancelCalibration = try await cancelCalibrator.calibrate(
            plan: try AACCalibrationPlan.build([
                try AACRenditionRequest(
                    layout: RenditionAudioLayout(labels: [.c]),
                    capabilityVersion: "task22-a-cancel-pending")
            ]))
        let cancelEncoder = try XCTUnwrap(cancelCalibration.encoders.first)
        let cancelFactory = Task17FakeSystemWriterFactory()
        let cancelWriter = try Task17Fixtures.makeWriter(
            seed: 1_611,
            kind: .aac,
            sourceFormatHint: try cancelEncoder.incrementalFormatDescription(),
            factory: cancelFactory)
        let cancelBoundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: cancelWriter)
        try cancelWriter.start(at: CMTime(value: 10, timescale: 1))
        let cancelGate = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: AACRenditionEncoder.maximumSignedPumpAllocationBytes)
        let cancelBranch = AudioRenditionBranch(
            encoder: cancelEncoder, writer: cancelWriter,
            coordinator: cancelBoundary, admission: cancelGate)
        cancelFactory.lastWriter?.setReadyForMoreMediaData(false)
        let mono = (0..<16_384).map { sin(Float($0) * 0.004125) * 0.25 }
        XCTAssertTrue(try cancelBranch.pump(.pcm(mono)).waitingForWriter)
        XCTAssertEqual(cancelGate.usage.count, 1)
        cancelBranch.cancel()
        XCTAssertEqual(cancelGate.usage.count, 0)
        XCTAssertNil(try cancelBranch.retryPending())

        let inflightCalibrator = AACPrimingCalibrator()
        let inflightCalibration = try await inflightCalibrator.calibrate(
            plan: try AACCalibrationPlan.build([
                try AACRenditionRequest(
                    layout: RenditionAudioLayout(labels: [.l, .r]),
                    capabilityVersion: "task22-a-cancel-inflight")
            ]))
        let inflightEncoder = try XCTUnwrap(inflightCalibration.encoders.first)
        let inflightFactory = Task17FakeSystemWriterFactory(blocksAppend: true)
        let inflightWriter = try Task17Fixtures.makeWriter(
            seed: 1_612,
            kind: .aac,
            sourceFormatHint: try inflightEncoder.incrementalFormatDescription(),
            factory: inflightFactory)
        let inflightBoundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: inflightWriter)
        try inflightWriter.start(at: CMTime(value: 10, timescale: 1))
        let inflightGate = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: AACRenditionEncoder.maximumSignedPumpAllocationBytes)
        let inflightBranch = AudioRenditionBranch(
            encoder: inflightEncoder, writer: inflightWriter,
            coordinator: inflightBoundary, admission: inflightGate)
        let stereo = (0..<(16_384 * 2)).map {
            sin(Float($0) * 0.004625) * 0.25
        }
        let inflightPump = Task.detached { try inflightBranch.pump(.pcm(stereo)) }
        XCTAssertEqual(inflightFactory.lastWriter?.waitUntilAppendEntered(
            timeout: .now() + 2), .success)
        let inflightCancel = Task.detached { inflightBranch.cancel() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(inflightGate.usage.count, 1,
                       "真实 append 在途时 cancel 不得提前归还尾 lease")
        inflightFactory.lastWriter?.releaseBlockedAppend()
        _ = try await inflightPump.value
        await inflightCancel.value
        XCTAssertEqual(inflightGate.usage.count, 0)
    }

    func testAACTerminalBindingEndsExistingAndFutureWaitersOnCancelOrFailure()
        async throws {
        enum TerminalCase: Equatable {
            case cancel
            case failure
        }
        func joinBounded(
            _ task: Task<Result<AACEffectiveEndpointAuthority, Error>, Never>
        ) async -> (settledBeforeCancellation: Bool,
                    result: Result<AACEffectiveEndpointAuthority, Error>) {
            let settledBeforeCancellation = await withTaskGroup(
                of: Bool.self,
                returning: Bool.self
            ) { group in
                group.addTask {
                    _ = await task.value
                    return true
                }
                group.addTask {
                    do {
                        try await Task.sleep(for: .seconds(2))
                        return false
                    } catch {
                        return false
                    }
                }
                let settled = await group.next() ?? false
                if !settled { task.cancel() }
                group.cancelAll()
                return settled
            }
            return (settledBeforeCancellation, await task.value)
        }
        func boundedAwait(
            _ binding: AACWriterTerminalBinding
        ) async -> (settledBeforeCancellation: Bool,
                    result: Result<AACEffectiveEndpointAuthority, Error>) {
            let task = Task { () -> Result<AACEffectiveEndpointAuthority, Error> in
                let result: Result<AACEffectiveEndpointAuthority, Error>
                do {
                    result = .success(try await binding.awaitEndpointAuthority())
                } catch {
                    result = .failure(error)
                }
                return result
            }
            return await joinBounded(task)
        }

        for (offset, terminalCase) in [TerminalCase.cancel, .failure].enumerated() {
            let factory = Task17FakeSystemWriterFactory(
                failurePoint: terminalCase == .failure ? .start : nil)
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(1_610 + offset), kind: .aac, factory: factory)
            let binding = try XCTUnwrap(writer.aacTerminalBinding)
            let entered = Task17LockedBool()
            let existing = Task { () -> Result<AACEffectiveEndpointAuthority, Error> in
                entered.setTrue()
                do {
                    return .success(try await binding.awaitEndpointAuthority())
                } catch {
                    return .failure(error)
                }
            }
            while !entered.value { await Task.yield() }
            await Task.yield()
            switch terminalCase {
            case .cancel:
                XCTAssertEqual(writer.cancel().terminalReason, .cancelled)
            case .failure:
                XCTAssertThrowsError(try writer.start(at: .zero))
                XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
            }

            let existingOutcome = await joinBounded(existing)
            XCTAssertTrue(existingOutcome.settledBeforeCancellation,
                          "writer 终态必须结束已经登记的 endpoint waiter")
            let future = await boundedAwait(binding)
            XCTAssertTrue(future.settledBeforeCancellation,
                          "writer 终态必须立即拒绝未来 endpoint waiter")
            for result in [existingOutcome.result, future.result] {
                guard case let .failure(error) = result else {
                    return XCTFail("失败/取消的 writer 不得签发 endpoint authority")
                }
                switch terminalCase {
                case .cancel:
                    XCTAssertTrue(error is CancellationError)
                case .failure:
                    XCTAssertEqual(error as? SegmentedFMP4WriterFailure,
                                   .systemFailure)
                }
            }
        }
    }

    func testAACAuthorityValidationFailureEndsExistingAndFutureWaiters()
        async throws {
        func joinBounded(
            _ task: Task<Result<AACEffectiveEndpointAuthority, Error>, Never>
        ) async -> (settled: Bool,
                    result: Result<AACEffectiveEndpointAuthority, Error>) {
            let settled = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
                group.addTask {
                    _ = await task.value
                    return true
                }
                group.addTask {
                    do { try await Task.sleep(for: .seconds(2)) } catch {}
                    return false
                }
                let settled = await group.next() ?? false
                if !settled { task.cancel() }
                group.cancelAll()
                return settled
            }
            return (settled, await task.value)
        }

        let epoch = try await Task17Fixtures.realAACEncodedEpoch()
        let collector = Task17ObjectCollector()
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_620,
            kind: .aac,
            sourceFormatHint: try XCTUnwrap(
                CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            collector: collector)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        try await writer.appendAACEncodedEpochAwaitingReadiness(
            epoch,
            coordinator: try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer))
        _ = try await writer.finish()

        let binding = try XCTUnwrap(writer.aacTerminalBinding)
        let entered = Task17LockedBool()
        let existing = Task { () -> Result<AACEffectiveEndpointAuthority, Error> in
            entered.setTrue()
            do { return .success(try await binding.awaitEndpointAuthority()) }
            catch { return .failure(error) }
        }
        while !entered.value { await Task.yield() }
        await Task.yield()

        let initialization = try XCTUnwrap(
            collector.objects.first { $0.kind == .initialization })
        XCTAssertThrowsError(try writer.makeAACEffectiveEndpointAuthority(
            epoch: epoch,
            initializationObject: initialization,
            mediaObjects: [initialization]
        )) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure,
                           .aacEndpointMismatch)
        }

        let existingOutcome = await joinBounded(existing)
        let futureOutcome = await joinBounded(Task {
            do { return .success(try await binding.awaitEndpointAuthority()) }
            catch { return .failure(error) }
        })
        XCTAssertTrue(existingOutcome.settled,
                      "receipt/object 不可恢复失败必须结束已登记 waiter")
        XCTAssertTrue(futureOutcome.settled,
                      "receipt/object 不可恢复失败必须立即拒绝未来 waiter")
        for result in [existingOutcome.result, futureOutcome.result] {
            guard case let .failure(error) = result else {
                return XCTFail("validation failure 不得签发 endpoint authority")
            }
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure,
                           .aacEndpointMismatch)
        }
        XCTAssertNil(binding.endpointAuthority)
    }

    func testAACAuthorityClaimAndBindingTerminalSettleAtomicallyAcrossFailureAndConcurrency()
        async throws {
        typealias Fixture = (
            writer: SegmentedFMP4Writer,
            epoch: AACEncodedEpoch,
            initialization: SealedMediaObject,
            media: [SealedMediaObject]
        )
        func makeFinishedFixture(seed: UInt64) async throws -> Fixture {
            let epoch = try await Task17Fixtures.realAACEncodedEpoch()
            let collector = Task17ObjectCollector()
            let writer = try Task17Fixtures.makeWriter(
                seed: seed,
                kind: .aac,
                sourceFormatHint: try XCTUnwrap(
                    CMSampleBufferGetFormatDescription(epoch.buffers[0])),
                collector: collector)
            try writer.start(at: CMTime(value: 10, timescale: 1))
            try await writer.appendAACEncodedEpochAwaitingReadiness(
                epoch,
                coordinator: try Task17Fixtures.aacCoordinator(
                    epoch: epoch, writer: writer))
            _ = try await writer.finish()
            return (
                writer,
                epoch,
                try XCTUnwrap(collector.objects.first { $0.kind == .initialization }),
                collector.objects.filter { $0.kind == .media }
            )
        }

        // 审查复现：首个不可恢复的 sealed-object 错误必须把 claim 与 binding
        // 一起结算为 failure；随后正确参数只能取得同一失败，不能先 claim 再在
        // seal() 上触发 precondition。
        let rejected = try await makeFinishedFixture(seed: 1_621)
        let rejectedBinding = try XCTUnwrap(rejected.writer.aacTerminalBinding)
        XCTAssertThrowsError(try rejected.writer.makeAACEffectiveEndpointAuthority(
            epoch: rejected.epoch,
            initializationObject: rejected.initialization,
            mediaObjects: [rejected.initialization]
        )) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
        }
        XCTAssertThrowsError(try rejected.writer.makeAACEffectiveEndpointAuthority(
            epoch: rejected.epoch,
            initializationObject: rejected.initialization,
            mediaObjects: rejected.media
        )) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
        }
        do {
            _ = try await rejectedBinding.awaitEndpointAuthority()
            XCTFail("不可恢复的首个 validation failure 不得被后续正确参数翻转")
        } catch {
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
        }

        // 两个并发正确调用共享 writer lane 的单一 claim：只能有一个 winner；
        // loser 的重复 claim 不能把已成功 seal 的 binding 覆盖成 failure。
        let accepted = try await makeFinishedFixture(seed: 1_622)
        let outcomes = await withTaskGroup(
            of: Result<AACEffectiveEndpointAuthority, Error>.self,
            returning: [Result<AACEffectiveEndpointAuthority, Error>].self
        ) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        return .success(try accepted.writer.makeAACEffectiveEndpointAuthority(
                            epoch: accepted.epoch,
                            initializationObject: accepted.initialization,
                            mediaObjects: accepted.media))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            var values: [Result<AACEffectiveEndpointAuthority, Error>] = []
            for await value in group { values.append(value) }
            return values
        }
        let authorities = outcomes.compactMap { try? $0.get() }
        XCTAssertEqual(authorities.count, 1)
        let winner = try XCTUnwrap(authorities.first)
        let acceptedBinding = try XCTUnwrap(accepted.writer.aacTerminalBinding)
        XCTAssertTrue(acceptedBinding.endpointAuthority === winner)
        let futureAuthority = try await acceptedBinding.awaitEndpointAuthority()
        XCTAssertTrue(futureAuthority === winner,
                      "并发 loser 不得覆盖首个成功 binding 终态")
    }

    func testRealAACWriterProducesRecognizableInitializationAndMediaCallbacks() async throws {
        let request = try AACRenditionRequest(layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "async-real-system-aac")
        let calibrated = try await AACPrimingCalibrator().calibrate(
            plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibrated.encoders.first)
        let collector = Task17ObjectCollector()
        let writer = try Task17Fixtures.makeWriter(seed: 1_900, kind: .aac,
            sourceFormatHint: try encoder.incrementalFormatDescription(), collector: collector)
        let boundary = try Task17Fixtures.aacCoordinator(
            epoch: Task17Fixtures.aacEpoch(bufferCount: 1), writer: writer)
        let branch = AudioRenditionBranch(encoder: encoder, writer: writer, coordinator: boundary)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        _ = try await branch.pumpAwaitingWriter(.pcm((0..<(8_192 * 2)).map {
            sin(Float($0) * 0.003125) * 0.25
        }))
        let final = try await branch.pumpAwaitingWriter(.endOfStream)
        XCTAssertNotNil(final.finalReceipt)
        let receipt = try await writer.finish()
        let initialization = try XCTUnwrap(collector.objects.first { $0.kind == .initialization })
        let media = try XCTUnwrap(collector.objects.first { $0.kind == .media })
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("ftyp", in: initialization.bytes))
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("moov", in: initialization.bytes))
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("moof", in: media.bytes))
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("mdat", in: media.bytes))
        XCTAssertEqual(receipt.initializationCallbackCount, 1)
        XCTAssertGreaterThanOrEqual(receipt.mediaCallbackCount, 1)
        XCTAssertNotNil(media.report.systemReport)
        XCTAssertTrue(try XCTUnwrap(initialization.publicationEvidence).matches(initialization))
        XCTAssertTrue(try XCTUnwrap(media.publicationEvidence).matches(media))
        XCTAssertEqual(media.publicationEvidence?.format.codec, "mp4a.40.2")
        XCTAssertEqual(media.publicationEvidence?.format.channels, 2)
    }

    func testCompressedPreflightRejectsWrongTicketTerminalCapacityAndReadinessBeforeClaim() throws {
        let scenarios: [(UInt64, Task17SystemFailurePoint?, Bool, Bool)] = [
            (2_200, nil, true, false),
            (2_210, nil, false, true),
            (2_220, nil, false, false),
            (2_230, .readiness, false, false),
        ]
        for (seed, failure, wrongTicket, terminal) in scenarios {
            let harness = try Task17AC3Harness(seed: seed)
            let accessUnit = try harness.makeAccessUnit(presentationTimeStamp: .zero)
            let lease = try XCTUnwrap(accessUnit.directLeaseIdentity)
            let bundle = try XCTUnwrap(accessUnit.directBundleIdentity)
            let factory = Task17FakeSystemWriterFactory(failurePoint: failure)
            let limits = seed == 2_220
                ? FMP4WriterLimits(
                    writerSoftSegmentCount: 1,
                    writerHardSegmentCount: 1,
                    writerSoftByteCount: 16,
                    writerHardByteCount: 32
                )
                : .audio
            let writer = try Task17Fixtures.makeWriter(
                seed: seed,
                kind: .ac3,
                sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: accessUnit),
                compressedFormatConfiguration: accessUnit.formatConfiguration,
                factory: factory,
                limits: limits
            )
            try writer.start(at: .zero)
            let boundary = try XCTUnwrap(
                Task17BoundaryRegistry.shared.boundary(for: writer.binding.writerIdentity)
            )
            try boundary.registerAudioRendition(
                writer.binding.renditionIdentity,
                accessUnit: .ac3(sampleRate: 48_000),
                firstEffectiveStart: .zero
            )
            let issuedBinding = wrongTicket
                ? FMP4WriterBinding(
                    outputLifecycleEpoch: writer.binding.outputLifecycleEpoch,
                    itemGeneration: writer.binding.itemGeneration,
                    mediaEpoch: writer.binding.mediaEpoch,
                    publicationParticipantID: writer.binding.publicationParticipantID,
                    renditionIdentity: writer.binding.renditionIdentity,
                    writerIdentity: FMP4WriterIdentity(rawValue: seed + 9_000)
                )
                : writer.binding
            let ticket = try boundary.issueCompressedAudioAppend(
                for: accessUnit,
                writerBinding: issuedBinding
            )
            if terminal { _ = writer.cancel() }

            XCTAssertThrowsError(try writer.appendCompressed(
                accessUnit.writerSubmission,
                coordinator: harness.coordinator,
                ticket: ticket
            ))
            XCTAssertEqual(factory.lastWriter?.appendCount, 0)
            XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 0)
            XCTAssertEqual(
                harness.coordinator.branchLeaseState(lease),
                .transferred(.compressedAccessUnit(bundle))
            )
            _ = writer.cancel()
        }
    }

    func testAACEndpointUsesWriterReportAndRejectsIncompleteReplacedMutatedOrConcurrentClaims() async throws {
        let epoch = try await Task17AACEndpointFixtures.realEpoch()
        XCTAssertGreaterThan(epoch.buffers.count, 1)
        for mutation in 0..<5 {
            let fixture = try await Task17AACEndpointFixtures.finished(
                seed: UInt64(2_500 + mutation), epoch: epoch)
            var suppliedEpoch = fixture.epoch
            var suppliedMedia = fixture.media
            switch mutation {
            case 0:
                suppliedMedia = []
            case 1:
                suppliedMedia += fixture.media
            case 2:
                let first = try XCTUnwrap(fixture.media.first)
                suppliedMedia[0] = SealedMediaObject(
                    binding: fixture.writer.binding,
                    writerIdentity: fixture.writer.binding.writerIdentity,
                    callbackTicket: first.callbackTicket,
                    logicalSequence: first.logicalSequence,
                    kind: .media,
                    sourceBytes: first.bytes as NSData,
                    report: first.report,
                    publicationLease: nil)
            case 3:
                // 保留同一 encoder identity 的合法输入前缀，直接覆盖终态输入遗漏。
                suppliedEpoch = Task17AACEndpointFixtures.prefix(
                    fixture.epoch, bufferCount: fixture.epoch.buffers.count - 1)
            default:
                try Task17Fixtures.shiftOutputPTS(fixture.epoch.buffers[0], by: 1)
            }
            XCTAssertThrowsError(try fixture.writer.makeAACEffectiveEndpointReceipt(
                epoch: suppliedEpoch,
                initializationObject: fixture.initialization,
                mediaObjects: suppliedMedia)) { error in
                XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .aacEndpointMismatch)
            }
        }

        let accepted = try await Task17AACEndpointFixtures.finished(seed: 2_510, epoch: epoch)
        let outcomes = Task17LockedResults()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        let receipt = try accepted.writer.makeAACEffectiveEndpointReceipt(
                            epoch: accepted.epoch,
                            initializationObject: accepted.initialization,
                            mediaObjects: accepted.media)
                        outcomes.append(.success(receipt))
                    } catch {
                        outcomes.append(.failure(error))
                    }
                }
            }
        }
        XCTAssertEqual(outcomes.successCount, 1)
        let receipt = try XCTUnwrap(outcomes.firstSuccess)
        let reportedPhysical = try ExactMediaTime(try XCTUnwrap(
            accepted.media.first?.report.earliestPresentationTimeStamp))
        XCTAssertEqual(receipt.writtenPhysicalBase, reportedPhysical)
        XCTAssertEqual(receipt.writtenEffectiveBase,
                       try reportedPhysical.adding(ExactMediaTime(
                        value: Int64(epoch.leadingFrames), timescale: 48_000)))
        XCTAssertEqual(receipt.callbackEvidenceCount, accepted.media.count + 1)
        XCTAssertEqual(receipt.inputEvidenceCount, epoch.buffers.count)
        XCTAssertEqual(receipt.mappingReportIdentity, accepted.media[0].report.identity)
        XCTAssertEqual(accepted.writer.aacTerminalBinding?.endpointAuthority?.receipt, receipt,
                       "并发重复 claim 不得覆盖成功端点的终态")
    }

    func testCompressedWriterUsesFrozenFormatConfigurationBeforeCompressedAudioClaim() throws {
        let harness = try Task17AC3Harness(seed: 3_200)
        let accessUnit = try harness.makeAccessUnit(presentationTimeStamp: .zero)
        let alternateFrame = AssemblerTestFixtures.syntheticAC3Frame(
            fscod: 0,
            frmsizecod: 22,
            bsmod: 1
        )
        let alternateConfiguration = CompressedAudioFormatConfiguration.ac3(
            try AC3CompressedAudioConfiguration(inspection: AC3FrameInspector.inspect(alternateFrame))
        )
        XCTAssertNotEqual(alternateConfiguration, accessUnit.formatConfiguration)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_200,
            kind: .ac3,
            boundary: boundary,
            sourceFormatHint: Task17Fixtures.audioFormat(
                formatID: kAudioFormatAC3,
                framesPerPacket: 1_536,
                magicCookie: alternateConfiguration.serializedBox
            ),
            compressedFormatConfiguration: alternateConfiguration,
            factory: factory
        )
        try boundary.registerAudioRendition(
            writer.binding.renditionIdentity,
            accessUnit: .ac3(sampleRate: 48_000),
            firstEffectiveStart: .zero
        )
        try writer.start(at: .zero)
        XCTAssertThrowsError(try writer.appendCompressed(
            accessUnit.writerSubmission,
            coordinator: harness.coordinator,
            ticket: try boundary.issueCompressedAudioAppend(
                for: accessUnit,
                writerBinding: writer.binding
            )
        )) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .compressedIdentityMismatch)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 0)
        XCTAssertEqual(
            harness.coordinator.branchLeaseState(try XCTUnwrap(accessUnit.directLeaseIdentity)),
            .transferred(.compressedAccessUnit(try XCTUnwrap(accessUnit.directBundleIdentity)))
        )
        _ = writer.cancel()
    }

    func testAACEndpointDerivesCountsOrderingAndTrimPlacementFromActualBuffers() async throws {
        func replacingCounts(
            _ epoch: AACEncodedEpoch,
            real: Int? = nil,
            total: Int? = nil,
            leading: Int? = nil,
            trailing: Int? = nil
        ) -> AACEncodedEpoch {
            AACEncodedEpoch(
                identity: epoch.identity,
                buffers: epoch.buffers,
                realSampleCount: real ?? epoch.realSampleCount,
                totalDecodedFrames: total ?? epoch.totalDecodedFrames,
                leadingFrames: leading ?? epoch.leadingFrames,
                trailingFrames: trailing ?? epoch.trailingFrames,
                actualLeadingPrimeFrames: epoch.actualLeadingPrimeFrames,
                actualTrailingPrimeFrames: epoch.actualTrailingPrimeFrames,
                bandwidth: epoch.bandwidth,
                packetLease: epoch.packetLease,
                formatLease: epoch.formatLease,
                outputTimings: epoch.outputTimings
            )
        }

        let base = try await Task17AACEndpointFixtures.realEpoch()
        XCTAssertGreaterThan(base.buffers.count, 1)
        let forgedTuples = [
            replacingCounts(base, real: base.realSampleCount + 1),
            replacingCounts(base, total: base.totalDecodedFrames + 1),
            replacingCounts(base, leading: base.leadingFrames + 1),
            replacingCounts(base, trailing: base.trailingFrames + 1),
        ]
        for (offset, epoch) in forgedTuples.enumerated() {
            let boundary = try SegmentBoundaryCoordinator(
                mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1))
            )
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeAuthorizedWriter(
                seed: UInt64(3_300 + offset),
                kind: .aac,
                boundary: boundary,
                sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
                factory: factory
            )
            try boundary.registerAudioRendition(
                writer.binding.renditionIdentity,
                accessUnit: .aac(sampleRate: 48_000),
                firstEffectiveStart: CMTime(value: 10, timescale: 1)
            )
            try writer.start(at: CMTime(value: 10, timescale: 1))
            XCTAssertThrowsError(try writer.appendAACEncodedEpoch(
                epoch,
                coordinator: boundary
            ))
            XCTAssertEqual(factory.lastWriter?.appendCount, 0)
            _ = writer.cancel()
        }

        var malformed: [AACEncodedEpoch] = []
        let nonFirstStart = try Task17AACEndpointFixtures.copyEpoch(base)
        Task17Fixtures.removeTrim(nonFirstStart.buffers[0], key: kCMSampleBufferAttachmentKey_TrimDurationAtStart)
        Task17Fixtures.setTrim(nonFirstStart.buffers[1], key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, samples: 128)
        malformed.append(nonFirstStart)
        let nonLastEnd = try Task17AACEndpointFixtures.copyEpoch(base)
        Task17Fixtures.setTrim(nonLastEnd.buffers[0], key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, samples: 128)
        malformed.append(nonLastEnd)
        let duplicateStart = try Task17AACEndpointFixtures.copyEpoch(base)
        Task17Fixtures.setTrim(duplicateStart.buffers[1], key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, samples: 1)
        malformed.append(duplicateStart)
        let oversizedTrim = try Task17AACEndpointFixtures.copyEpoch(base)
        Task17Fixtures.setTrim(oversizedTrim.buffers[0],
            key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
            samples: CMSampleBufferGetNumSamples(oversizedTrim.buffers[0]) * 1_024 + 1)
        malformed.append(oversizedTrim)
        let discontinuous = try Task17AACEndpointFixtures.copyEpoch(base)
        try Task17Fixtures.shiftOutputPTS(discontinuous.buffers[1], by: 1)
        malformed.append(discontinuous)

        for (offset, epoch) in malformed.enumerated() {
            let boundary = try SegmentBoundaryCoordinator(
                mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1))
            )
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeAuthorizedWriter(
                seed: UInt64(3_310 + offset),
                kind: .aac,
                boundary: boundary,
                sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
                factory: factory
            )
            try boundary.registerAudioRendition(
                writer.binding.renditionIdentity,
                accessUnit: .aac(sampleRate: 48_000),
                firstEffectiveStart: CMTime(value: 10, timescale: 1)
            )
            try writer.start(at: CMTime(value: 10, timescale: 1))
            XCTAssertThrowsError(try writer.appendAACEncodedEpoch(
                epoch,
                coordinator: boundary
            ))
            XCTAssertEqual(factory.lastWriter?.appendCount, 0)
            _ = writer.cancel()
        }

        let legal = try await Task17AACEndpointFixtures.finished(seed: 3_320, epoch: base)
        let endpoint = try legal.writer.makeAACEffectiveEndpointReceipt(
            epoch: legal.epoch,
            initializationObject: legal.initialization,
            mediaObjects: legal.media)
        let decodedFrames = legal.epoch.buffers.reduce(0) {
            $0 + CMSampleBufferGetNumSamples($1) * 1_024
        }
        XCTAssertEqual(endpoint.totalDecodedFrames, Int64(decodedFrames))
        XCTAssertEqual(endpoint.realSampleCount, 8_192)
        XCTAssertEqual(endpoint.leadingFrames, Int64(base.leadingFrames))
        XCTAssertEqual(endpoint.trailingFrames, Int64(base.trailingFrames))
        XCTAssertEqual(endpoint.inputEvidenceCount, base.buffers.count)
    }

    func testCompressedWriterRejectsForeignLifecycleWithOtherwiseIdenticalBinding() throws {
        for kind: SegmentedFMP4TrackKind in [.ac3, .eac3] {
            let seed: UInt64 = kind == .ac3 ? 39_000 : 39_100
            let owner = CompressedAudioBranchOwnerIdentity.audioVideo(
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: seed + 99),
                itemGeneration: .init(rawValue: seed + 1),
                mediaEpoch: .init(rawValue: seed + 2),
                publicationParticipantID: .init(rawValue: seed + 3),
                renditionIdentity: .init(rawValue: seed + 4))
            let unit: CompressedAudioAccessUnit
            let coordinator: AudioServiceSemanticCoordinator
            if kind == .ac3 {
                let harness = try Task17AC3Harness(seed: seed, admission: .directCompressed(
                    owner, branchGeneration: seed + 10, admissionFenceRevision: seed + 11))
                unit = try harness.makeAccessUnit(presentationTimeStamp: .zero)
                coordinator = harness.coordinator
            } else {
                let harness = try Task17EAC3Harness(seed: seed, admission: .eac3Aggregation(
                    owner, branchGeneration: seed + 10, admissionFenceRevision: seed + 11))
                unit = try harness.makeSixMemberAccessUnit()
                coordinator = harness.coordinator
            }
            let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeAuthorizedWriter(seed: seed, kind: kind,
                boundary: boundary, sourceFormatHint: Task17Fixtures.compressedAudioFormat(for: unit),
                compressedFormatConfiguration: unit.formatConfiguration, factory: factory)
            try boundary.registerAudioRendition(writer.binding.renditionIdentity,
                accessUnit: kind == .ac3 ? .ac3(sampleRate: 48_000)
                    : .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536),
                firstEffectiveStart: .zero)
            try writer.start(at: .zero)
            let ticket = try boundary.issueCompressedAudioAppend(for: unit, writerBinding: writer.binding)
            XCTAssertThrowsError(try writer.appendCompressed(unit.writerSubmission,
                coordinator: coordinator, ticket: ticket), "跨 lifecycle 的真实压缩 AU 必须在 append 前拒绝")
            XCTAssertEqual(factory.lastWriter?.appendCount, 0)
            _ = writer.cancel()
        }
    }

    func testAACWriterIssuesSequentialTicketsAcrossBoundaryAndSnapshotFailureLeavesSessionReusable() throws {
        let start = CMTime(value: 10, timescale: 1)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        // 本用例验证输入票据；延后未签名的 fake 媒体回调，结束时由 cancel 归还。
        let factory = Task17FakeSystemWriterFactory(defersMediaCallback: true)
        let legalEpoch = try Task17Fixtures.aacEpoch(bufferCount: 49, outputBase: start)
        let writer = try Task17Fixtures.makeWriter(
            seed: 3_900,
            kind: .aac,
            sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(legalEpoch.buffers[0])),
            boundary: boundary,
            factory: factory
        )
        let coordinator = try Task17Fixtures.aacCoordinator(
            epoch: legalEpoch,
            writer: writer,
            epochStart: start
        )
        try writer.start(at: start)

        let invalidEpoch = Task17Fixtures.replacingAACCounts(
            legalEpoch,
            totalDecodedFrames: legalEpoch.totalDecodedFrames + 1
        )
        XCTAssertThrowsError(try writer.appendAACEncodedEpoch(
            invalidEpoch,
            coordinator: coordinator
        ))
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)

        let fresh = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        try fresh.registerAudioRendition(
            writer.binding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: start
        )
        XCTAssertThrowsError(try writer.appendAACEncodedEpoch(legalEpoch, coordinator: fresh))
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)

        try writer.appendAACEncodedEpoch(legalEpoch, coordinator: coordinator)
        XCTAssertEqual(factory.lastWriter?.appendCount, 49)
        XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 1)
        XCTAssertEqual(writer.cancel().lastLogicalSequence, 1)
    }

    func testAACNthAppendFailureAbortsOnlyUncommittedBoundaryAndRetryStartsAtSameSequence() throws {
        let start = CMTime(value: 10, timescale: 1)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        let failingFactory = Task17FakeSystemWriterFactory(
            defersMediaCallback: true, rejectAppendOrdinal: 48)
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 49, outputBase: start)
        let firstWriter = try Task17Fixtures.makeWriter(
            seed: 4_000,
            kind: .aac,
            sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            boundary: boundary,
            factory: failingFactory
        )
        let coordinator = try Task17Fixtures.aacCoordinator(
            epoch: epoch,
            writer: firstWriter,
            epochStart: start
        )
        try firstWriter.start(at: start)
        XCTAssertThrowsError(try firstWriter.appendAACEncodedEpoch(epoch, coordinator: coordinator))
        XCTAssertEqual(failingFactory.lastWriter?.appendCount, 48)
        XCTAssertEqual(failingFactory.lastWriter?.cancelCount, 1)
        XCTAssertEqual(firstWriter.terminalReceipt?.terminalReason, .failed)
        XCTAssertEqual(firstWriter.terminalReceipt?.lastLogicalSequence, 0)
        XCTAssertEqual(firstWriter.usage.retainedTerminalOwnershipCount, 0)

        let retryWorkspace = AACCalibrationWorkspace()
        let retryEpoch = try Task17Fixtures.aacEpoch(
            buffers: [epoch.buffers[47]],
            workspace: retryWorkspace,
            outputTimings: epoch.outputTimings.isEmpty ? [] : [epoch.outputTimings[47]]
        )
        let retryFactory = Task17FakeSystemWriterFactory()
        let retryBinding = Task17Fixtures.rolloverBinding(
            from: firstWriter.binding,
            writerIdentity: .init(rawValue: 4_099)
        )
        let retryWriter = try Task17Fixtures.makeWriter(
            seed: 4_001,
            kind: .aac,
            writerBinding: retryBinding,
            sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(retryEpoch.buffers[0])),
            boundary: boundary,
            factory: retryFactory
        )
        try retryWriter.start(at: CMTime(value: 11, timescale: 1))
        try retryWriter.appendAACEncodedEpoch(retryEpoch, coordinator: coordinator)
        XCTAssertEqual(retryFactory.lastWriter?.appendCount, 1)
        XCTAssertEqual(retryWriter.cancel().lastLogicalSequence, 1)
    }

    func testCompressedSourceFormatRequiresExactNonemptyDac3AndDec3Bytes() throws {
        let configurations: [(SegmentedFMP4TrackKind, AudioFormatID, CompressedAudioFormatConfiguration)] = [
            (
                .ac3,
                kAudioFormatAC3,
                try .ac3(AC3CompressedAudioConfiguration(
                    inspection: AC3FrameInspector.inspect(
                        AssemblerTestFixtures.syntheticAC3Frame(fscod: 0, frmsizecod: 20, bsmod: 0)
                    )
                ))
            ),
            (
                .eac3,
                kAudioFormatEnhancedAC3,
                try .eac3(EAC3CompressedAudioConfiguration(
                    sampleRate: 48_000,
                    bsid: 16,
                    bsmod: 0,
                    audioCodingMode: 2,
                    hasLFE: false,
                    asvc: false,
                    maximumDataRateKbps: 6_144
                ))
            ),
        ]
        for (offset, entry) in configurations.enumerated() {
            let cookie = entry.2.serializedBox
            XCTAssertFalse(cookie.isEmpty)
            let validFactory = Task17FakeSystemWriterFactory()
            XCTAssertNoThrow(try Task17Fixtures.makeWriter(
                seed: UInt64(4_100 + offset * 10),
                kind: entry.0,
                sourceFormatHint: Task17Fixtures.audioFormat(
                    formatID: entry.1,
                    framesPerPacket: 1_536,
                    magicCookie: cookie
                ),
                compressedFormatConfiguration: entry.2,
                factory: validFactory
            ))
            XCTAssertEqual(validFactory.configurations.count, 1)

            let missingFactory = Task17FakeSystemWriterFactory()
            XCTAssertThrowsError(try Task17Fixtures.makeWriter(
                seed: UInt64(4_101 + offset * 10),
                kind: entry.0,
                sourceFormatHint: Task17Fixtures.audioFormat(
                    formatID: entry.1,
                    framesPerPacket: 1_536,
                    magicCookie: Data()
                ),
                compressedFormatConfiguration: entry.2,
                factory: missingFactory
            ))
            XCTAssertEqual(missingFactory.configurations.count, 0)

            var mutated = cookie
            mutated[mutated.index(before: mutated.endIndex)] ^= 0x01
            let mutatedFactory = Task17FakeSystemWriterFactory()
            XCTAssertThrowsError(try Task17Fixtures.makeWriter(
                seed: UInt64(4_102 + offset * 10),
                kind: entry.0,
                sourceFormatHint: Task17Fixtures.audioFormat(
                    formatID: entry.1,
                    framesPerPacket: 1_536,
                    magicCookie: mutated
                ),
                compressedFormatConfiguration: entry.2,
                factory: mutatedFactory
            ))
            XCTAssertEqual(mutatedFactory.configurations.count, 0)
        }
    }

    func testAACContinuousWriterWindowsCarrySameSignedEmissionAndRejectContinuationReplay()
        async throws {
        let calibration = try await AACPrimingCalibrator().calibrate(plan:
            AACCalibrationPlan.build([try AACRenditionRequest(
                layout: RenditionAudioLayout(labels: [.l, .r]),
                capabilityVersion: "task22-b-window-continuation")]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let format = try encoder.incrementalFormatDescription()
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1)))
        let initialBinding = Task17Fixtures.binding(seed: 31_000)
        try boundary.registerAudioRendition(
            initialBinding.renditionIdentity, accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: CMTime(value: 10, timescale: 1))
        let first = try Task17Fixtures.makeWindowWriter(
            binding: initialBinding, format: format, boundary: boundary,
            factory: AVAssetSegmentedFMP4SystemWriterFactory(),
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 64))
        try first.start(at: CMTime(value: 10, timescale: 1))

        var pending: AACIncrementalEmission?
        weak var firstAcceptedEmission: AACIncrementalEmission?
        var acceptedEmissionCount = 0
        for batch in 0..<80 where pending == nil {
            let samples = (0..<(1_024 * 2)).map {
                sin(Float(batch * 2_048 + $0) * 0.003125) * 0.25
            }
            var emitted: [AACIncrementalEmission] = []
            _ = try encoder.pumpSigned(.pcm(samples)) { emitted.append($0) }
            for emission in emitted {
                do {
                    let result = try await first.appendAACIncrementalAwaitingReadiness(emission, coordinator: boundary)
                    XCTAssertEqual(result, .appended)
                    guard result == .appended else { continue }
                    if acceptedEmissionCount == 0 { firstAcceptedEmission = emission }
                    acceptedEmissionCount += 1
                }
                catch SegmentedFMP4WriterFailure.rolloverRequired {
                    if pending == nil { pending = emission }
                }
            }
        }
        let originalPending = try XCTUnwrap(pending)
        let originalIdentity = AACIncrementalEmissionIdentity(originalPending)
        XCTAssertTrue(first.isAACWriterWindowRolloverPending)
        XCTAssertNil(firstAcceptedEmission,
                        "native tail owns lease aliases without retaining the frozen emission container")
        XCTAssertGreaterThan(acceptedEmissionCount, 0)
        XCTAssertLessThanOrEqual(first.usage.liveInputCount, acceptedEmissionCount,
            "the native backing owns lease aliases, not the frozen emission container")
        XCTAssertLessThanOrEqual(first.usage.retainedTerminalOwnershipCount, 64)
        let continuation = try await first.finishAACWriterWindow()
        XCTAssertEqual(first.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertNil(firstAcceptedEmission, "真实 writer 终态后必须归还已接纳 emission 的所有权")
        let predecessorTerminal = try XCTUnwrap(first.terminalReceipt)
        XCTAssertEqual(predecessorTerminal.terminalReason, .finished)
        XCTAssertEqual(first.cancel(), predecessorTerminal)
        let nextBinding = Task17Fixtures.rolloverBinding(
            from: initialBinding, writerIdentity: .init(rawValue: 31_100))
        let next = try Task17Fixtures.makeWindowWriter(
            binding: nextBinding, format: format, boundary: boundary,
            factory: AVAssetSegmentedFMP4SystemWriterFactory(), continuation: continuation,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 64))
        try next.start(at: CMTime.zero)
        try await assertWriterEqual(try await next.appendAACIncrementalAwaitingReadiness(
            originalPending, coordinator: boundary), AACIncrementalAppendResult.appended)
        XCTAssertEqual(AACIncrementalEmissionIdentity(originalPending), originalIdentity)
        XCTAssertThrowsError(try Task17Fixtures.makeWindowWriter(
            binding: Task17Fixtures.rolloverBinding(
                from: initialBinding, writerIdentity: .init(rawValue: 31_101)),
            format: format, boundary: boundary,
            factory: Task17FakeSystemWriterFactory(), continuation: continuation))
        _ = next.cancel()
        encoder.dispose()

        let crossLifecycle = try await Task17Fixtures.makeWindowPredecessor(
            seed: 31_200)
        let invalidLifecycleBinding = FMP4WriterBinding(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                outputNonce: 31_201),
            itemGeneration: crossLifecycle.binding.itemGeneration,
            mediaEpoch: crossLifecycle.binding.mediaEpoch,
            publicationParticipantID: crossLifecycle.binding.publicationParticipantID,
            renditionIdentity: crossLifecycle.binding.renditionIdentity,
            writerIdentity: .init(rawValue: 31_298))
        XCTAssertThrowsError(try Task17Fixtures.makeWindowWriter(
            binding: invalidLifecycleBinding, format: crossLifecycle.format,
            boundary: crossLifecycle.boundary,
            factory: Task17FakeSystemWriterFactory(),
            continuation: crossLifecycle.continuation))
        XCTAssertThrowsError(try Task17Fixtures.makeWindowWriter(
            binding: Task17Fixtures.rolloverBinding(
                from: crossLifecycle.binding,
                writerIdentity: .init(rawValue: 31_299)),
            format: crossLifecycle.format, boundary: crossLifecycle.boundary,
            factory: Task17FakeSystemWriterFactory(),
            continuation: crossLifecycle.continuation),
            "非法 consume 后 continuation 必须永久烧毁")
        crossLifecycle.encoder.dispose()

        let crossRendition = try await Task17Fixtures.makeWindowPredecessor(
            seed: 31_300)
        let invalidRenditionBinding = FMP4WriterBinding(
            outputLifecycleEpoch: crossRendition.binding.outputLifecycleEpoch,
            itemGeneration: crossRendition.binding.itemGeneration,
            mediaEpoch: crossRendition.binding.mediaEpoch,
            publicationParticipantID: crossRendition.binding.publicationParticipantID,
            renditionIdentity: .init(rawValue:
                crossRendition.binding.renditionIdentity.rawValue + 1),
            writerIdentity: .init(rawValue: 31_398))
        XCTAssertThrowsError(try Task17Fixtures.makeWindowWriter(
            binding: invalidRenditionBinding, format: crossRendition.format,
            boundary: crossRendition.boundary,
            factory: Task17FakeSystemWriterFactory(),
            continuation: crossRendition.continuation))
        crossRendition.encoder.dispose()

        let jump = try await Task17Fixtures.makeWindowPredecessor(seed: 31_400)
        let jumpWriter = try Task17Fixtures.makeWindowWriter(
            binding: Task17Fixtures.rolloverBinding(
                from: jump.binding, writerIdentity: .init(rawValue: 31_499)),
            format: jump.format, boundary: jump.boundary,
            factory: AVAssetSegmentedFMP4SystemWriterFactory(),
            continuation: jump.continuation)
        try jumpWriter.start(at: .zero)
        let skippedPending = try XCTUnwrap(jump.pending.dropFirst().first)
        await assertWriterThrowsError(try await jumpWriter.appendAACIncrementalAwaitingReadiness(
            skippedPending, coordinator: jump.boundary))
        try await assertWriterEqual(try await jumpWriter.appendAACIncrementalAwaitingReadiness(
            jump.pending[0], coordinator: jump.boundary), .appended)
        _ = jumpWriter.cancel()
        jump.encoder.dispose()

        let changedMapping = try await Task17Fixtures.makeWindowPredecessor(
            seed: 31_500)
        let shiftedStart = CMTimeAdd(try XCTUnwrap(
            changedMapping.continuation.nextPhysicalStart?.cmTime
        ), CMTime(value: 11, timescale: 1))
        let changedMappingWriter = try Task17Fixtures.makeWindowWriter(
            binding: Task17Fixtures.rolloverBinding(
                from: changedMapping.binding,
                writerIdentity: .init(rawValue: 31_599)),
            format: changedMapping.format, boundary: changedMapping.boundary,
            factory: Task17FakeSystemWriterFactory(mediaWrittenStart: shiftedStart),
            continuation: changedMapping.continuation)
        try changedMappingWriter.start(at: .zero)
        for emission in changedMapping.pending {
            XCTAssertEqual(try changedMappingWriter.appendAACIncremental(
                emission, coordinator: changedMapping.boundary), .appended)
        }
        var mappingWasRejected = false
        do {
            for batch in 0..<80 where !mappingWasRejected {
                let samples = (0..<(1_024 * 2)).map {
                    sin(Float(batch * 2_048 + $0) * 0.003125) * 0.25
                }
                _ = try changedMapping.encoder.pumpSigned(.pcm(samples)) { emission in
                    do {
                        _ = try changedMappingWriter.appendAACIncremental(
                            emission, coordinator: changedMapping.boundary)
                    } catch {
                        mappingWasRejected = true
                        throw error
                    }
                }
            }
        } catch {
            mappingWasRejected = true
        }
        XCTAssertTrue(mappingWasRejected,
                      "后继真实首 media mapping 偏移变化必须失败闭合")
    }

    @MainActor
    func testPausedPrefixResumesAuthenticatedFinalTailAfterIncrementalFinalization() async throws {
        try await verifyPausedPrefixFinalization(nanosecondCursor: false)
    }

    @MainActor
    func testPausedFinalizedTailPreservesNanosecondCursorWithUnrepresentableDuration() async throws {
        try await verifyPausedPrefixFinalization(nanosecondCursor: true)
    }

    func testAACContinuousBranchExceeds384SignedEmissionsAndFinalCoordinatorConsumesAutomaticHTTPSeal()
        async throws {
        let harness = try await Task22LongRenditionHarness.make()
        let factory = LoopbackHTTPSessionFactory()
        let server = try await factory.startPreparingAsynchronously(
            itemGeneration: 19, now: { 0 }, logger: { _ in },
            responseFailure: { _, _ in }, prepare: { token in
                try await harness.startPublication(loopbackSession: token)
            })
        defer {
            let ticket = server.closeAdmission()
            try? server.drain(cleanupTicket: ticket)
            try? server.retire(cleanupTicket: ticket)
        }
        let configuration = URLSessionConfiguration.ephemeral
        // 本用例验证真实发送终态；历史资源的重复 GET 也必须到达新启用的准备历史。
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var servedMedia: Set<HLSResourceKey> = []
        var skippedHistoricalMedia: HLSResourceKey?
        var reversesFirstWindow = true
        func serveNewMedia(_ snapshot: HLSPublishedSnapshot) async throws {
            let chronological = snapshot.media[2]?.resources ?? []
            let keys = reversesFirstWindow ? Array(chronological.reversed()) : chronological
            if reversesFirstWindow { reversesFirstWindow = false }
            for key in keys {
                if key == skippedHistoricalMedia { continue }
                if skippedHistoricalMedia == nil, key != chronological.last {
                    skippedHistoricalMedia = key
                    continue
                }
                guard servedMedia.insert(key).inserted else { continue }
                let url = try XCTUnwrap(URL(
                    string: server.path(for: key),
                    relativeTo: server.baseURL)?.absoluteURL)
                let (body, response) = try await session.data(from: url)
                XCTAssertEqual(try XCTUnwrap(response as? HTTPURLResponse).statusCode, 200)
                XCTAssertFalse(body.isEmpty)
            }
        }
        try await serveNewMedia(try XCTUnwrap(harness.publisher.visible))
        let originalSnapshot = try XCTUnwrap(harness.publisher.visible)
        let originalMapping = try XCTUnwrap(originalSnapshot.aacTimelineMappings[2])
        let originalTerminalBinding = try XCTUnwrap(originalSnapshot.aacTerminalBindings[2])
        let originalKey = try XCTUnwrap(originalSnapshot.media[2]?.resources.last)
        let originalAdmission = try XCTUnwrap(harness.store.aacPublicationAdmission(for: originalKey))
        let originalPrefix = try XCTUnwrap(harness.renditionBinding.issuePrefixMapping(
            publicationSequence: originalSnapshot.publicationSequence,
            mapping: originalMapping, completedLeaf: originalAdmission.leaf,
            admission: originalAdmission))
        XCTAssertNil(harness.store.currentFinalPublication(matching: originalMapping.binding))
        let final = try await harness.finishStream(totalPCMInputs: 6_200) {
            try await serveNewMedia($0)
        }
        let branch = harness.branch
        let renditionBinding = harness.renditionBinding
        XCTAssertGreaterThan(final.emissionCount, 384)
        XCTAssertEqual(branch.physicalWriterWindowCount, 1)
        XCTAssertTrue(branch.renditionTerminalBinding === renditionBinding,
                      "物理 writer rollover 不得替换 rendition 级稳定绑定")
        let membership = try XCTUnwrap(branch.aacCallbackMembershipSnapshot)
        XCTAssertGreaterThanOrEqual(membership.count, 129)
        XCTAssertEqual(membership.pendingCount, 0)
        XCTAssertEqual(branch.writerReceipt?.inputCount, final.emissionCount)
        let renditionFinal = try await branch.finishRendition()
        XCTAssertEqual(renditionFinal.systemTerminal.terminalReason,
                       SegmentedFMP4WriterTerminalReason.finished)
        XCTAssertEqual(renditionFinal.inputCount, final.emissionCount)
        XCTAssertEqual(renditionFinal.inputDigest, final.cumulativeDigest)
        XCTAssertEqual(renditionFinal.callbackMembership.snapshot,
                       branch.aacCallbackMembershipSnapshot,
                       "最终 writer finish 产生的末 callback 必须进入全流 seal")
        XCTAssertTrue(renditionBinding.finalWriterReceipt?.identity
                        == renditionFinal.identity)
        XCTAssertEqual(final.summary.leadingFrames, harness.encoder.leadingSampleCount)
        XCTAssertGreaterThanOrEqual(final.summary.trailingFrames, 0)

        try harness.finishPublication()
        let snapshot = try XCTUnwrap(harness.publisher.visible)
        XCTAssertGreaterThanOrEqual(servedMedia.count, 129,
                                    "每个长流成员必须在仍可服务时走真实HTTP")
        XCTAssertNotNil(skippedHistoricalMedia,
                        "HTTP子集必须明确跳过一个非terminal历史成员")
        XCTAssertFalse(servedMedia.contains(try XCTUnwrap(skippedHistoricalMedia)),
                       "被跳过的历史成员不得在后续publication中补GET")
        let membershipBeforeRepeatedFinalGET = try XCTUnwrap(
            server.aacHTTPMembershipSnapshots[2])
        XCTAssertGreaterThanOrEqual(membershipBeforeRepeatedFinalGET.count, 129)
        // preparation history 只覆盖最终窗口；server/rendition HTTP membership
        // 已由此前每个资源自己的私签 admission 累积，不能被新 history 清空。
        let evidenceSource = try LoopbackAVPlayerPreparationEvidenceSource.make(
            server: server)
        let playlist = try XCTUnwrap(snapshot.media[2])
        XCTAssertTrue(playlist.representation.text.contains("#EXT-X-ENDLIST"))
        let itemURL = try XCTUnwrap(URL(
            string: try harness.declaration.playlistURI(participantID: 2),
            relativeTo: server.baseURL)?.absoluteURL)
        let initializationURLs = try playlist.initializationResources.map({
            try XCTUnwrap(URL(string: server.path(for: $0),
                              relativeTo: server.baseURL)?.absoluteURL)
        })
        let mediaURLs = try playlist.resources.map({
            try XCTUnwrap(URL(string: server.path(for: $0),
                              relativeTo: server.baseURL)?.absoluteURL)
        })
        let terminalURL = try XCTUnwrap(mediaURLs.last)
        XCTAssertNil(harness.store.currentFinalPublication(matching: renditionFinal.binding),
                     "The final horizon cannot substitute for the unsent terminal body")
        let acceptedBeforePreparation = server.acceptedGETSnapshot()
        // 读取足够的历史媒体就可能签发准备就绪边沿，必须先安装监听。
        let completedPublication = expectation(description: "当前窗口的真实 HTTP 准备证据已就绪")
        evidenceSource.installCompletedPublicationEventHandler { sequence in
            if sequence == snapshot.publicationSequence {
                completedPublication.fulfill()
            }
        }
        let (playlistBody, playlistResponse) = try await session.data(from: itemURL)
        XCTAssertEqual(try XCTUnwrap(playlistResponse as? HTTPURLResponse).statusCode, 200)
        XCTAssertFalse(playlistBody.isEmpty)
        let preparation = try LoopbackAVPlayerPreparationBundle(
            evidenceSource: evidenceSource, item: harness.itemIdentity,
            publicationSequence: snapshot.publicationSequence)
        for url in initializationURLs + mediaURLs.dropLast() {
            let (body, response) = try await session.data(from: url)
            XCTAssertEqual(try XCTUnwrap(response as? HTTPURLResponse).statusCode, 200)
            XCTAssertFalse(body.isEmpty)
        }
        // 准备就绪与终段的 HTTP seal 是不同事实，分别等待并验证。
        let (terminalBody, terminalResponse) = try await session.data(from: terminalURL)
        XCTAssertEqual(try XCTUnwrap(terminalResponse as? HTTPURLResponse).statusCode, 200)
        XCTAssertFalse(terminalBody.isEmpty)
        await fulfillment(of: [completedPublication], timeout: 10)
        _ = try await waitUntilWriterCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) {
            renditionBinding.sealedHTTPReceipt != nil
        }
        XCTAssertEqual(server.acceptedGETSnapshot().mediaCount,
                       acceptedBeforePreparation.mediaCount + mediaURLs.count,
                       "准备历史必须收到当前窗口每个真实 GET，不能由客户端缓存替代")
        let membershipAfterFinalGET = try XCTUnwrap(
            server.aacHTTPMembershipSnapshots[2])
        XCTAssertEqual(
            membershipAfterFinalGET.count,
            membershipBeforeRepeatedFinalGET.count + 1,
            "终段首次 GET 之外，当前窗口的重复 GET 不得再次累计"
        )
        let publication = try XCTUnwrap(renditionBinding.sealedPublicationReceipt)
        let http = try XCTUnwrap(renditionBinding.sealedHTTPReceipt,
                                 "终段send-terminal必须由生产server自动封存HTTP receipt")
        let (_, repeatedTerminalResponse) = try await session.data(from: terminalURL)
        XCTAssertEqual(try XCTUnwrap(repeatedTerminalResponse as? HTTPURLResponse).statusCode,
                       200)
        XCTAssertTrue(renditionBinding.sealedHTTPReceipt === http,
                      "重复终段GET不得重新封存或替换HTTP receipt")
        XCTAssertEqual(http.snapshot.count,
                       membershipAfterFinalGET.count,
                       "HTTP成员归约必须跨preparation history保留")
        XCTAssertLessThanOrEqual(http.snapshot.count, publication.snapshot.count,
                                 "最终HTTP只证明实际服务的滑窗子集")
        XCTAssertEqual(http.terminalLeaf, publication.terminalLeaf)
        var terminalFirst = AACHTTPFinalizationGate()
        XCTAssertFalse(terminalFirst.observeTerminalHTTP(http.terminalLeaf))
        XCTAssertTrue(terminalFirst.observePublication(publication))
        XCTAssertFalse(terminalFirst.observePublication(publication),
                       "同一组真实receipt只能取得一次finalization线性化点")
        let authority = try XCTUnwrap(renditionBinding.endpointAuthority)
        let currentFinal = try XCTUnwrap(harness.store.currentFinalPublication(
            matching: authority.receipt.binding))
        XCTAssertTrue(currentFinal.isAudioOnly)
        XCTAssertEqual(currentFinal.effectivePlaybackHorizon, authority.receipt.lastEffectiveEnd)
        let usageBeforePreflight = harness.store.usage
        for _ in 0..<3 {
            let resumedReceipt = try AVPlayerAACEndpointValidator.preflight(
                authority: authority, currentFinalPublication: currentFinal,
                store: harness.store, originalPrefix: originalPrefix,
                originalTerminalBinding: originalTerminalBinding)
            XCTAssertEqual(resumedReceipt, authority.receipt)
        }
        XCTAssertEqual(harness.store.usage.resourceCount, usageBeforePreflight.resourceCount)
        XCTAssertEqual(harness.store.usage.snapshotCount, usageBeforePreflight.snapshotCount)
        XCTAssertTrue(authority.terminalBinding === originalTerminalBinding,
            "A persistent one-writer epoch keeps its original prefix anchor through finalization")
        let unanchoredWriter = try Task17Fixtures.makeWriter(seed: 32_099, kind: .aac,
            writerBinding: originalMapping.binding, factory: Task17FakeSystemWriterFactory())
        defer { _ = unanchoredWriter.cancel() }
        let unanchoredTerminal = try XCTUnwrap(unanchoredWriter.aacTerminalBinding)
        XCTAssertEqual(unanchoredTerminal.binding, originalTerminalBinding.binding)
        XCTAssertFalse(unanchoredTerminal === originalTerminalBinding)
        XCTAssertThrowsError(try AVPlayerAACEndpointValidator.preflight(
            authority: authority, currentFinalPublication: currentFinal,
            store: harness.store, originalPrefix: originalPrefix,
            originalTerminalBinding: unanchoredTerminal),
            "Matching binding values cannot substitute an unanchored terminal slot") {
            XCTAssertEqual($0 as? AVPlayerAACEndpointValidationFailure, .identityMismatch)
        }
        XCTAssertEqual(originalPrefix.mapping, originalMapping)
        let finalPreparation = try await task22PrepareFinalThroughCoordinator(
            request: preparation.request,
            evidenceSource: evidenceSource,
            effectiveEnd: renditionFinal.lastEffectiveEnd)
        XCTAssertEqual(finalPreparation.constrained, finalPreparation.expected,
                       "final已存在时正式coordinator必须消费并约束有效终点N")
        // coordinator 先完成覆盖校验和冻结；预检不能提前冻结同一个准备 owner。
        _ = try XCTUnwrap(evidenceSource.consumeCompletedPublication(
            itemURL: itemURL, item: harness.itemIdentity,
            publicationSequence: snapshot.publicationSequence))
        let completed = try XCTUnwrap(
            evidenceSource.retainedCompletedPublicationEvidence())
        XCTAssertEqual(try AVPlayerAACEndpointValidator.preflight(
            authority: authority, currentFinalPublication: currentFinal,
            store: harness.store, originalPrefix: originalPrefix,
            originalTerminalBinding: originalTerminalBinding), authority.receipt)
        let verified = try AVPlayerAACEndpointValidator.preflight(
            authority: authority, completedPublication: completed)
        XCTAssertEqual(verified.lastEffectiveEnd, renditionFinal.lastEffectiveEnd)
        XCTAssertEqual(verified.terminalPhysicalEnd, renditionFinal.terminalPhysicalEnd)
        XCTAssertThrowsError(try AVPlayerAACEndpointValidator.validate(
            authority: authority, completedPublication: completed),
            "coordinator正式消费后，同一final authority不得重复消费")
    }

    func testAACServedSubsetDigestIsOrderIndependent() throws {
        let commitments = try (1...6).map { index in
            try FMP4Digest(rawDigest: Data(repeating: UInt8(index), count: 32))
        }
        var forward = AACServedSubsetDigest()
        var reverse = AACServedSubsetDigest()
        for commitment in commitments {
            forward.include(commitment: commitment)
        }
        for commitment in commitments.reversed() {
            reverse.include(commitment: commitment)
        }
        XCTAssertEqual(forward.value, reverse.value,
                       "同一真实leaf集合的HTTP摘要不得依赖完成顺序")
    }

    func testCompressedSuccessorRejectsFirstPTSDiscontinuityWithoutClaimOrMutation()
        async throws {
        for kind: SegmentedFMP4TrackKind in [.ac3, .eac3] {
            for (offset, delta) in [Int64(1), -49_152, -49_153].enumerated() {
                try await exerciseCompressedSuccessorPTSRejection(
                    kind: kind,
                    seed: UInt64(39_400 + (kind == .ac3 ? 0 : 100) + offset * 10),
                    invalidDelta: delta)
            }
        }
    }

    func testRealAC3AndEAC3Exceed384AppendsAcrossThreePhysicalWriterWindows()
        async throws {
        for kind: SegmentedFMP4TrackKind in [.ac3, .eac3] {
            try await exerciseRealCompressedWriterWindows(kind: kind)
        }
    }
}
