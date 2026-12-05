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

final class SegmentedFMP4WriterTests: SegmentedFMP4WriterTestCase {
    func testReaderFixtureVideoCursorRecognizesOnlyBoundedPayloadFreeMarkers() throws {
        typealias Snapshot = HLSFixtureVideoReaderCursor.Snapshot
        let marker = Snapshot(count: 0, contentType: .markerOnly, duration: .zero)
        let compressed = Snapshot(count: 1, contentType: .dataBuffer,
            duration: CMTime(value: 1, timescale: 30), totalSize: 4, blockSize: 4, hasFormat: true)
        let decoded = Snapshot(count: 1, contentType: .pixelBuffer, duration: .invalid,
            totalSize: 4, hasImage: true, hasFormat: true)
        for kind in [HLSFixtureVideoReaderCursor.Kind.compressed, .decoded] {
            var cursor = HLSFixtureVideoReaderCursor(kind: kind)
            let nativeMarker = CMReadySampleBuffer<Never>(markerAt: .zero, duration: .zero)
            XCTAssertFalse(try cursor.consumesMedia(CMReadySampleBuffer(nativeMarker)))
            let untimedMarker = CMReadySampleBuffer<Never>(markerAt: .invalid)
            XCTAssertFalse(try cursor.consumesMedia(CMReadySampleBuffer(untimedMarker)))
            let mediaGap = CMReadySampleBuffer<Never>(markerAt: .zero,
                duration: CMTime(value: 1, timescale: 30))
            XCTAssertThrowsError(try cursor.consumesMedia(CMReadySampleBuffer(mediaGap)))
            XCTAssertTrue(try cursor.consumesMedia(kind == .compressed ? compressed : decoded))
            XCTAssertEqual(cursor.mediaSamples, 1)
            XCTAssertEqual(cursor.consecutiveMarkers, 0)
            for _ in 0..<HLSFixtureVideoReaderCursor.maximumConsecutiveMarkers {
                XCTAssertFalse(try cursor.consumesMedia(marker))
            }
            XCTAssertThrowsError(try cursor.consumesMedia(marker))
            XCTAssertEqual(cursor.mediaSamples, 1, "Markers must not consume a frame ordinal")
            XCTAssertTrue(try cursor.consumesMedia(kind == .compressed ? compressed : decoded),
                "An extra media sample after trailing markers must remain visible")
            XCTAssertFalse(try cursor.consumesMedia(marker))
            XCTAssertEqual(cursor.mediaSamples, 2)
        }

        var faults: [Snapshot] = []
        for duration in [CMTime(value: 1, timescale: 30), CMTime(value: -1, timescale: 30),
                         .indefinite, .positiveInfinity,
                         CMTime(value: 0, timescale: 1, flags: .valid, epoch: 1)] {
            var bad = marker; bad.duration = duration; faults.append(bad)
        }
        for type in [CMSampleBuffer.ContentType.dataBuffer, .pixelBuffer, .sampleReference, .taggedBuffers] {
            var bad = marker; bad.contentType = type; faults.append(bad)
        }
        var bad = marker; bad.blockSize = 0; faults.append(bad)
        bad = marker; bad.hasImage = true; faults.append(bad)
        bad = marker; bad.hasFormat = true; faults.append(bad)
        bad = marker; bad.totalSize = 1; faults.append(bad)
        bad = marker; bad.valid = false; faults.append(bad)
        bad = marker; bad.ready = false; faults.append(bad)
        for kind in [HLSFixtureVideoReaderCursor.Kind.compressed, .decoded] {
            for fault in faults {
                var cursor = HLSFixtureVideoReaderCursor(kind: kind)
                XCTAssertThrowsError(try cursor.consumesMedia(fault))
                XCTAssertEqual(cursor.skippedMarkers, 0, "Malformed buffers must fail, never disappear")
            }
        }
        var cursor = HLSFixtureVideoReaderCursor(kind: .compressed)
        for count in [-1, 2] {
            bad = compressed; bad.count = count
            XCTAssertThrowsError(try cursor.consumesMedia(bad))
        }
        for blockSize in [nil, 0, 3] as [Int?] {
            bad = compressed; bad.blockSize = blockSize
            XCTAssertThrowsError(try cursor.consumesMedia(bad))
        }
        bad = compressed; bad.hasFormat = false
        XCTAssertThrowsError(try cursor.consumesMedia(bad))
        bad = compressed; bad.totalSize = 0
        XCTAssertThrowsError(try cursor.consumesMedia(bad))
        XCTAssertThrowsError(try cursor.consumesMedia(decoded))
        bad = compressed; bad.blockSize = 5
        XCTAssertTrue(try cursor.consumesMedia(bad), "Extra backing is permitted, with the exact sample size preserved")
        var imageCursor = HLSFixtureVideoReaderCursor(kind: .decoded)
        bad = decoded; bad.hasImage = false
        XCTAssertThrowsError(try imageCursor.consumesMedia(bad))
        bad = decoded; bad.blockSize = 4
        XCTAssertThrowsError(try imageCursor.consumesMedia(bad))
        XCTAssertThrowsError(try imageCursor.consumesMedia(compressed))
    }

    func testDiagnosedSystemFailureNeverClaimsCodecUnsupported() {
        let failure = SegmentedFMP4WriterFailure.diagnosedSystemFailure("ordinary-fixture", status: -1)
        XCTAssertEqual(failure, .systemFailure)
        XCTAssertNotEqual(failure, .unsupportedCompressedAudioFormat)
        XCTAssertNotEqual(failure, .compressedAudioCompatibilityRequired)
    }

    func testNativeCallSerializationRetriesTheSameNotReadyAdmission() async throws {
        let harness = Task17NativeCallHarness()
        XCTAssertTrue(harness.calls.start { true })
        try await harness.calls.appendAwaitingReadiness {
            harness.record("append")
            return harness.events.count == 2
        }
        XCTAssertEqual(harness.events, ["append", "append"])
        let instants = harness.instants
        XCTAssertEqual(instants.count, 2)
        if instants.count == 2 {
            XCTAssertGreaterThanOrEqual(instants[0].duration(to: instants[1]), .milliseconds(2),
                "Not-ready retries must be paced rather than busy-spinning")
        }
        harness.calls.cancel { harness.record("cancel") }
        XCTAssertEqual(harness.events, ["append", "append", "cancel"])
    }

    func testNativeCallSerializationCancellationAfterNotReadyNeverRetries() async throws {
        let harness = Task17NativeCallHarness()
        XCTAssertTrue(harness.calls.start { true })
        let append = Task.detached {
            try await harness.calls.appendAwaitingReadiness {
                harness.record("notReady")
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
        }
        do { try await append.value; XCTFail("Cancellation must leave the readiness wait") }
        catch is CancellationError {}
        XCTAssertEqual(harness.events, ["notReady"])
        harness.calls.cancel { harness.record("cancel") }
        XCTAssertEqual(harness.events, ["notReady", "cancel"])
    }

    func testNativeCallSerializationNeverReadyAdmissionStopsOnExternalCancellation() async {
        let harness = Task17NativeCallHarness()
        XCTAssertTrue(harness.calls.start { true })
        let retried = expectation(description: "Not-ready admission reached a paced retry")
        let completed = expectation(description: "Externally canceled readiness operation returned")
        let attempts = Task17LockedCounter()
        let append = Task.detached {
            defer { completed.fulfill() }
            do {
                try await harness.calls.appendAwaitingReadiness {
                    attempts.increment()
                    if attempts.value == 2 { retried.fulfill() }
                    return false
                }
                XCTFail("Never-ready admission cannot succeed")
            } catch is CancellationError {
            } catch { XCTFail("Unexpected readiness failure: \(error)") }
        }
        await fulfillment(of: [retried], timeout: 2)
        append.cancel()
        // Bound the observation instead of awaiting task.value indefinitely if
        // cancellation ever stops waking the readiness operation.
        await fulfillment(of: [completed], timeout: 2)
        harness.calls.cancel {}
    }

    func testNativeCallSerializationJoinsEnteredAppendBeforeCancel() async throws {
        let harness = Task17NativeCallHarness()
        XCTAssertTrue(harness.calls.start { true })
        let entered = expectation(description: "Synchronous native append entered")
        let cancellationRequested = expectation(description: "Cancellation requested while append is entered")
        let release = DispatchSemaphore(value: 0)
        let append = Task.detached {
            try await harness.calls.appendAwaitingReadiness {
                harness.record("appendEntered")
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                harness.record("appendReturned")
                return true
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let cancellation = Task.detached {
            append.cancel()
            cancellationRequested.fulfill()
            harness.calls.cancel { harness.record("cancel") }
        }
        await fulfillment(of: [cancellationRequested], timeout: 2)
        XCTAssertEqual(harness.events, ["appendEntered"])
        release.signal()
        await cancellation.value
        do { try await append.value; XCTFail("A late native success cannot restore cancellation authority") }
        catch is CancellationError {}
        XCTAssertEqual(harness.events, ["appendEntered", "appendReturned", "cancel"])
    }

    func testNativeCallSerializationOrdersStartFlushFinishAndClosesAdmission() async throws {
        let harness = Task17NativeCallHarness()
        XCTAssertTrue(harness.calls.start { harness.record("start"); return true })
        XCTAssertFalse(harness.calls.start { XCTFail("Native start must run only once"); return true })
        try await harness.calls.appendAwaitingReadiness { harness.record("append"); return true }
        XCTAssertTrue(harness.calls.flush { harness.record("flush"); return true })
        harness.calls.finishInput { harness.record("finishInput") }
        harness.calls.finishInput { XCTFail("Input finish must run only once") }
        XCTAssertTrue(harness.calls.finishWriting { harness.record("finishWriting") })
        XCTAssertFalse(harness.calls.finishWriting { XCTFail("Native finish must run only once") })
        XCTAssertFalse(harness.calls.flush { XCTFail("Finished input cannot flush"); return true })
        do {
            try await harness.calls.appendAwaitingReadiness { XCTFail("Finished input cannot append"); return true }
            XCTFail("Closed native input must reject append")
        } catch is CancellationError {}
        harness.calls.cancel { harness.record("cancel") }
        harness.calls.cancel { XCTFail("Native cancellation must run only once") }
        XCTAssertEqual(harness.events, ["start", "append", "flush", "finishInput", "finishWriting", "cancel"])
    }

    func testNativeCallSerializationPreservesTheOriginalAppendError() async throws {
        let harness = Task17NativeCallHarness()
        let original = NSError(domain: "Writer.Native.FirstFailure", code: -207)
        XCTAssertTrue(harness.calls.start { true })
        do {
            try await harness.calls.appendAwaitingReadiness { throw original }
            XCTFail("Native failure must propagate")
        } catch { XCTAssertEqual(error as NSError, original) }
        harness.calls.cancel {}
    }

    func testNativePayloadDigestBorrowsEveryNoncontiguousBlock() throws {
        let chunks = [Data(repeating: 0x12, count: 65_537),
                      Data([0x00, 0xFF, 0x43]), Data(repeating: 0xA5, count: 131_073)]
        let block = try nativeDigestBlock(chunks)
        XCTAssertFalse(CMBlockBufferIsRangeContiguous(block, atOffset: 0,
            length: CMBlockBufferGetDataLength(block)))
        let expected = chunks.reduce(into: Data()) { $0.append($1) }
        XCTAssertEqual(try nativeSamplePayloadDigest(block), Data(SHA256.hash(data: expected)))
    }

    func testNativePayloadDigestHandlesEmptyAndContiguousBlocks() throws {
        for data in [Data(), Data([0xFA]), Data(repeating: 0x35, count: 262_147)] {
            let block = try nativeDigestBlock(data.isEmpty ? [] : [data])
            XCTAssertEqual(try nativeSamplePayloadDigest(block), Data(SHA256.hash(data: data)))
        }
    }

    func testNativePayloadDigestRechecksMutableBackingAndSlicedReference() throws {
        let block = try nativeDigestBlock([Data([1, 2, 3]), Data([4, 5, 6, 7])])
        var reference: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithBufferReference(allocator: kCFAllocatorDefault,
            referenceBuffer: block, offsetToData: 1, dataLength: 5, flags: 0,
            blockBufferOut: &reference), noErr)
        let slice = try XCTUnwrap(reference)
        let before = try nativeSamplePayloadDigest(slice)
        XCTAssertEqual(before, Data(SHA256.hash(data: Data([2, 3, 4, 5, 6]))))
        XCTAssertEqual(CMBlockBufferFillDataBytes(with: 0x09, blockBuffer: block,
            offsetIntoDestination: 3, dataLength: 1), noErr)
        let after = try nativeSamplePayloadDigest(slice)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after, Data(SHA256.hash(data: Data([2, 3, 9, 5, 6]))))
    }

    func testAsyncAppendCancellationRetainsOwnershipUntilNativeReturns() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_002)
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "系统 append 已挂起")
        let cancellation = expectation(description: "系统 append 已收到取消")
        native.observeAsyncAppend(entered: { entered.fulfill() },
            cancellation: { cancellation.fulfill() }, deferCancellationReturn: true)
        let ticket = try fixture.boundary.issueVideoAppend(
            for: fixture.output, writerBinding: fixture.writer.binding)
        let writer = fixture.writer
        let output = fixture.output
        let append = Task {
            try await writer.appendVideoAwaitingReadiness(output, ticket: ticket)
        }
        await fulfillment(of: [entered], timeout: 2)
        append.cancel()
        await fulfillment(of: [cancellation], timeout: 2)
        XCTAssertEqual(fixture.writer.usage.retainedTerminalOwnershipCount, 1,
                       "取消请求不能提前释放仍由系统 append 使用的输入")
        XCTAssertNil(fixture.writer.terminalReceipt)
        native.completeAsyncCancellation(returnSuccess: true)
        do {
            try await append.value
            XCTFail("被取消的 append 不得成功提交票据")
        } catch is CancellationError {
        }
        XCTAssertEqual(fixture.writer.terminalReceipt?.terminalReason, .cancelled)
        XCTAssertEqual(fixture.writer.terminalReceipt?.inputCount, 0)
        XCTAssertEqual(fixture.writer.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertEqual(native.appendCount, 1, "即使系统晚成功，也只能尝试原输入一次")
    }

    func testFinishWaitsForAsyncAppendBeforeMarkingInputFinished() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_003)
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "系统 append 已等待")
        native.observeAsyncAppend(entered: { entered.fulfill() })
        let ticket = try fixture.boundary.issueVideoAppend(
            for: fixture.output, writerBinding: fixture.writer.binding)
        let writer = fixture.writer
        let output = fixture.output
        let append = Task {
            try await writer.appendVideoAwaitingReadiness(output, ticket: ticket)
        }
        await fulfillment(of: [entered], timeout: 2)
        let requested = expectation(description: "finish 已请求")
        let finish = Task {
            requested.fulfill()
            return try await writer.finish()
        }
        await fulfillment(of: [requested], timeout: 2)
        let finishRegistered = try await waitUntilWriterCondition(timeout: .seconds(2), pollInterval: .milliseconds(1)) {
            writer.isFinishRequestedForTesting
        }
        XCTAssertTrue(finishRegistered, "finish 必须在放行 append 前完成登记")
        XCTAssertFalse(native.calls.contains(.markFinished),
                       "在途 append 未归来前不得封闭系统输入")
        XCTAssertFalse(native.calls.contains(.finish))
        native.setReadyForMoreMediaData(true)
        try await append.value
        let terminal = try await finish.value
        XCTAssertEqual(terminal.terminalReason, .finished)
        XCTAssertEqual(terminal.inputCount, 1)
        XCTAssertEqual(Array(native.calls.suffix(3)), [.append, .markFinished, .finish])
    }

    func testAsyncNativeThrowPreservesDiagnosticBeforeCancellation() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_005)
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        native.setAsyncAppendFailure(NSError(domain: "Receiver.Native", code: -92_005,
            userInfo: [NSLocalizedDescriptionKey: "异步 receiver 原始异常"]))
        do {
            try await fixture.writer.appendVideoAwaitingReadiness(fixture.output,
                ticket: try fixture.boundary.issueVideoAppend(for: fixture.output,
                    writerBinding: fixture.writer.binding))
            XCTFail("native 异常必须传播")
        } catch {
            let diagnostic = String(reflecting: error)
            XCTAssertTrue(diagnostic.contains("Receiver.Native"), diagnostic)
            XCTAssertTrue(diagnostic.contains("-92005"), diagnostic)
            XCTAssertTrue(diagnostic.contains("异步 receiver 原始异常"), diagnostic)
        }
        XCTAssertEqual(fixture.writer.terminalReceipt?.terminalReason, .failed)
        XCTAssertEqual(native.appendCount, 0)
    }

    func testSystemWriterStartFailurePreservesOriginalErrorBeforeCancellation() throws {
        let factory = Task17FakeSystemWriterFactory(
            failurePoint: .start,
            diagnosticError: NSError(domain: "AVAssetWriter.Native", code: -11800,
                userInfo: [NSLocalizedDescriptionKey: "系统 writer 原始失败"]))
        let writer = try Task17Fixtures.makeWriter(seed: 91_001, kind: .aac,
            sourceFormatHint: Task17Fixtures.audioFormat(magicCookie: Data([0x11, 0x90])),
            factory: factory)
        XCTAssertThrowsError(try writer.start(at: CMTime(value: 10, timescale: 1))) { error in
            let description = String(reflecting: error)
            XCTAssertTrue(description.contains("AVAssetWriter.Native"), description)
            XCTAssertTrue(description.contains("-11800"), description)
            XCTAssertTrue(description.contains("系统 writer 原始失败"), description)
        }
        XCTAssertEqual(factory.lastWriter?.cancelCount, 1)
        XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
    }

    func testTrackBundlesUseIndependentOneInputHLSWritersAndRetainDelegate() throws {
        let factory = Task17FakeSystemWriterFactory()
        let sourceVideoFormat = try Task17Fixtures.realH264Sample().format
        var writers: [SegmentedFMP4Writer?] = []
        for (offset, kind) in [
            SegmentedFMP4TrackKind.video,
            .aac,
            .ac3,
            .eac3,
        ].enumerated() {
            writers.append(try Task17Fixtures.makeWriter(
                seed: UInt64(100 + offset),
                kind: kind,
                sourceFormatHint: kind == .video ? sourceVideoFormat : nil,
                factory: factory
            ))
        }

        XCTAssertEqual(factory.configurations.count, 4)
        XCTAssertEqual(Set(factory.systemWriterIdentities).count, 4)
        for (configuration, kind) in zip(factory.configurations, [
            SegmentedFMP4TrackKind.video,
            .aac,
            .ac3,
            .eac3,
        ]) {
            XCTAssertEqual(configuration.contentTypeIdentifier, UTType.mpeg4Movie.identifier)
            XCTAssertEqual(configuration.outputFileTypeProfile, AVFileTypeProfile.mpeg4AppleHLS.rawValue)
            XCTAssertTrue(CMTIME_IS_INDEFINITE(configuration.preferredOutputSegmentInterval))
            XCTAssertEqual(configuration.mediaType, kind == .video ? .video : .audio)
            XCTAssertTrue(configuration.outputSettingsAreNil)
            XCTAssertNotNil(configuration.sourceFormatHintIdentity)
            XCTAssertEqual(configuration.inputCount, 1)
            XCTAssertEqual(configuration.videoMediaTimeScale, 720_000)
            XCTAssertEqual(configuration.initialMovieFragmentSequenceNumber, 1)
            XCTAssertTrue(configuration.producesCombinableFragments)
        }
        XCTAssertEqual(Set(factory.delegateObjectIdentifiers.compactMap { $0 }).count, 4)
        writers.removeAll()
        XCTAssertTrue(factory.delegateObjectIdentifiers.allSatisfy { $0 == nil })
    }

    func testFinishCancelAndLateCallbacksProduceOneTerminalReceiptWithoutHalfSegment() async throws {
        let finishFactory = Task17FakeSystemWriterFactory(defersFinish: true, defersMediaCallback: true)
        let finishCollector = Task17ObjectCollector()
        let finishFixture = try Task17TerminalVideoFixture(
            seed: 600,
            factory: finishFactory,
            collector: finishCollector
        )
        let finishWriter = finishFixture.writer
        try finishFixture.append()
        let task = Task {
            try await finishWriter.finish()
        }
        XCTAssertEqual(
            finishFactory.lastWriter?.waitUntilFinishRequested(timeout: .now() + 2),
            .success,
            "必须先确认 fake 已接到 finish，再注入系统完成，避免测试调度竞态"
        )
        finishFactory.lastWriter?.completeFinish(success: true)
        await Task.yield()
        XCTAssertNil(finishWriter.terminalReceipt, "真实 writer 完成但已接纳 callback 未收敛时不得签终态")
        XCTAssertTrue(finishCollector.objects.filter { $0.kind == .media }.isEmpty)
        XCTAssertEqual(finishWriter.usage.retainedTerminalOwnershipCount, 1)
        finishFactory.lastWriter?.emitDeferredMediaCallbacks()
        let receipt = try await task.value
        XCTAssertEqual(receipt.terminalReason, .finished)
        XCTAssertEqual(receipt.inputCount, 1)
        XCTAssertEqual(receipt.initializationCallbackCount, 1)
        XCTAssertEqual(receipt.mediaCallbackCount, 1)
        XCTAssertEqual(finishCollector.objects.filter { $0.kind == .media }.count, 1)
        XCTAssertEqual(finishWriter.usage.retainedTerminalOwnershipCount, 0)
        finishFactory.lastWriter?.emitMedia()
        XCTAssertEqual(finishWriter.cancel(), receipt)
        XCTAssertEqual(finishFactory.lastWriter?.cancelCount, 0)
        XCTAssertEqual(finishCollector.objects.filter { $0.kind == .media }.count, 1)

        let cancelFactory = Task17FakeSystemWriterFactory(defersMediaCallback: true)
        let cancelCollector = Task17ObjectCollector()
        let cancelFixture = try Task17TerminalVideoFixture(
            seed: 601,
            factory: cancelFactory,
            collector: cancelCollector
        )
        let cancelWriter = cancelFixture.writer
        try cancelFixture.append()
        let cancelled = cancelWriter.cancel()
        cancelFactory.lastWriter?.emitMedia()
        cancelFactory.lastWriter?.emitDeferredMediaCallbacks()
        XCTAssertEqual(cancelled.terminalReason, .cancelled)
        XCTAssertEqual(cancelled.inputCount, 1)
        XCTAssertEqual(cancelled.initializationCallbackCount, 1)
        XCTAssertEqual(cancelled.mediaCallbackCount, 0)
        XCTAssertTrue(cancelCollector.objects.filter { $0.kind == .media }.isEmpty)
        XCTAssertEqual(cancelWriter.cancel(), cancelled)
        XCTAssertEqual(cancelFactory.lastWriter?.cancelCount, 1)
        XCTAssertEqual(cancelWriter.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertEqual(cancelWriter.usage.pendingCallbackCount, 0)
    }

    func testWriterAndUnpublishedCapacityBoundariesApplySoftThenHardWithoutSideEffects() throws {
        for (limits, softBytes, hardBytes) in [
            (FMP4WriterLimits.video, 48 * 1_024 * 1_024, 64 * 1_024 * 1_024),
            (.audio, 4 * 1_024 * 1_024, 8 * 1_024 * 1_024),
        ] {
            let relay = SegmentReportRelay(
                binding: Task17Fixtures.binding(seed: UInt64(hardBytes)),
                limits: limits,
                capacity: 8,
                objectSink: { _ in }
            )
            _ = try relay.reserve(kind: .media, logicalSequence: 0, projectedByteCount: softBytes - 1)
            XCTAssertFalse(relay.usage.shouldBackpressureWriter)
            _ = try relay.reserve(kind: .media, logicalSequence: 1, projectedByteCount: 1)
            XCTAssertTrue(relay.usage.shouldBackpressureWriter)
            _ = try relay.reserve(kind: .media, logicalSequence: 2, projectedByteCount: hardBytes - softBytes)
            XCTAssertEqual(relay.usage.writerBacklogSegmentCount, 3)
            XCTAssertEqual(relay.usage.writerBacklogBytes, hardBytes)
            XCTAssertThrowsError(try relay.reserve(
                kind: .media,
                logicalSequence: 3,
                projectedByteCount: 1
            )) { error in
                XCTAssertEqual(error as? SegmentReportRelayFailure, .writerHardCapacityExceeded)
            }
            XCTAssertEqual(relay.usage.writerBacklogSegmentCount, 3)
            XCTAssertEqual(relay.usage.writerBacklogBytes, hardBytes)
        }

        let relay = SegmentReportRelay(
            binding: Task17Fixtures.binding(seed: 700),
            limits: .audio,
            capacity: 8,
            objectSink: { _ in }
        )
        var leases: [UnpublishedLogicalSegmentLease] = []
        for sequence in 0..<8 {
            leases.append(try relay.reserveUnpublishedLogicalSegment(logicalSequence: UInt64(sequence)))
        }
        XCTAssertEqual(relay.usage.unpublishedLogicalSegmentCount, 8)
        XCTAssertThrowsError(try relay.reserveUnpublishedLogicalSegment(logicalSequence: 8)) { error in
            XCTAssertEqual(error as? SegmentReportRelayFailure, .unpublishedHardCapacityExceeded)
        }
        XCTAssertEqual(relay.usage.unpublishedLogicalSegmentCount, 8)
        for lease in leases { XCTAssertTrue(relay.releaseUnpublishedLogicalSegment(lease)) }
        XCTAssertEqual(relay.usage.unpublishedLogicalSegmentCount, 0)
    }

    func testDefaultEncodedWriterAcceptsLargeLaterIFramesWithoutMultiplyingByEveryFrame() throws {
        let fixture = try Task17EncodedBudgetFixture()
        let factory = Task17FakeSystemWriterFactory()
        let writer = try fixture.makeWriter(seed: 82_000, factory: factory)
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        let native = try XCTUnwrap(factory.lastWriter)
        native.setReleasesInputsOnFlush(true)
        for frame in 0...210 {
            let payload = frame == 100 ? 400_000 : (frame == 200 ? 600_000 : 128)
            let output = try fixture.output(frame: frame, payload: payload)
            try writer.appendVideo(output,
                ticket: fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding))
            XCTAssertLessThanOrEqual(writer.usage.liveInputBytes, FMP4WriterLimits.video.writerHardByteCount)
        }
        XCTAssertGreaterThan(202 * (400_000 + 64), FMP4WriterLimits.video.writerHardByteCount)
        XCTAssertEqual(native.appendCount, 211)
        XCTAssertEqual(native.calls.filter { $0 == .flush }.count, 2)
        XCTAssertEqual(factory.configurations.count, 1)
        XCTAssertNil(writer.usage.rolloverReason)
        XCTAssertNil(writer.admissionFailureDiagnostic)
    }

    func testDefaultEncodedWriterByteCeilingIsExactAndSurvivesNativeRelease() throws {
        for extra in [0, 1] {
            let fixture = try Task17EncodedBudgetFixture()
            let budget = try WriterVideoByteBudget(segmentInputCount: 100,
                declaredBitsPerSecond: fixture.encoder.writerEnvelope.declaredBitsPerSecond,
                frameDuration: fixture.encoder.writerEnvelope.frameDuration)
            XCTAssertEqual(budget.maximumSegmentBytes, 2_366_808)
            let factory = Task17FakeSystemWriterFactory()
            let writer = try fixture.makeWriter(seed: UInt64(82_010 + extra), factory: factory)
            defer { _ = writer.cancel() }
            try writer.start(at: .zero)
            let native = try XCTUnwrap(factory.lastWriter)
            native.setRetainsInputs(false)
            let firstCharge = 400_064
            for (frame, payload) in [400_000, budget.maximumSegmentBytes - firstCharge - 64 - 128].enumerated() {
                let output = try fixture.output(frame: frame, payload: payload)
                try writer.appendVideo(output,
                    ticket: fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding))
                XCTAssertEqual(writer.usage.liveInputBytes, 0)
            }
            let output = try fixture.output(frame: 2, payload: 64 + extra)
            let ticket = try fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
            let before = writer.usage
            let boundaryBefore = fixture.boundary.usage
            if extra == 0 {
                try writer.appendVideo(output, ticket: ticket)
                XCTAssertEqual(native.appendCount, 3)
            } else {
                XCTAssertThrowsError(try writer.appendVideo(output, ticket: ticket)) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
                }
                XCTAssertTrue(writer.admissionFailureDiagnostic?.hasPrefix("segment-byte-ceiling") == true)
                XCTAssertEqual(writer.usage, before)
                XCTAssertEqual(fixture.boundary.usage, boundaryBefore)
                XCTAssertNil(ticket.committedBoundary)
                XCTAssertEqual(native.appendCount, 2)
            }
        }
    }

    func testDefaultEncodedWriterBudgetCannotExpandThe64MiBHardLimit() throws {
        let fixture = try Task17EncodedBudgetFixture(boundarySeconds: 7, firstTwoSecondsByteCount: 12_500_000)
        let budget = try WriterVideoByteBudget(segmentInputCount: 350,
            declaredBitsPerSecond: fixture.encoder.writerEnvelope.declaredBitsPerSecond,
            frameDuration: fixture.encoder.writerEnvelope.frameDuration)
        XCTAssertEqual(fixture.encoder.writerEnvelope.declaredBitsPerSecond, 81_600_000)
        XCTAssertGreaterThan(budget.maximumSegmentBytes, FMP4WriterLimits.video.writerHardByteCount)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try fixture.makeWriter(seed: 82_015, factory: factory)
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        let output = try fixture.output(frame: 0, payload: 1_000_000)
        let ticket = try fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
        let before = writer.usage
        XCTAssertThrowsError(try writer.appendVideo(output, ticket: ticket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
        }
        XCTAssertTrue(writer.admissionFailureDiagnostic?.hasPrefix("boundary-headroom") == true)
        XCTAssertEqual(writer.usage, before)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        XCTAssertEqual(FMP4WriterLimits.video.writerHardByteCount, 64 * 1_024 * 1_024)
    }

    func testDefaultEncodedWriterChecksActualAliasesAfterFlushBeforeRollover() async throws {
        for releaseOnFlush in [false, true] {
            let fixture = try Task17EncodedBudgetFixture()
            let factory = Task17FakeSystemWriterFactory()
            let writer = try fixture.makeWriter(seed: releaseOnFlush ? 82_017 : 82_016, factory: factory)
            defer { _ = writer.cancel() }
            try writer.start(at: .zero)
            let native = try XCTUnwrap(factory.lastWriter)
            for frame in 0..<600 {
                let output = try fixture.output(frame: frame, payload: frame % 100 == 0 ? 400_000 : 128)
                try writer.appendVideo(output,
                    ticket: fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding))
            }
            XCTAssertEqual(writer.usage.liveInputCount, 600)
            XCTAssertLessThan(writer.usage.liveInputBytes, FMP4WriterLimits.video.writerHardByteCount)
            native.setReleasesInputsOnFlush(releaseOnFlush)
            let output = try fixture.output(frame: 600, payload: 600_000)
            let ticket = try fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
            if releaseOnFlush {
                try writer.appendVideo(output, ticket: ticket)
                XCTAssertEqual(writer.usage.liveInputCount, 1)
                XCTAssertEqual(native.appendCount, 601)
                XCTAssertNil(writer.usage.rolloverReason)
            } else {
                XCTAssertThrowsError(try writer.appendVideo(output, ticket: ticket)) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
                }
                XCTAssertEqual(writer.usage.liveInputCount, 600)
                XCTAssertEqual(writer.usage.segmentEvidenceCount, 0)
                XCTAssertEqual(native.appendCount, 600)
                let receipt = try await writer.finish()
                XCTAssertEqual(receipt.inputCount, 600)
                XCTAssertEqual(receipt.mediaCallbackCount, 6)
                XCTAssertEqual(writer.usage.liveInputCount, 0)
            }
            XCTAssertEqual(factory.configurations.count, 1)
        }
    }

    func testEncodedWriterEnvelopeRejectsForeignSessionCadenceAndSecondInitialWriter() throws {
        let fixture = try Task17EncodedBudgetFixture()
        let factory = Task17FakeSystemWriterFactory()
        let writer = try fixture.makeWriter(seed: 82_020, factory: factory)
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        XCTAssertThrowsError(try fixture.makeWriter(seed: 82_021, factory: Task17FakeSystemWriterFactory())) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .invalidSystemConfiguration)
        }
        let before = writer.usage
        for variant in 0..<3 {
            var output = try fixture.output(frame: 0, payload: 400_000,
                duration: variant == 0 ? CMTime(value: 1, timescale: 25) : nil)
            if variant == 1 { output.writerEnvelope = nil }
            if variant == 2 { output.writerEnvelope = try Task17EncodedBudgetFixture().encoder.writerEnvelope }
            let ticket = try fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
            XCTAssertThrowsError(try writer.appendVideo(output, ticket: ticket)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
            }
            if variant == 0 {
                XCTAssertTrue(writer.admissionFailureDiagnostic?.hasPrefix("encoded-cadence") == true)
            } else {
                XCTAssertEqual(writer.admissionFailureDiagnostic, "encoded-envelope-mismatch")
            }
            XCTAssertEqual(writer.usage, before)
            XCTAssertNil(ticket.committedBoundary)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        let valid = try fixture.output(frame: 0, payload: 400_000)
        try writer.appendVideo(valid,
            ticket: fixture.boundary.issueVideoAppend(for: valid, writerBinding: writer.binding))
        XCTAssertNil(writer.admissionFailureDiagnostic, "成功重试不得保留上一次拒绝原因")
    }

    func testEncodedWriterEnvelopeCannotAdmitRemuxPayload() throws {
        let remux = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: 82_030,
            frames: [.init(pts: 0, dts: 0, isIDR: true)], frameTimestampTimescale: 50,
            payloadByteCounts: [400_000])
        let fixture = try Task17EncodedBudgetFixture(format: remux.builder.formatDescription)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 82_030, kind: .video,
            writerBinding: remux.binding, sourceFormatHint: remux.builder.formatDescription,
            boundary: remux.boundary, encodedVideoEnvelope: fixture.encoder.writerEnvelope,
            factory: factory, ownershipLimits: nil, releaseTransfersImmediately: true)
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        let output = try remux.builder.makeSubmission(for: remux.timed[0], admission: remux.admissions[0])
        let ticket = try remux.boundary.issueRemuxVideoAppend(for: output, writerBinding: writer.binding)
        let before = writer.usage
        XCTAssertThrowsError(try writer.appendRemuxVideo(output, ticket: ticket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
        }
        XCTAssertEqual(writer.admissionFailureDiagnostic, "encoded-envelope-remux-rejected")
        XCTAssertEqual(writer.usage, before)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
    }

    func testUnboundInspectionWriterCannotSignWriterWindowContinuation() async throws {
        let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: 81_190,
            frames: [.init(pts: 10_000, dts: 10_000, isIDR: true),
                     .init(pts: 11_000, dts: 11_000, isIDR: true)],
            frameDuration: CMTime(value: 1, timescale: 1))
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 81_190, kind: .video,
            writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: factory,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 2),
            releaseTransfersImmediately: true)
        defer { _ = writer.cancel() }
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let accepted = try fixture.builder.makeSubmission(for: fixture.timed[0], admission: fixture.admissions[0])
        try writer.appendRemuxVideo(accepted,
            ticket: fixture.boundary.issueRemuxVideoAppend(for: accepted, writerBinding: fixture.binding))
        let pending = try fixture.builder.makeSubmission(for: fixture.timed[1], admission: fixture.admissions[1])
        XCTAssertThrowsError(try writer.appendRemuxVideo(pending,
            ticket: fixture.boundary.issueRemuxVideoAppend(for: pending, writerBinding: fixture.binding))) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        // Inspection callbacks can finish, but only a real native adapter can
        // bind the publication source and obtain its private drain receipt.
        await assertWriterThrowsError(try await writer.finishWriterWindow()) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .systemFailure)
        }
        XCTAssertEqual(writer.terminalReceipt?.terminalReason, .finished)
        XCTAssertEqual(writer.terminalReceipt?.inputCount, 1)
        XCTAssertEqual(writer.usage.mediaCallbackCount, 1)
        XCTAssertEqual(writer.usage.liveInputCount, 0)
    }

#if DEBUG

    func testDefaultLargeRemuxReservationKeepsRealAliasesAcrossRolloverAndRetriesAfterLastRelease() async throws {
        let retainedIDRCount = 7
        let clock = ManualPlaybackClock(0)
        let wakeup = try WriterCapacityWakeup.make(clock: clock)
        defer { wakeup.cancel() }
        let nativeVideo = try await Task17NativeRetentionFixtures.largeH264Samples(count: 174)
        var parameterSets = nativeVideo.parameterSets
        parameterSets[0][3] = 51 // Admit the existing picture at the bounded 81.6 Mbit/s envelope.
        let idr = try XCTUnwrap(nativeVideo.samples.first)
        XCTAssertTrue(idr.contains { $0.first.map { $0 & 0x1F == 5 } ?? false })
        // Repeat genuine independently decodable IDRs, then preserve the real
        // following samples. No padded slice is submitted to the native writer.
        let samples = Array(repeating: idr, count: retainedIDRCount)
            + Array(nativeVideo.samples.dropFirst()) + [idr]
        let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: 81_200,
            frames: samples.indices.map { index in .init(pts: 300 + Int64(index), dts: 300 + Int64(index),
                isIDR: samples[index].contains { $0.first.map { $0 & 0x1F == 5 } ?? false }) },
            frameTimestampTimescale: 30, parameterSetsOverride: parameterSets,
            frameNALUnitsOverride: samples,
            minimumPassthroughInterval: CMTime(value: 6, timescale: 1),
            maximumPassthroughInterval: CMTime(value: 6, timescale: 1))
        XCTAssertEqual(fixture.admissions[0].bitrateEnvelope.declaredBitsPerSecond, 81_600_000)
        var first: SegmentedFMP4Writer? = try Task17Fixtures.makeWriter(seed: 81_200, kind: .video,
            writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, ownershipLimits: nil,
            releaseTransfersImmediately: true)
        defer { _ = first?.cancel() }
        try first!.installVideoCapacityWakeup(wakeup)
        let weakFirst = TestWeakReference(first)
        let aliases = Task17RetainedNativeInputAliases(capacity: retainedIDRCount)
        let lastAliases = Task17RetainedNativeInputAliases(capacity: retainedIDRCount)
        defer { aliases.releaseAll(); lastAliases.releaseAll() }
        try first!.observeNativeInputAliasesForTesting { block in
            if aliases.count < retainedIDRCount {
                aliases.retainReference(to: block)
                lastAliases.retainReference(to: block)
            }
        }
        try first!.start(at: CMTime(value: 10, timescale: 1))
        var retainedBytes = 0
        for index in 0..<180 {
            let input = try fixture.builder.makeSubmission(for: fixture.timed[index], admission: fixture.admissions[index])
            if index < retainedIDRCount { retainedBytes += input.remuxPayloadByteCount + 64 }
            try await first!.appendRemuxVideoAwaitingReadiness(input,
                ticket: fixture.boundary.issueRemuxVideoAppend(for: input, writerBinding: fixture.binding))
        }
        XCTAssertEqual(aliases.count, retainedIDRCount)
        XCTAssertEqual(lastAliases.count, retainedIDRCount)
        let budget = try WriterRemuxByteBudget(segmentInputCount: 180,
            declaredBitsPerSecond: fixture.admissions[0].bitrateEnvelope.declaredBitsPerSecond,
            frameDuration: .init(value: 1, timescale: 30))
        XCTAssertEqual(FMP4WriterLimits.video.writerHardByteCount, 64 * 1_024 * 1_024)
        XCTAssertEqual(budget.maximumSegmentBytes, 61_891_648)
        XCTAssertGreaterThan(retainedBytes + budget.maximumSegmentBytes, FMP4WriterLimits.video.writerHardByteCount)
        let pending = try fixture.builder.makeSubmission(for: fixture.timed[180], admission: fixture.admissions[180])
        await assertWriterThrowsError(try await first!.appendRemuxVideoAwaitingReadiness(pending,
            ticket: fixture.boundary.issueRemuxVideoAppend(for: pending, writerBinding: fixture.binding))) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        let continuation = try await first!.finishWriterWindow()
        XCTAssertEqual(first!.terminalReceipt?.terminalReason, .finished)
        XCTAssertEqual(first!.terminalReceipt?.inputCount, 180)
        XCTAssertEqual(first!.usage.mediaCallbackCount, 1)
        XCTAssertEqual(first!.usage.lastNativeFragment?.sequence, 1)
        XCTAssertEqual(first!.usage.segmentEvidenceCount, 0)
        XCTAssertGreaterThanOrEqual(first!.usage.liveInputCount, retainedIDRCount)
        XCTAssertGreaterThanOrEqual(first!.usage.liveInputBytes, retainedBytes)
        first = nil
        XCTAssertNil(weakFirst.value)
        let nextBinding = Task17Fixtures.rolloverBinding(from: fixture.binding, writerIdentity: .init(rawValue: 81_201))
        let nextFactory = Task17FakeSystemWriterFactory()
        let next = try Task17Fixtures.makeWriter(seed: 81_201, kind: .video,
            writerBinding: nextBinding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: nextFactory, ownershipLimits: nil,
            writerWindowContinuation: continuation, releaseTransfersImmediately: true)
        defer { _ = next.cancel() }
        try next.installVideoCapacityWakeup(wakeup)
        try next.start(at: CMTime(value: 10, timescale: 1))
        XCTAssertEqual(nextFactory.configurations.first?.initialMovieFragmentSequenceNumber, 2)
        XCTAssertEqual(next.usage.liveInputCount, retainedIDRCount)
        XCTAssertEqual(next.usage.liveInputBytes, retainedBytes)
        // Same parameters, timing and admitted rate are insufficient: capacity
        // evidence must remain bound to the actual predecessor format authority.
        let foreignBuilder = try HLSVideoRemuxSubmissionBuilder(reference: fixture.timed[180],
            admission: fixture.admissions[180], writerBinding: nextBinding)
        let foreign = try foreignBuilder.makeSubmission(for: fixture.timed[180], admission: fixture.admissions[180])
        let foreignTicket = try fixture.boundary.issueRemuxVideoAppend(for: foreign, writerBinding: nextBinding)
        let beforeForeign = next.usage
        XCTAssertThrowsError(try next.appendRemuxVideo(foreign, ticket: foreignTicket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
        }
        XCTAssertEqual(next.usage, beforeForeign)
        XCTAssertNil(foreignTicket.committedBoundary)
        var attempt = try pending.claimWriterAttempt(binding: nextBinding,
            admission: XCTUnwrap(next.writerWindowAdmission))
        for index in 0..<2 {
            let before = next.usage
            let boundaryBefore = fixture.boundary.usage
            let ticket = try fixture.boundary.issueRemuxVideoAppend(for: attempt)
            XCTAssertThrowsError(try next.appendRemuxVideo(attempt, ticket: ticket)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .predecessorInputCapacityPending)
            }
            XCTAssertEqual(next.usage, before)
            XCTAssertEqual(fixture.boundary.usage, boundaryBefore)
            XCTAssertNil(ticket.committedBoundary)
            XCTAssertEqual(nextFactory.lastWriter?.appendCount, 0)
            XCTAssertEqual(nextFactory.lastWriter?.cancelCount, 0)
            XCTAssertEqual(lastAliases.count, retainedIDRCount)
            if index == 0 { aliases.releaseAll() }
            XCTAssertEqual(next.usage.liveInputCount, retainedIDRCount)
            XCTAssertEqual(next.usage.liveInputBytes, retainedBytes)
            attempt = try pending.claimWriterAttempt(binding: nextBinding)
        }
        let pendingIdentity = attempt.pendingIdentity
        let waitingAttempt = attempt
        let boundary = Task17BoundaryHolder(fixture.boundary)
        let completed = Task17LockedBool()
        let append = Task {
            defer { completed.setTrue() }
            try await next.appendRemuxVideoAwaitingPredecessorCapacity(
                waitingAttempt, boundary: boundary.value, wakeup: wakeup)
        }
        defer { append.cancel() }
        let waitLimit = Date().addingTimeInterval(2)
        while !wakeup.isWaitingForTesting && Date() < waitLimit { await Task.yield() }
        XCTAssertTrue(wakeup.isWaitingForTesting)
        XCTAssertTrue(clock.hasScheduledDeadlineTimer)
        if !wakeup.isWaitingForTesting { append.cancel() }
        XCTAssertEqual(nextFactory.lastWriter?.appendCount, 0)
        XCTAssertEqual(next.usage.liveInputBytes, retainedBytes)
        XCTAssertNil(weakFirst.value, "The production capacity wait must not retain its predecessor")
        let revisionBeforeRelease = wakeup.currentRevision
        lastAliases.releaseAll()
        XCTAssertGreaterThan(wakeup.currentRevision, revisionBeforeRelease,
            "The actual predecessor native backing must signal the wakeup installed before its first append")
        try await task17AwaitVideoCapacityResult(append, completed: completed, clock: clock)
        XCTAssertEqual(waitingAttempt.pendingIdentity, pendingIdentity)
        XCTAssertEqual(pendingIdentity, ObjectIdentifier(pending))
        XCTAssertFalse(wakeup.isWaitingForTesting)
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
        XCTAssertThrowsError(try pending.claimWriterAttempt(binding: nextBinding),
            "The production retry must consume the original pending AU exactly once")
        XCTAssertEqual(nextFactory.configurations.count, 1)
        XCTAssertEqual(nextFactory.lastWriter?.appendCount, 1)
        XCTAssertEqual(next.usage.liveInputCount, 1)
        _ = next.cancel()
        XCTAssertEqual(next.usage.liveInputBytes, 0)
        XCTAssertEqual(next.usage.inputAllocationCount, next.usage.inputReleaseCount)
    }
#endif

    func testDefaultNativeInputObservationDoesNotRetainPaidBacking() throws {
        let factory = Task17FakeSystemWriterFactory()
        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero,
            videoMode: .passthrough))
        let fixture = try Task17Fixtures.realH264Sample()
        let writer = try Task17Fixtures.makeWriter(seed: 80_690, kind: .video,
            sourceFormatHint: fixture.format, boundary: boundary, factory: factory,
            ownershipLimits: nil, releaseTransfersImmediately: true)
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
#if DEBUG
        XCTAssertThrowsError(try writer.observeNativeInputAliasesForTesting { _ in
            XCTFail("an observer installed after start must never run")
        })
#endif
        try XCTUnwrap(factory.lastWriter).setRetainsInputs(false)
        let output = Task17Fixtures.videoOutput(fixture: fixture, generation: 1,
            accessUnitID: 1, sequenceNumber: 1)
        try writer.appendVideo(output,
            ticket: boundary.issueVideoAppend(for: output, writerBinding: writer.binding))
        XCTAssertEqual(writer.usage.inputAllocationCount, 1)
        XCTAssertEqual(writer.usage.inputReleaseCount, 1)
        XCTAssertEqual(writer.usage.liveInputCount, 0,
            "the default path must not retain the paid wrapper after the adapter releases it")
    }

#if DEBUG

    func testEncodedVideoCapacityRecoveryReusesPendingOutputAfterLastNativeAliasRelease() async throws {
        let harness = try await Task17VideoCapacityHarness.make(mode: .encoded, seed: 81_300)
        defer { harness.close() }
        let pending = try XCTUnwrap(harness.encodedOutput)
        let identity = try SegmentBoundaryCoordinator.videoIdentity(pending)
        let before = harness.writer.usage
        let boundaryBefore = harness.boundary.usage
        let completed = Task17LockedBool()
        let append = Task {
            defer { completed.setTrue() }
            try await harness.appendPending()
        }
        defer { append.cancel() }
        await harness.awaitCapacityWait()
        XCTAssertNil(harness.predecessor.value)
        XCTAssertEqual(harness.writer.usage, before)
        XCTAssertEqual(harness.boundary.usage, boundaryBefore)
        XCTAssertEqual(harness.successorFactory.configurations.count, 1)
        XCTAssertEqual(harness.native.appendCount, 0)
        XCTAssertEqual(harness.native.cancelCount, 0)
        let revision = harness.wakeup.currentRevision
        harness.aliases.releaseAll()
        XCTAssertEqual(harness.wakeup.currentRevision, revision,
            "Dropping one reference must not credit the still-live native backing")
        XCTAssertEqual(harness.writer.usage.liveInputCount, 2)
        XCTAssertEqual(harness.native.appendCount, 0)
        harness.lastAliases.releaseAll()
        try await task17AwaitVideoCapacityResult(append, completed: completed, clock: harness.clock)
        XCTAssertGreaterThan(harness.wakeup.currentRevision, revision)
        XCTAssertEqual(try SegmentBoundaryCoordinator.videoIdentity(pending), identity)
        XCTAssertEqual(harness.native.appendCount, 1)
        XCTAssertEqual(harness.native.capturedPayloads, [harness.payload])
        XCTAssertEqual(harness.writer.usage.inputAllocationCount, before.inputAllocationCount + 1)
        XCTAssertEqual(harness.writer.usage.liveInputCount, 1)
        XCTAssertEqual(harness.successorFactory.configurations.count, 1)
        XCTAssertFalse(harness.clock.hasScheduledDeadlineTimer)
    }

    func testRealPredecessorReleaseBeforeWaiterInstallationIsNotLost() async throws {
        for mode in Task17VideoCapacityHarness.Mode.allCases {
            let harness = try await Task17VideoCapacityHarness.make(mode: mode, seed: 81_350 + mode.rawValue)
            defer { harness.close() }
            let revision = harness.wakeup.currentRevision
            if let attempt = harness.attempt {
                let ticket = try harness.boundary.issueRemuxVideoAppend(for: attempt)
                XCTAssertThrowsError(try harness.writer.appendRemuxVideo(attempt, ticket: ticket)) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .predecessorInputCapacityPending)
                }
                XCTAssertNil(ticket.committedBoundary)
            } else {
                let output = try XCTUnwrap(harness.encodedOutput)
                let ticket = try harness.boundary.issueVideoAppend(for: output, writerBinding: harness.writer.binding)
                XCTAssertThrowsError(try harness.writer.appendVideo(output, ticket: ticket)) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .predecessorInputCapacityPending)
                }
                XCTAssertNil(ticket.committedBoundary)
            }
            XCTAssertFalse(harness.wakeup.isWaitingForTesting)
            XCTAssertEqual(harness.native.appendCount, 0)
            harness.aliases.releaseAll()
            harness.lastAliases.releaseAll()
            XCTAssertGreaterThan(harness.wakeup.currentRevision, revision)
            let completed = Task17LockedBool()
            let wait = Task {
                defer { completed.setTrue() }
                return try await harness.wakeup.wait(after: revision, until: harness.wakeup.makeDeadline())
            }
            let changed = try await task17AwaitVideoCapacityResult(
                wait, completed: completed, clock: harness.clock)
            XCTAssertTrue(changed, "A real native release between preflight and waiter registration must remain visible")
            XCTAssertFalse(harness.clock.hasScheduledDeadlineTimer)
            if let pending = harness.pending {
                let retry = try pending.claimWriterAttempt(binding: harness.writer.binding)
                try await harness.writer.appendRemuxVideoAwaitingPredecessorCapacity(
                    retry, boundary: harness.boundary, wakeup: harness.wakeup)
                XCTAssertEqual(retry.pendingIdentity, ObjectIdentifier(pending))
            } else {
                try await harness.appendPending()
            }
            XCTAssertEqual(harness.native.appendCount, 1)
            XCTAssertEqual(harness.successorFactory.configurations.count, 1)
            XCTAssertNil(harness.predecessor.value)
        }
    }

    func testVideoCapacityCancellationPreservesNativeOccupancyUntilFinalAliasRelease() async throws {
        for mode in Task17VideoCapacityHarness.Mode.allCases {
            let harness = try await Task17VideoCapacityHarness.make(mode: mode, seed: 81_310 + mode.rawValue)
            defer { harness.close() }
            let before = harness.writer.usage
            let append = Task { try await harness.appendPending() }
            await harness.awaitCapacityWait()
            XCTAssertNil(harness.predecessor.value)
            append.cancel()
            await assertWriterThrowsError(try await append.value) { XCTAssertTrue($0 is CancellationError) }
            _ = harness.writer.cancel()
            XCTAssertFalse(harness.wakeup.isWaitingForTesting)
            XCTAssertFalse(harness.clock.hasScheduledDeadlineTimer)
            XCTAssertEqual(harness.writer.usage.liveInputCount, before.liveInputCount)
            XCTAssertEqual(harness.writer.usage.liveInputBytes, before.liveInputBytes)
            XCTAssertEqual(harness.writer.usage.inputAllocationCount, before.inputAllocationCount)
            XCTAssertEqual(harness.native.appendCount, 0)
            harness.aliases.releaseAll()
            XCTAssertEqual(harness.writer.usage.liveInputCount, 2)
            harness.lastAliases.releaseAll()
            XCTAssertEqual(harness.writer.usage.liveInputCount, 0)
            XCTAssertEqual(harness.writer.usage.liveInputBytes, 0)
            XCTAssertEqual(harness.writer.usage.inputAllocationCount, harness.writer.usage.inputReleaseCount)
        }
    }

    func testVideoCapacityRetryKeepsOriginalFiveSecondDeadlineAcrossWakeups() async throws {
        for mode in Task17VideoCapacityHarness.Mode.allCases {
            let harness = try await Task17VideoCapacityHarness.make(mode: mode, seed: 81_320 + mode.rawValue)
            defer { harness.close() }
            let before = harness.writer.usage
            let completed = Task17LockedBool()
            let append = Task {
                defer { completed.setTrue() }
                try await harness.appendPending()
            }
            defer { append.cancel() }
            await harness.awaitCapacityWait()
            harness.clock.set(4_000_000_000)
            // A coalesced/spurious signal prompts a new attempt, never a new budget.
            harness.wakeup.signal()
            await harness.awaitCapacityWait()
            XCTAssertFalse(completed.value)
            XCTAssertEqual(harness.writer.usage, before)
            XCTAssertEqual(harness.native.appendCount, 0)
            harness.clock.set(5_000_000_000)
            let limit = Date().addingTimeInterval(2)
            while !completed.value && Date() < limit { await Task.yield() }
            XCTAssertTrue(completed.value, "A retry must not extend the original five-second deadline")
            if !completed.value { append.cancel() }
            await assertWriterThrowsError(try await append.value) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .predecessorInputCapacityPending)
            }
            XCTAssertEqual(harness.clock.deadlineTimerDeliveryCount, 1)
            XCTAssertFalse(harness.clock.hasScheduledDeadlineTimer)
            XCTAssertEqual(harness.writer.usage.liveInputCount, 2)
            XCTAssertEqual(harness.writer.usage.liveInputBytes, before.liveInputBytes)
            XCTAssertEqual(harness.successorFactory.configurations.count, 1)
            XCTAssertNil(harness.predecessor.value)
            _ = harness.writer.cancel()
            harness.aliases.releaseAll()
            XCTAssertEqual(harness.writer.usage.liveInputCount, 2)
            harness.lastAliases.releaseAll()
            XCTAssertEqual(harness.writer.usage.liveInputCount, 0)
            XCTAssertEqual(harness.writer.usage.liveInputBytes, 0)
        }
    }

    func testVideoCapacityRejectsImpossibleEmptyReserveWithoutInstallingWaiter() async throws {
        for mode in Task17VideoCapacityHarness.Mode.allCases {
            for keepsPredecessorAlias in [true, false] {
                let scenario: UInt64 = keepsPredecessorAlias ? 0 : 1
                let harness = try await Task17VideoCapacityHarness.make(
                    mode: mode, seed: 81_330 + mode.rawValue * 2 + scenario, predecessorCapacity: 2)
                defer { harness.close() }
                XCTAssertEqual(harness.native.calls.filter { $0 == .start }.count, 1,
                    "Reach the started successor, not a rejected predecessor configuration")
                XCTAssertEqual(harness.writer.usage.liveInputCount, 1)
                XCTAssertEqual(harness.aliases.count, 1)
                XCTAssertEqual(harness.lastAliases.count, 1)
                if !keepsPredecessorAlias {
                    harness.aliases.releaseAll()
                    XCTAssertEqual(harness.writer.usage.liveInputCount, 1)
                    harness.lastAliases.releaseAll()
                    XCTAssertEqual(harness.writer.usage.liveInputCount, 0)
                    XCTAssertEqual(harness.writer.usage.liveInputBytes, 0)
                }
                // The successor needs three slots but inherits capacity two.
                // A live predecessor must not misclassify this as retryable;
                // releasing every real alias must not make it admissible either.
                let before = harness.writer.usage
                await assertWriterThrowsError(try await harness.appendPendingWithoutCapacityWait()) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
                }
                XCTAssertFalse(harness.wakeup.isWaitingForTesting)
                XCTAssertFalse(harness.clock.hasScheduledDeadlineTimer)
                XCTAssertEqual(harness.native.appendCount, 0)
                XCTAssertEqual(harness.writer.usage, before)
                XCTAssertEqual(harness.successorFactory.configurations.count, 1)
            }
        }
    }

    func testRemuxCapacityRejectsOversizedPendingInputWithoutInstallingWaiter() async throws {
        // Larger than even the admitted maximum 81.6 Mbit/s three-frame reserve.
        let harness = try await Task17VideoCapacityHarness.make(
            mode: .remux, seed: 81_340, pendingPayloadByteCount: 32 * 1_024 * 1_024)
        defer { harness.close() }
        let before = harness.writer.usage
        let pending = try XCTUnwrap(harness.pending)
        let budget = try WriterRemuxByteBudget(segmentInputCount: 1,
            declaredBitsPerSecond: pending.admission.bitrateEnvelope.declaredBitsPerSecond,
            frameDuration: pending.duration)
        XCTAssertGreaterThan(pending.remuxPayloadByteCount + 64, budget.maximumSegmentBytes)
        XCTAssertLessThan(pending.remuxPayloadByteCount, AnnexBScanner.maximumAccessUnitBytes)
        await assertWriterThrowsError(try await harness.appendPendingWithoutCapacityWait()) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
        }
        XCTAssertFalse(harness.wakeup.isWaitingForTesting)
        XCTAssertFalse(harness.clock.hasScheduledDeadlineTimer)
        XCTAssertEqual(harness.native.appendCount, 0)
        XCTAssertEqual(harness.writer.usage, before)
        XCTAssertEqual(harness.successorFactory.configurations.count, 1)
    }
#endif

    func testDefaultWriterChecksPhysicalHeadroomAfterFlushAndFinishesWithoutEmptyFragment() async throws {
        for releaseOnFlush in [true, false] {
            let factory = Task17FakeSystemWriterFactory()
            let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero,
                videoMode: .passthrough, maximumPassthroughInterval: CMTime(value: 1, timescale: 1)))
            let format = try Task17Fixtures.realH264Sample().format
            let writer = try Task17Fixtures.makeWriter(seed: releaseOnFlush ? 79_010 : 79_011,
                kind: .video, sourceFormatHint: format, boundary: boundary, factory: factory,
                ownershipLimits: nil, releaseTransfersImmediately: true)
            defer { _ = writer.cancel() }
            try writer.start(at: .zero)
            let native = try XCTUnwrap(factory.lastWriter)
            func output(_ frame: Int) throws -> HLSVideoEncodedOutput {
                Task17Fixtures.videoOutput(fixture: try Task17Fixtures.realH264Sample(
                    presentationTimeStamp: CMTime(value: Int64(frame), timescale: 120),
                    duration: CMTime(value: 1, timescale: 120)), generation: 1,
                    accessUnitID: UInt64(frame + 1), sequenceNumber: UInt64(frame + 1))
            }
            for frame in 0..<600 {
                let sample = try output(frame)
                try writer.appendVideo(sample,
                    ticket: boundary.issueVideoAppend(for: sample, writerBinding: writer.binding))
            }
            XCTAssertEqual(writer.usage.liveInputCount, 600)
            native.setReleasesInputsOnFlush(releaseOnFlush)
            let next = try output(600)
            let ticket = try boundary.issueVideoAppend(for: next, writerBinding: writer.binding)
            if releaseOnFlush {
                try writer.appendVideo(next, ticket: ticket)
                XCTAssertEqual(writer.usage.liveInputCount, 1)
                XCTAssertNil(writer.usage.rolloverReason)
                XCTAssertEqual(factory.configurations.count, 1)
            } else {
                XCTAssertThrowsError(try writer.appendVideo(next, ticket: ticket)) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
                }
                XCTAssertEqual(writer.usage.liveInputCount, 600)
                XCTAssertEqual(writer.usage.segmentEvidenceCount, 0)
                let final = try await writer.finish()
                XCTAssertEqual(final.mediaCallbackCount, 5)
                XCTAssertEqual(final.inputCount, 600)
                XCTAssertEqual(writer.usage.liveInputCount, 0)
            }
        }
    }

    func testStableVideoWriterFlushesThreeHundredSecondsWithOneInitialization() throws {
        let factory = Task17FakeSystemWriterFactory()
        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero, videoMode: .passthrough))
        let first = try Task17Fixtures.realH264Sample()
        let writer = try Task17Fixtures.makeWriter(seed: 79_002, kind: .video,
            sourceFormatHint: first.format, boundary: boundary, factory: factory,
            ownershipLimits: nil, releaseTransfersImmediately: true)
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        let native = try XCTUnwrap(factory.lastWriter)
        native.setRetainsInputs(false)
        for frame in 0..<(300 * 50) {
            let fixture = try Task17Fixtures.realH264Sample(
                presentationTimeStamp: CMTime(value: Int64(frame), timescale: 50), duration: CMTime(value: 1, timescale: 50))
            let output = Task17Fixtures.videoOutput(fixture: fixture, generation: 1,
                accessUnitID: UInt64(frame + 1), sequenceNumber: UInt64(frame + 1))
            try writer.appendVideo(output,
                ticket: boundary.issueVideoAppend(for: output, writerBinding: writer.binding))
            XCTAssertEqual(writer.usage.liveInputCount, 0)
            XCTAssertLessThanOrEqual(writer.usage.segmentEvidenceCount, 50)
        }
        XCTAssertEqual(factory.configurations.count, 1)
        XCTAssertEqual(writer.usage.initializationCount, 1)
        XCTAssertEqual(native.calls.filter { $0 == .flush }.count, 299)
    }

    func testProductionVideoAdmissionRejects120pFiveSecondBoundaryBeforeFirstNativeAppend() throws {
        let fixture = try Task17Fixtures.realH264Sample(duration: CMTime(value: 1, timescale: 120))
        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero,
            videoMode: .passthrough, maximumPassthroughInterval: CMTime(value: 5, timescale: 1)))
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 80_103, kind: .video,
            sourceFormatHint: fixture.format, boundary: boundary, factory: factory, ownershipLimits: nil)
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        let output = Task17Fixtures.videoOutput(fixture: fixture, generation: 1, accessUnitID: 1, sequenceNumber: 1)
        let ticket = try boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
        let before = boundary.usage
        XCTAssertThrowsError(try writer.appendVideo(output, ticket: ticket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .invalidSystemConfiguration)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        XCTAssertEqual(writer.usage.liveInputCount, 0)
        XCTAssertEqual(writer.usage.segmentEvidenceCount, 0)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertEqual(boundary.usage, before)
    }

    func testAsyncPostNativeRecordFailureReleasesCompletedOperationWhileWriterRemainsAlive() async throws {
        for retainsAlias in [false, true] {
            for kind in [SegmentedFMP4TrackKind.ac3, .eac3] {
                let seed: UInt64 = kind == .ac3 ? 80_600 : 80_601
                let ac3 = kind == .ac3 ? try Task17AC3Harness(seed: seed) : nil
                let eac3 = kind == .eac3 ? try Task17EAC3Harness(seed: seed) : nil
                let coordinator = ac3?.coordinator ?? eac3!.coordinator
                let unit = try ac3?.makeAccessUnit(presentationTimeStamp: .zero)
                    ?? eac3!.makeSixMemberAccessUnit(presentationBase: .zero)
                let ledger = HLSDeliveryApplicationChargeLedger()
                let factory = Task17FakeSystemWriterFactory(blocksAppend: true)
                let writer = try Task17Fixtures.makeWriter(seed: seed, kind: kind,
                    sourceFormatHint: Task17Fixtures.compressedAudioFormat(for: unit),
                    compressedFormatConfiguration: unit.formatConfiguration, factory: factory,
                    recordAppendFailureOrdinal: 1, applicationLedger: ledger)
                try writer.start(at: .zero)
                let baseline = ledger.chargedBytes
                let ticket = try Task17Fixtures.compressedTicket(accessUnit: unit, writer: writer)
                let native = try XCTUnwrap(factory.lastWriter)
                let append = Task.detached {
                    try await writer.appendCompressedAwaitingReadiness(unit.writerSubmission,
                        coordinator: coordinator, ticket: ticket)
                }
                XCTAssertEqual(native.waitUntilAppendEntered(timeout: .now() + 2), .success)
                var alias: CMBlockBuffer? = retainsAlias ? try native.makeInputBlockAlias(at: 0) : nil
                let nativeCharge = unit.payload.count + HLSOwnedBlockAdmission.fixedOwnerMetadataBytes
                    + WriterInputAdmission.metadataBytes
                XCTAssertEqual(ledger.chargedBytes, baseline + nativeCharge + 768 + 256,
                    "the in-flight operation owns both real native backing and prepaid uncommitted evidence")
                native.releaseBlockedAppend()
                await assertWriterThrowsError(try await append.value) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .systemFailure)
                }
                let terminal = try XCTUnwrap(writer.terminalReceipt)
                XCTAssertEqual(terminal.terminalReason, .failed)
                XCTAssertEqual(terminal.inputCount, 0, "failed record must not advance committed accounting")
                XCTAssertEqual(native.appendCount, 1)
                XCTAssertEqual(native.cancelCount, 1)
                XCTAssertEqual(native.retainedInputSampleCount, 0)
                XCTAssertEqual(writer.usage.segmentEvidenceCount, 0)
                XCTAssertEqual(writer.usage.pendingCallbackCount, 0)
                XCTAssertEqual(writer.usage.inputAllocationCount, 1)
                XCTAssertEqual(writer.usage.liveInputCount, retainsAlias ? 1 : 0)
                XCTAssertEqual(writer.usage.inputReleaseCount, retainsAlias ? 0 : 1)
                XCTAssertEqual(ledger.chargedBytes, baseline + (retainsAlias ? nativeCharge : 0),
                    "the completed transaction must release its 1024-byte evidence reservation even with a native alias")
                XCTAssertEqual(coordinator.liveCompressedWriterSubmissionCount, retainsAlias ? 1 : 0)
                XCTAssertEqual(coordinator.claimedCompressedWriterSubmissionCount, 1)
                let leases = try unit.aggregationProof?.orderedAggregationLeaseIdentities.values
                    ?? [try XCTUnwrap(unit.directLeaseIdentity)]
                for lease in leases {
                    if retainsAlias { XCTAssertNotNil(coordinator.branchLeaseState(lease)) }
                    else { XCTAssertNil(coordinator.branchLeaseState(lease)) }
                }
                XCTAssertEqual(writer.cancel(), terminal)
                let cancelledAgain = await writer.cancelAwaitingCompletion()
                XCTAssertEqual(cancelledAgain, terminal)
                XCTAssertEqual(native.cancelCount, 1, "terminal cancellation is idempotent")
                XCTAssertEqual(ledger.chargedBytes, baseline + (retainsAlias ? nativeCharge : 0))
                if retainsAlias { XCTAssertNotNil(alias) }
                alias = nil
                XCTAssertEqual(writer.usage.liveInputCount, 0)
                XCTAssertEqual(writer.usage.inputReleaseCount, 1)
                XCTAssertEqual(ledger.chargedBytes, baseline)
                XCTAssertEqual(coordinator.liveCompressedWriterSubmissionCount, 0)
                for lease in leases { XCTAssertNil(coordinator.branchLeaseState(lease)) }
                XCTAssertEqual(unit.confirmWriterInputLastUse(using: coordinator), 0)
                XCTAssertEqual(writer.cancel(), terminal)
                XCTAssertEqual(writer.usage.inputReleaseCount, 1)
            }
        }
    }

    func testNativeWriterRejectsSynchronousInspectionBeforeAwaitedAdmission() async throws {
        let sample = try Task17Fixtures.realH264Sample()
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough))
        let writer = try Task17Fixtures.makeWriter(seed: 92_105, kind: .video,
            sourceFormatHint: sample.format, boundary: boundary)
        let output = Task17Fixtures.videoOutput(fixture: sample,
            generation: 92_105, accessUnitID: 92_106, sequenceNumber: 92_107)
        try writer.start(at: .zero)
        let inspectionTicket = try boundary.issueVideoAppend(for: output,
            writerBinding: writer.binding)
        XCTAssertThrowsError(try writer.appendVideo(output, ticket: inspectionTicket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .illegalState)
        }
        XCTAssertNil(inspectionTicket.committedBoundary)
        XCTAssertNil(writer.terminalReceipt)
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
        try await writer.appendVideoAwaitingReadiness(output,
            ticket: boundary.issueVideoAppend(for: output, writerBinding: writer.binding))
        let terminal = try await writer.finish()
        XCTAssertEqual(terminal.terminalReason, .finished)
        XCTAssertEqual(terminal.inputCount, 1)
    }

    func testWriterGraphDeinitializesWithoutExplicitClose() throws {
        let factory = Task17FakeSystemWriterFactory(defersMediaCallback: true)
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1))
        )
        Task17BoundaryRegistry.shared.install(
            boundary,
            for: Task17Fixtures.binding(seed: 2_000).writerIdentity
        )
        var relay: SegmentReportRelay? = SegmentReportRelay(
            binding: Task17Fixtures.binding(seed: 2_000),
            limits: .audio,
            capacity: 8,
            objectSink: { _ in }
        )
        weak var weakRelay: SegmentReportRelay?
        weakRelay = relay
        weak var weakWriter: SegmentedFMP4Writer?
        weak var weakSystemWriter: Task17FakeSystemWriter?
        autoreleasepool {
            var writer: SegmentedFMP4Writer? = try? SegmentedFMP4Writer(
                binding: Task17Fixtures.binding(seed: 2_000),
                trackKind: .aac,
                sourceFormatHint: Task17Fixtures.audioFormat(),
                boundarySession: boundary.session,
                compressedFormatConfiguration: nil,
                relay: relay!,
                systemFactory: factory
            )
            weakWriter = writer
            weakSystemWriter = factory.lastWriter
            try? writer?.start(at: CMTime(value: 10, timescale: 1))
            if let writer, let epoch = try? Task17Fixtures.aacEpoch(bufferCount: 1) {
                try? writer.appendAACEncodedEpoch(
                    epoch,
                    coordinator: try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
                )
            }
            writer = nil
        }
        relay = nil
        XCTAssertNil(weakWriter)
        XCTAssertNil(weakSystemWriter)
        XCTAssertNil(weakRelay)
        XCTAssertNil(factory.delegateObjectIdentifiers.last ?? nil)
    }

    func testWriterLaneCancelsRealSystemBeforeFailureReleaseAndSerializesAppendAgainstCancel() throws {
        let failedFactory = Task17FakeSystemWriterFactory(failurePoint: .append)
        let failedFixture = try Task17Fixtures.realH264Sample()
        let failedBoundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let failedWriter = try Task17Fixtures.makeWriter(
            seed: 2_300,
            kind: .video,
            sourceFormatHint: failedFixture.format,
            boundary: failedBoundary,
            factory: failedFactory
        )
        let failedOutput = Task17Fixtures.videoOutput(
            fixture: failedFixture,
            generation: 61,
            accessUnitID: 71,
            sequenceNumber: 81
        )
        try failedWriter.start(at: .zero)
        let failedTicket = try failedBoundary.issueVideoAppend(
            for: failedOutput,
            writerBinding: failedWriter.binding
        )
        XCTAssertThrowsError(try failedWriter.appendVideo(failedOutput, ticket: failedTicket))
        XCTAssertEqual(Array(failedFactory.lastWriter?.calls.suffix(2) ?? []), [.append, .cancel])
        XCTAssertTrue(failedFactory.lastWriter?.isTerminal == true)
        XCTAssertEqual(failedWriter.terminalReceipt?.terminalReason, .failed)

        let compressedHarness = try Task17AC3Harness(seed: 2_305)
        let compressedUnit = try compressedHarness.makeAccessUnit(presentationTimeStamp: .zero)
        let compressedLease = try XCTUnwrap(compressedUnit.directLeaseIdentity)
        let compressedFactory = Task17FakeSystemWriterFactory(failurePoint: .append)
        let compressedWriter = try Task17Fixtures.makeWriter(
            seed: 2_305,
            kind: .ac3,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: compressedUnit),
            compressedFormatConfiguration: compressedUnit.formatConfiguration,
            factory: compressedFactory
        )
        let compressedBoundary = try XCTUnwrap(
            Task17BoundaryRegistry.shared.boundary(for: compressedWriter.binding.writerIdentity)
        )
        try compressedBoundary.registerAudioRendition(
            compressedWriter.binding.renditionIdentity,
            accessUnit: .ac3(sampleRate: 48_000),
            firstEffectiveStart: .zero
        )
        try compressedWriter.start(at: .zero)
        XCTAssertEqual(compressedHarness.coordinator.branchLeaseState(compressedLease),
                       .transferred(.compressedAccessUnit(try XCTUnwrap(compressedUnit.directBundleIdentity))))
        XCTAssertThrowsError(try compressedWriter.appendCompressed(
            compressedUnit.writerSubmission,
            coordinator: compressedHarness.coordinator,
            ticket: try compressedBoundary.issueCompressedAudioAppend(
                for: compressedUnit,
                writerBinding: compressedWriter.binding
            )
        ))
        XCTAssertEqual(Array(compressedFactory.lastWriter?.calls.suffix(2) ?? []), [.append, .cancel])
        XCTAssertTrue(compressedFactory.lastWriter?.isTerminal == true)
        XCTAssertNil(compressedHarness.coordinator.branchLeaseState(compressedLease),
                     "native 取消完成后应移除已退役的 proof")
        XCTAssertEqual(compressedUnit.confirmWriterTerminal(using: compressedHarness.coordinator), 0)

        let blockedFactory = Task17FakeSystemWriterFactory(blocksAppend: true)
        let blockedFixture = try Task17Fixtures.realH264Sample()
        let blockedBoundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let blockedWriter = try Task17Fixtures.makeWriter(
            seed: 2_301,
            kind: .video,
            sourceFormatHint: blockedFixture.format,
            boundary: blockedBoundary,
            factory: blockedFactory
        )
        let blockedOutput = Task17Fixtures.videoOutput(
            fixture: blockedFixture,
            generation: 62,
            accessUnitID: 72,
            sequenceNumber: 82
        )
        try blockedWriter.start(at: .zero)
        let blockedTicket = try blockedBoundary.issueVideoAppend(
            for: blockedOutput,
            writerBinding: blockedWriter.binding
        )
        let appendDone = expectation(description: "append 已结束")
        DispatchQueue.global().async {
            try? blockedWriter.appendVideo(blockedOutput, ticket: blockedTicket)
            appendDone.fulfill()
        }
        XCTAssertEqual(blockedFactory.lastWriter?.waitUntilAppendEntered(timeout: .now() + 2), .success)
        let cancelDone = expectation(description: "cancel 已结束")
        DispatchQueue.global().async {
            _ = blockedWriter.cancel()
            cancelDone.fulfill()
        }
        usleep(20_000)
        XCTAssertEqual(blockedFactory.lastWriter?.calls, [.start, .append])
        blockedFactory.lastWriter?.releaseBlockedAppend()
        wait(for: [appendDone, cancelDone], timeout: 2)
        XCTAssertEqual(Array(blockedFactory.lastWriter?.calls.suffix(2) ?? []), [.append, .cancel])
        XCTAssertEqual(blockedFactory.lastWriter?.cancelCount, 1)
    }

    func testFinishCancelCallbackDisorderAndFatalRejectionConvergeExactlyOnce() async throws {
        let cancelFactory = Task17FakeSystemWriterFactory(defersFinish: true, defersMediaCallback: true)
        let cancelCollector = Task17ObjectCollector()
        let cancelFixture = try Task17TerminalVideoFixture(
            seed: 2_400,
            factory: cancelFactory,
            collector: cancelCollector
        )
        let cancelWriter = cancelFixture.writer
        try cancelFixture.append()
        let finishResult = Task { () -> Result<SegmentedFMP4WriterTerminalReceipt, Error> in
            do { return .success(try await cancelWriter.finish()) }
            catch { return .failure(error) }
        }
        XCTAssertEqual(cancelFactory.lastWriter?.waitUntilFinishRequested(timeout: .now() + 2), .success)
        let cancelled = cancelWriter.cancel()
        switch await finishResult.value {
        case .success:
            XCTFail("取消必须恢复正在等待的 finish，并返回取消错误")
        case let .failure(error):
            XCTAssertTrue(error is CancellationError)
        }
        cancelFactory.lastWriter?.completeFinish(success: true)
        cancelFactory.lastWriter?.emitDeferredMediaCallbacks()
        XCTAssertEqual(cancelled.terminalReason, .cancelled)
        XCTAssertEqual(cancelled.inputCount, 1)
        XCTAssertEqual(cancelled.initializationCallbackCount, 1)
        XCTAssertEqual(cancelled.mediaCallbackCount, 0)
        XCTAssertEqual(cancelFactory.lastWriter?.cancelCount, 1)
        XCTAssertEqual(cancelWriter.cancel(), cancelled)
        XCTAssertTrue(cancelCollector.objects.filter { $0.kind == .media }.isEmpty)
        XCTAssertEqual(cancelWriter.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertEqual(cancelWriter.usage.pendingCallbackCount, 0)

        let disorderFactory = Task17FakeSystemWriterFactory(
            defersFinish: true,
            defersMediaCallback: true,
            defersInitializationCallback: true
        )
        let disorderCollector = Task17ObjectCollector()
        let disorderFixture = try Task17TerminalVideoFixture(
            seed: 2_401,
            factory: disorderFactory,
            collector: disorderCollector
        )
        let disorderWriter = disorderFixture.writer
        try disorderFixture.append()
        let disorderNative = try XCTUnwrap(disorderFactory.lastWriter)
        var disorderAlias: CMBlockBuffer? = try disorderNative.makeInputBlockAlias(at: 0)
        let disorderFinish = Task { try await disorderWriter.finish() }
        XCTAssertEqual(disorderFactory.lastWriter?.waitUntilFinishRequested(timeout: .now() + 2), .success)
        disorderFactory.lastWriter?.completeFinish(success: true)
        disorderFactory.lastWriter?.emitDeferredMediaCallbacks()
        await Task.yield()
        XCTAssertNil(disorderWriter.terminalReceipt)
        XCTAssertEqual(disorderWriter.usage.pendingCallbackCount, 1)
        XCTAssertEqual(disorderNative.retainedInputSampleCount, 0,
            "The final media callback releases native sample headers before deferred initialization")
        XCTAssertEqual(disorderWriter.usage.retainedTerminalOwnershipCount, 1)
        disorderFactory.lastWriter?.emitDeferredInitializationCallback()
        let disorderReceipt = try await disorderFinish.value
        XCTAssertEqual(disorderReceipt.terminalReason, .finished)
        XCTAssertEqual(disorderReceipt.inputCount, 1)
        XCTAssertEqual(disorderReceipt.initializationCallbackCount, 1)
        XCTAssertEqual(disorderReceipt.mediaCallbackCount, 1)
        XCTAssertEqual(disorderCollector.objects.filter { $0.kind == .media }.count, 1)
        XCTAssertEqual(disorderWriter.usage.retainedTerminalOwnershipCount, 1,
            "Successful finish cannot release the surviving block alias")
        XCTAssertNotNil(disorderAlias)
        disorderAlias = nil
        XCTAssertEqual(disorderWriter.usage.retainedTerminalOwnershipCount, 0)
        disorderFactory.lastWriter?.emitMedia()
        disorderFactory.lastWriter?.emitDeferredInitializationCallback()
        XCTAssertEqual(disorderWriter.cancel(), disorderReceipt)
        XCTAssertEqual(disorderFactory.lastWriter?.cancelCount, 0)
        XCTAssertEqual(disorderCollector.objects.filter { $0.kind == .media }.count, 1)

        let rejectionFactory = Task17FakeSystemWriterFactory(defersFinish: true, defersMediaCallback: true)
        let rejectionCollector = Task17ObjectCollector()
        let rejectionFixture = try Task17TerminalVideoFixture(
            seed: 2_402,
            factory: rejectionFactory,
            collector: rejectionCollector,
            limits: FMP4WriterLimits(
                writerSoftSegmentCount: 1,
                writerHardSegmentCount: 3,
                writerSoftByteCount: 32,
                writerHardByteCount: 64
            )
        )
        let rejectionWriter = rejectionFixture.writer
        let rejectionTask = Task { try await rejectionWriter.finish() }
        XCTAssertEqual(rejectionFactory.lastWriter?.waitUntilFinishRequested(timeout: .now() + 2), .success)
        rejectionFactory.lastWriter?.emitMedia(bytes: Data(repeating: 0x7f, count: 65))
        do {
            _ = try await rejectionTask.value
            XCTFail("超限 callback 必须终结 candidate")
        } catch {
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .systemFailure)
        }
        XCTAssertTrue(rejectionFactory.lastWriter?.isTerminal == true)
        XCTAssertEqual(rejectionFactory.lastWriter?.cancelCount, 1)
        let rejectionReceipt = try XCTUnwrap(rejectionWriter.terminalReceipt)
        XCTAssertEqual(rejectionReceipt.terminalReason, .failed)
        XCTAssertEqual(rejectionReceipt.mediaCallbackCount, 0)
        rejectionFactory.lastWriter?.emitMedia(bytes: Data([1]))
        rejectionFactory.lastWriter?.completeFinish(success: true)
        XCTAssertEqual(rejectionWriter.cancel(), rejectionReceipt)
        XCTAssertEqual(rejectionFactory.lastWriter?.cancelCount, 1)
        XCTAssertTrue(rejectionCollector.objects.filter { $0.kind == .media }.isEmpty)
        XCTAssertEqual(rejectionWriter.usage.pendingCallbackCount, 0)

        let identityFactory = Task17FakeSystemWriterFactory(defersFinish: true, defersMediaCallback: true)
        let identityCollector = Task17ObjectCollector()
        let identityFixture = try Task17TerminalVideoFixture(
            seed: 2_403, factory: identityFactory, collector: identityCollector)
        let identityWriter = identityFixture.writer
        let identityTask = Task { try await identityWriter.finish() }
        XCTAssertEqual(identityFactory.lastWriter?.waitUntilFinishRequested(timeout: .now() + 2), .success)
        identityFactory.lastWriter?.emitMedia(
            bytes: Data([1, 2, 3]),
            writerObjectIdentity: ObjectIdentifier(Task17ForeignSystemWriterIdentity.shared)
        )
        do {
            _ = try await identityTask.value
            XCTFail("callback writer identity 不匹配必须终结 candidate")
        } catch {
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .systemFailure)
        }
        XCTAssertEqual(identityFactory.lastWriter?.cancelCount, 1)
        let identityReceipt = try XCTUnwrap(identityWriter.terminalReceipt)
        XCTAssertEqual(identityReceipt.terminalReason, .failed)
        XCTAssertEqual(identityReceipt.mediaCallbackCount, 0)
        identityFactory.lastWriter?.completeFinish(success: true)
        identityFactory.lastWriter?.emitMedia()
        XCTAssertEqual(identityWriter.cancel(), identityReceipt)
        XCTAssertEqual(identityFactory.lastWriter?.cancelCount, 1)
        XCTAssertTrue(identityCollector.objects.filter { $0.kind == .media }.isEmpty)
    }

    func testBoundedLedgersRejectFourthRendition641stAACBufferAndSequenceOverflow() throws {
        let start = CMTime(value: 10, timescale: 1)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        for raw in 1...3 {
            try boundary.registerAudioRendition(
                .init(rawValue: UInt64(raw)),
                accessUnit: .aac(sampleRate: 48_000),
                firstEffectiveStart: start
            )
        }
        XCTAssertThrowsError(try boundary.registerAudioRendition(
            .init(rawValue: 4),
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: start
        )) { error in
            XCTAssertEqual(error as? SegmentBoundaryFailure, .renditionCapacityExceeded)
        }
        for second in 1...64 {
            _ = try boundary.inspectAudioBoundary(
                rendition: .init(rawValue: 1),
                at: CMTime(value: Int64(10 + second), timescale: 1)
            )
        }
        XCTAssertLessThanOrEqual(boundary.inspectionUsage.commonBoundarySlotCount, 4)
        XCTAssertEqual(boundary.inspectionUsage.lastLogicalSequence, 64)

        let overflow = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: start),
            sequenceAllocator: SegmentSequenceAllocator(initialValue: UInt64.max)
        )
        try overflow.registerAudioRendition(
            .init(rawValue: 1),
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: start
        )
        XCTAssertThrowsError(try overflow.inspectAudioBoundary(
            rendition: .init(rawValue: 1),
            at: CMTime(value: 11, timescale: 1)
        )) { error in
            XCTAssertEqual(error as? SegmentBoundaryFailure, .arithmeticOverflow)
        }

        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 641, outputBase: start)
        let factory = Task17FakeSystemWriterFactory()
        let writerBoundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        let writer = try Task17Fixtures.makeWriter(
            seed: 2_800,
            kind: .aac,
            sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            boundary: writerBoundary,
            factory: factory,
            ownershipLimits: .audio
        )
        try writerBoundary.registerAudioRendition(
            writer.binding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: start
        )
        try writer.start(at: start)
        let usageBeforeRejectedInput = writer.usage
        let boundaryBeforeRejectedInput = writerBoundary.usage
        XCTAssertThrowsError(try writer.appendAACEncodedEpoch(
            epoch,
            coordinator: writerBoundary
        )) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .inputEvidenceCapacityExceeded)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        XCTAssertEqual(factory.lastWriter?.cancelCount, 0)
        XCTAssertEqual(writer.usage, usageBeforeRejectedInput)
        XCTAssertEqual(writerBoundary.usage, boundaryBeforeRejectedInput)
        XCTAssertNil(writer.terminalReceipt, "容量预检拒绝不得终结仍可使用的 writer")
        _ = writer.cancel()
    }

    func testVideoWriterCapacityAccommodatesHighFrameRateSegment() throws {
        let start = CMTime(value: 0, timescale: 90_000)
        let frameDuration = CMTime(value: 450, timescale: 90_000) // 5ms per frame, 130 frames = 650ms < 1s
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: start, videoMode: .passthrough, maximumPassthroughInterval: CMTime(value: 1, timescale: 1))
        )
        let factory = Task17FakeSystemWriterFactory()
        let initialSample = try Task17Fixtures.realH264Sample(presentationTimeStamp: start, duration: frameDuration)
        let writer = try Task17Fixtures.makeWriter(
            seed: 3_950,
            kind: .video,
            sourceFormatHint: initialSample.format,
            boundary: boundary,
            factory: factory, ownershipLimits: nil
        )
        try writer.start(at: start)
        for i in 0..<130 {
            let pts = CMTime(value: Int64(i * 450), timescale: 90_000)
            let frame = try Task17Fixtures.realH264Sample(presentationTimeStamp: pts, duration: frameDuration)
            let output = Task17Fixtures.videoOutput(
                fixture: frame,
                generation: 3_950,
                accessUnitID: UInt64(i + 1),
                sequenceNumber: UInt64(i + 1)
            )
            let ticket = try boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
            try writer.appendVideo(output, ticket: ticket)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 130)
        _ = writer.cancel()
    }

    func testWriterFailureCancellationIsLaneOwnedAndJoinedBeforeTerminalRetirement()
        async throws {
        let factory = Task17FakeSystemWriterFactory(
            defersFinish: true,
            defersMediaCallback: true,
            blocksCancel: true
        )
        let writer = try Task17Fixtures.makeWriter(
            seed: 27_001,
            kind: .aac,
            factory: factory,
            limits: FMP4WriterLimits(
                writerSoftSegmentCount: 1,
                writerHardSegmentCount: 3,
                writerSoftByteCount: 32,
                writerHardByteCount: 64
            )
        )
        try writer.start(at: .zero)
        let finished = Task17LockedBool()
        let finish = Task { () -> Result<SegmentedFMP4WriterTerminalReceipt, Error> in
            do {
                let receipt = try await writer.finish()
                finished.setTrue()
                return .success(receipt)
            } catch {
                finished.setTrue()
                return .failure(error)
            }
        }
        let systemWriter = try XCTUnwrap(factory.lastWriter)
        XCTAssertEqual(systemWriter.waitUntilFinishRequested(timeout: .now() + 2), .success)
        systemWriter.emitMedia(bytes: Data(repeating: 0x7f, count: 65))
        XCTAssertEqual(systemWriter.waitUntilCancelEntered(timeout: .now() + 2), .success)
        for _ in 0..<8 { await Task.yield() }
        let retiredBeforeCancelJoined = finished.value
        systemWriter.releaseBlockedCancel()
        _ = await finish.value

        XCTAssertFalse(retiredBeforeCancelJoined,
                       "writer failure 的 cancel 必须进入已登记 lane 并在 terminal 前 join")
        XCTAssertEqual(systemWriter.cancelCount, 1)
        XCTAssertTrue(systemWriter.isTerminal)
    }

    func testAACNativeMovieFragmentSequenceContinuesAcrossWriterWindows() async throws {
        let collector = Task17ObjectCollector()
        let factory = Task17RecordingNativeSystemWriterFactory()
        let predecessor = try await Task17Fixtures.makeWindowPredecessor(
            seed: 31_600, factory: factory, collector: collector)
        defer { predecessor.encoder.dispose() }
        let nextBinding = Task17Fixtures.rolloverBinding(
            from: predecessor.binding, writerIdentity: .init(rawValue: 8_000_017))
        let next = try Task17Fixtures.makeWindowWriter(
            binding: nextBinding, format: predecessor.format, boundary: predecessor.boundary,
            factory: factory, continuation: predecessor.continuation,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 64),
            collector: collector)
        defer { _ = next.cancel() }
        try next.start(at: .zero)
        for emission in predecessor.pending {
            try await assertWriterEqual(try await next.appendAACIncrementalAwaitingReadiness(
                emission, coordinator: predecessor.boundary), .appended)
        }
        var reachedBoundary = false
        for batch in 0..<80 where !reachedBoundary {
            let samples = (0..<(1_024 * 2)).map {
                sin(Float(batch * 2_048 + $0) * 0.003125) * 0.25
            }
            var emissions: [AACIncrementalEmission] = []
            _ = try predecessor.encoder.pumpSigned(.pcm(samples)) { emissions.append($0) }
            for emission in emissions where !reachedBoundary {
                do {
                    _ = try await next.appendAACIncrementalAwaitingReadiness(
                        emission, coordinator: predecessor.boundary)
                } catch SegmentedFMP4WriterFailure.rolloverRequired {
                    reachedBoundary = true
                }
            }
        }
        XCTAssertTrue(reachedBoundary)
        _ = try await next.finishAACWriterWindow()
        let media = collector.objects.filter { $0.kind == .media }
        XCTAssertEqual(try media.map { try Task17Fixtures.movieFragmentSequence(in: $0.bytes) }, [1, 2],
            "Unmodified native mfhd must continue across physical AAC writers")
        XCTAssertEqual(factory.configurations.map(\.initialMovieFragmentSequenceNumber), [1, 2])
        XCTAssertTrue(factory.configurations.allSatisfy(\.producesCombinableFragments))
        let rendition = try XCTUnwrap(next.aacRenditionTerminalBinding)
        let originalMapping = try XCTUnwrap(predecessor.terminalBinding.timelineMappingReceipt)
        let successorTerminal = try XCTUnwrap(next.aacTerminalBinding)
        let successorMapping = try XCTUnwrap(successorTerminal.timelineMappingReceipt)
        XCTAssertFalse(successorTerminal === predecessor.terminalBinding)
        XCTAssertTrue(predecessor.terminalBinding.acceptsRenditionAnchor(rendition,
            mapping: originalMapping))
        XCTAssertTrue(successorTerminal.acceptsRenditionAnchor(rendition,
            mapping: successorMapping))
        XCTAssertFalse(successorTerminal.acceptsRenditionAnchor(rendition,
            mapping: originalMapping),
            "A genuine later physical writer slot cannot replace the original prefix anchor")
    }

    func testWriterWindowFragmentSequenceAdvancesByMediaCountNotWriterIdentity() async throws {
        let collector = Task17ObjectCollector()
        let predecessor = try await makeRealRemuxWindowContinuation(
            seed: 39_400, acceptedInputCount: 2, collector: collector, retainPending: true)
        XCTAssertEqual(predecessor.continuation.predecessorTerminal.mediaCallbackCount, 2)
        let factory = Task17RecordingNativeSystemWriterFactory()
        let next = try Task17Fixtures.makeWriter(
            seed: 39_401, kind: .video,
            writerBinding: Task17Fixtures.rolloverBinding(
                from: predecessor.binding, writerIdentity: .init(rawValue: 7)),
            sourceFormatHint: predecessor.format, boundary: predecessor.boundary,
            factory: factory, collector: collector,
            writerWindowContinuation: predecessor.continuation,
            releaseTransfersImmediately: true)
        XCTAssertEqual(factory.configurations.map(\.initialMovieFragmentSequenceNumber), [3],
            "A physical writer can emit multiple fragments; its identity is not a sequence")
        let pending = try XCTUnwrap(predecessor.pending)
        let attempt = try pending.claimWriterAttempt(
            binding: next.binding, admission: XCTUnwrap(next.writerWindowAdmission))
        try next.start(at: .zero)
        try await next.appendRemuxVideoAwaitingReadiness(attempt,
            ticket: predecessor.boundary.issueRemuxVideoAppend(for: attempt))
        let terminal = try await next.finish()
        XCTAssertEqual(terminal.mediaCallbackCount, 1)
        let media = collector.objects.filter { $0.kind == .media }
        XCTAssertEqual(try media.map { try Task17Fixtures.movieFragmentSequence(in: $0.bytes) }, [1, 2, 3],
            "The real successor must emit its configured sequence in untouched native bytes")
    }

    func testNativeWriterRejectsAppendAfterCancellationWithoutEnteringReceiver() async throws {
        let fixture = try Task17Fixtures.realH264Sample()
        let sink = Task17NativeFragmentCollector()
        let writer = try AVAssetSegmentedFMP4SystemWriterFactory().makeWriter(configuration: .init(
            contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            outputFileTypeProfile: AVFileTypeProfile.mpeg4AppleHLS.rawValue,
            preferredOutputSegmentInterval: .indefinite, mediaType: .video,
            outputSettingsAreNil: true, sourceFormatHintIdentity: ObjectIdentifier(fixture.format), inputCount: 1),
            sourceFormatHint: fixture.format, callbackSink: sink)
        XCTAssertTrue(writer.startWriting(at: .zero))
        writer.cancelWriting()
        do {
            try await writer.appendAwaitingReadiness(makeReadyWriterFixtureSample(copying: fixture.sample))
            XCTFail("Retired native writer must reject admission before entering its receiver")
        } catch is CancellationError {}
        XCTAssertTrue(sink.media.isEmpty)
    }

    func testNativeFlushThenFinishDoesNotEmitEmptySuccessorFragment() async throws {
        let fixture = try Task17Fixtures.realH264Sample()
        let sink = Task17NativeFragmentCollector()
        let writer = try AVAssetSegmentedFMP4SystemWriterFactory().makeWriter(configuration: .init(
            contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            outputFileTypeProfile: AVFileTypeProfile.mpeg4AppleHLS.rawValue,
            preferredOutputSegmentInterval: .indefinite, mediaType: .video,
            outputSettingsAreNil: true, sourceFormatHintIdentity: ObjectIdentifier(fixture.format), inputCount: 1),
            sourceFormatHint: fixture.format, callbackSink: sink)
        XCTAssertTrue(writer.startWriting(at: .zero))
        try await writer.appendAwaitingReadiness(makeReadyWriterFixtureSample(copying: fixture.sample))
        XCTAssertTrue(writer.flushSegment())
        writer.markInputAsFinished()
        let finished = expectation(description: "native finish after an already-flushed segment")
        writer.finishWriting { succeeded in XCTAssertTrue(succeeded); finished.fulfill() }
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertEqual(try sink.media.map { try Task17Fixtures.movieFragmentSequence(in: $0) }, [1])
    }

    func testNativeMovieFragmentSequenceConservativeDomainAndInvalidConfigurations() async throws {
        let sample = try Task17Fixtures.realH264Sample()
        let probe = HLSWriterAcceptanceProbe()
        let factory = AVAssetSegmentedFMP4SystemWriterFactory(acceptanceProbe: probe)
        func configuration(_ sequence: Int) -> SegmentedFMP4SystemConfiguration {
            .init(contentTypeIdentifier: UTType.mpeg4Movie.identifier,
                  outputFileTypeProfile: AVFileTypeProfile.mpeg4AppleHLS.rawValue,
                  preferredOutputSegmentInterval: .indefinite, mediaType: .video,
                  outputSettingsAreNil: true, sourceFormatHintIdentity: ObjectIdentifier(sample.format),
                  inputCount: 1, initialMovieFragmentSequenceNumber: sequence)
        }
        for invalid in [-1, 0, 1_000_001, Int(UInt32.max), Int(UInt32.max) + 1, Int.max] {
            XCTAssertThrowsError(try factory.makeWriter(configuration: configuration(invalid),
                sourceFormatHint: sample.format, callbackSink: Task17NativeFragmentCollector()))
        }
        XCTAssertEqual(probe.snapshot.nativeWriterCount, 0)
        for (index, sequence) in [1, 63, 999_999, 1_000_000].enumerated() {
            let sink = Task17NativeFragmentCollector()
            let writer = try factory.makeWriter(configuration: configuration(sequence),
                sourceFormatHint: sample.format, callbackSink: sink)
            XCTAssertEqual(probe.snapshot.nativeWriterCount, index + 1)
            XCTAssertEqual(probe.snapshot.nativeAC3WriterCount, 0)
            XCTAssertEqual(probe.snapshot.nativeEAC3WriterCount, 0)
            XCTAssertTrue(writer.startWriting(at: .zero))
            try await writer.appendAwaitingReadiness(makeReadyWriterFixtureSample(copying: sample.sample))
            if sequence == 999_999 {
                XCTAssertTrue(writer.flushSegment())
                let next = try Task17Fixtures.realH264Sample(presentationTimeStamp: CMTime(value: 1, timescale: 24))
                try await writer.appendAwaitingReadiness(makeReadyWriterFixtureSample(copying: next.sample))
            }
            writer.markInputAsFinished()
            let finished = expectation(description: "native candidate sequence endpoint")
            writer.finishWriting { succeeded in XCTAssertTrue(succeeded); finished.fulfill() }
            await fulfillment(of: [finished], timeout: 10)
            XCTAssertEqual(try sink.media.map { try Task17Fixtures.movieFragmentSequence(in: $0) },
                sequence == 999_999 ? [999_999, 1_000_000] : [UInt32(sequence)])
        }
    }

    func testCurrentWriterAttemptIsOneCanonicalChargedShellAcrossConcurrentAccessors()
        throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 39_107,
            applicationLedger: ledger)
        let pending = try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0])
        let baseline = ledger.chargedBytes
        var canonical: HLSVideoRemuxWriterAttempt? = try pending.claimWriterAttempt(
            binding: fixture.binding)
        let charged = ledger.chargedBytes
        XCTAssertGreaterThan(charged, baseline)
        let identities = Task22AttemptIdentityCollector()
        let binding = fixture.binding
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            let current = try! pending.currentWriterAttempt(binding: binding)
            identities.append(ObjectIdentifier(current))
        }
        XCTAssertEqual(Set(identities.values).count, 1)
        XCTAssertTrue(try pending.currentWriterAttempt(binding: fixture.binding) === canonical)
        XCTAssertEqual(ledger.chargedBytes, charged)
        XCTAssertTrue(canonical?.relinquishAfterAbort() == true)
        var retained: HLSVideoRemuxWriterAttempt? = try pending.claimWriterAttempt(
            binding: fixture.binding)
        XCTAssertGreaterThan(ledger.chargedBytes, charged)
        canonical = nil
        XCTAssertEqual(ledger.chargedBytes, charged,
                       "最后外部旧attempt alias释放后才归还旧shell费用")
        XCTAssertTrue(retained?.relinquishAfterAbort() == true)
        retained = nil
        XCTAssertEqual(ledger.chargedBytes, baseline)
    }

    func testWriterWindowContinuationRejectsTrackAndFrozenFormatMutations()
        async throws {
        let wrongTrack = try await makeRealRemuxWindowContinuation(seed: 39_192)
        let audio = try Task17AC3Harness(seed: 39_192)
            .makeAccessUnit(presentationTimeStamp: .zero)
        XCTAssertThrowsError(try Task17Fixtures.makeWriter(
            seed: 39_193, kind: .ac3,
            writerBinding: Task17Fixtures.rolloverBinding(
                from: wrongTrack.binding, writerIdentity: .init(rawValue: 139_192)),
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: audio),
            boundary: wrongTrack.boundary,
            compressedFormatConfiguration: audio.formatConfiguration,
            writerWindowContinuation: wrongTrack.continuation,
            releaseTransfersImmediately: true))

        let wrongFormat = try await makeRealRemuxWindowContinuation(seed: 39_194)
        let drift = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc3, seed: 39_195)
        XCTAssertThrowsError(try Task17Fixtures.makeWriter(
            seed: 39_195, kind: .video,
            writerBinding: Task17Fixtures.rolloverBinding(
                from: wrongFormat.binding, writerIdentity: .init(rawValue: 139_194)),
            sourceFormatHint: drift.builder.formatDescription,
            boundary: wrongFormat.boundary,
            writerWindowContinuation: wrongFormat.continuation,
            releaseTransfersImmediately: true))

        let wrongConfiguration = try await makeRealRemuxWindowContinuation(
            seed: 39_196, codec: .hevc, sampleEntry: .hvc1,
            parameterSets: Task17Fixtures.task22HEVCParameterSets(
                transferCharacteristics: 1))
        let configurationDrift = try Task17Fixtures.remuxFixture(
            codec: .hevc, sampleEntry: .hvc1, seed: 39_197,
            parameterSetsOverride: Task17Fixtures.task22HEVCParameterSets(
                transferCharacteristics: 18),
            includeHDRMetadata: false)
        XCTAssertThrowsError(try Task17Fixtures.makeWriter(
            seed: 39_197, kind: .video,
            writerBinding: Task17Fixtures.rolloverBinding(
                from: wrongConfiguration.binding,
                writerIdentity: .init(rawValue: 139_196)),
            sourceFormatHint: configurationDrift.builder.formatDescription,
            boundary: wrongConfiguration.boundary,
            writerWindowContinuation: wrongConfiguration.continuation,
            releaseTransfersImmediately: true))

        let compressedSeed: UInt64 = 39_198
        let compressedOwner = Task17Fixtures.compressedOwner(seed: compressedSeed)
        let compressedAdmission = AudioBranchAdmissionIdentity.directCompressed(
            compressedOwner, branchGeneration: compressedSeed + 10,
            admissionFenceRevision: compressedSeed + 11)
        let compressed = try Task17AC3Harness(
            seed: compressedSeed, admission: compressedAdmission)
        let firstCompressed = try compressed.makeAccessUnit(presentationTimeStamp: .zero)
        let compressedBoundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: .zero))
        let compressedBinding = Task17Fixtures.binding(seed: compressedSeed)
        try compressedBoundary.registerAudioRendition(
            compressedBinding.renditionIdentity,
            accessUnit: .ac3(sampleRate: 48_000), firstEffectiveStart: .zero)
        let compressedWriter = try Task17Fixtures.makeWriter(
            seed: compressedSeed, kind: .ac3, writerBinding: compressedBinding,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: firstCompressed),
            boundary: compressedBoundary,
            compressedFormatConfiguration: firstCompressed.formatConfiguration,
            ownershipLimits: .init(rolloverThreshold: 32, hardCapacity: 64),
            releaseTransfersImmediately: true)
        try compressedWriter.start(at: .zero)
        for index in 0..<32 {
            let unit = index == 0 ? firstCompressed : try compressed.makeAccessUnit(
                presentationTimeStamp: CMTime(
                    value: Int64(index * 1_536), timescale: 48_000))
            try await compressedWriter.appendCompressedAwaitingReadiness(
                unit.writerSubmission, coordinator: compressed.coordinator,
                ticket: try compressedBoundary.issueCompressedAudioAppend(
                    for: unit, writerBinding: compressedBinding))
        }
        let rolloverCompressed = try compressed.makeAccessUnit(
            presentationTimeStamp: CMTime(value: 32 * 1_536, timescale: 48_000))
        await assertWriterThrowsError(try await compressedWriter.appendCompressedAwaitingReadiness(
            rolloverCompressed.writerSubmission, coordinator: compressed.coordinator,
            ticket: try compressedBoundary.issueCompressedAudioAppend(
                for: rolloverCompressed, writerBinding: compressedBinding))) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        let compressedContinuation = try await compressedWriter.finishWriterWindow()
        let differentDuration = try Task17AC3Harness(
            seed: compressedSeed + 1_000, admission: compressedAdmission,
            sampleRate: 32_000)
        let slowerUnit = try differentDuration.makeAccessUnit(
            presentationTimeStamp: CMTime(value: 32 * 1_536, timescale: 48_000))
        XCTAssertNotEqual(slowerUnit.presentationEnd, rolloverCompressed.presentationEnd)
        let beforeCompressed = compressedBoundary.usage
        let beforeClaims = differentDuration.coordinator
            .claimedCompressedWriterSubmissionCount
        XCTAssertThrowsError(try Task17Fixtures.makeWriter(
            seed: compressedSeed + 1, kind: .ac3,
            writerBinding: Task17Fixtures.rolloverBinding(
                from: compressedBinding, writerIdentity: .init(rawValue: 139_198)),
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: slowerUnit),
            boundary: compressedBoundary,
            compressedFormatConfiguration: slowerUnit.formatConfiguration,
            writerWindowContinuation: compressedContinuation,
            releaseTransfersImmediately: true))
        XCTAssertEqual(compressedBoundary.usage, beforeCompressed)
        XCTAssertEqual(differentDuration.coordinator.claimedCompressedWriterSubmissionCount,
                       beforeClaims)
        XCTAssertTrue(differentDuration.coordinator.claimCompressedAudioWriterSubmission(
            slowerUnit.writerSubmission,
            expectedIdentity: CompressedAudioWriterExpectedIdentity(
                codec: .ac3,
                admissionIdentity: compressedAdmission,
                formatConfiguration: slowerUnit.formatConfiguration)))
        XCTAssertEqual(slowerUnit.confirmWriterTerminal(using: differentDuration.coordinator), 1)
    }

    func testWriterWindowContinuationRejectsEveryIdentityMutationSameWriterAndReplay()
        async throws {
        enum Mutation: CaseIterable {
            case lifecycle, item, media, participant, rendition, sameWriter
        }
        for (offset, mutation) in Mutation.allCases.enumerated() {
            let seed = UInt64(39_120 + offset * 10)
            let predecessor = try await makeRealRemuxWindowContinuation(seed: seed)
            let old = predecessor.binding
            let different = Task17Fixtures.binding(seed: seed + 50_000)
            let next = FMP4WriterBinding(
                outputLifecycleEpoch: mutation == .lifecycle
                    ? different.outputLifecycleEpoch : old.outputLifecycleEpoch,
                itemGeneration: mutation == .item
                    ? different.itemGeneration : old.itemGeneration,
                mediaEpoch: mutation == .media
                    ? different.mediaEpoch : old.mediaEpoch,
                publicationParticipantID: mutation == .participant
                    ? different.publicationParticipantID : old.publicationParticipantID,
                renditionIdentity: mutation == .rendition
                    ? different.renditionIdentity : old.renditionIdentity,
                writerIdentity: mutation == .sameWriter
                    ? old.writerIdentity : .init(rawValue: seed + 90_000))
            XCTAssertThrowsError(try Task17Fixtures.makeWriter(
                seed: seed, kind: .video, writerBinding: next,
                sourceFormatHint: predecessor.format,
                boundary: predecessor.boundary,
                writerWindowContinuation: predecessor.continuation,
                releaseTransfersImmediately: true))
        }

        let replay = try await makeRealRemuxWindowContinuation(seed: 39_190)
        let next = Task17Fixtures.rolloverBinding(
            from: replay.binding, writerIdentity: .init(rawValue: 139_190))
        _ = try Task17Fixtures.makeWriter(
            seed: 39_190, kind: .video, writerBinding: next,
            sourceFormatHint: replay.format, boundary: replay.boundary,
            writerWindowContinuation: replay.continuation,
            releaseTransfersImmediately: true)
        XCTAssertThrowsError(try Task17Fixtures.makeWriter(
            seed: 39_191, kind: .video,
            writerBinding: Task17Fixtures.rolloverBinding(
                from: replay.binding, writerIdentity: .init(rawValue: 139_191)),
            sourceFormatHint: replay.format, boundary: replay.boundary,
            writerWindowContinuation: replay.continuation,
            releaseTransfersImmediately: true))
    }

    func testRealInitializationCompatibilityFactsIncludeSampleEntryAndCodecBoxes()
        async throws {
        var facts: [FMP4InitializationCompatibilityFacts] = []
        let videoCases: [(HLSVideoSampleEntry, [Data]?)] = [
            (.avc1, nil), (.avc3, nil), (.hvc1, nil), (.hev1, nil),
            (.hvc1, Task17Fixtures.task22HEVCParameterSets(transferCharacteristics: 18)),
        ]
        for (index, videoCase) in videoCases.enumerated() {
            let entry = videoCase.0
            let fixture = try Task17Fixtures.remuxFixture(
                codec: index < 2 ? .h264 : .hevc,
                sampleEntry: entry,
                seed: UInt64(39_200 + index),
                parameterSetsOverride: videoCase.1
            )
            let collector = Task17ObjectCollector()
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(39_200 + index), kind: .video,
                writerBinding: fixture.binding,
                sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary,
                collector: collector
            )
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[0], admission: fixture.admissions[0]
            )
            try writer.start(at: CMTime(value: 10, timescale: 1))
            try await writer.appendRemuxVideoAwaitingReadiness(
                submission,
                ticket: try fixture.boundary.issueRemuxVideoAppend(
                    for: submission, writerBinding: writer.binding)
            )
            _ = try await writer.finish()
            let initialization = try XCTUnwrap(
                collector.objects.first { $0.kind == .initialization })
            facts.append(try SealedDecodeCoverageMap.initializationCompatibilityFacts(
                initialization, mediaType: .video))
        }
        XCTAssertEqual(facts.map(\.sampleEntryMode), [.avc1, .avc3, .hvc1, .hev1, .hvc1])
        XCTAssertNotEqual(facts[2].decoderConfigurationDigest,
                          facts[4].decoderConfigurationDigest,
                          "同 hvc1 entry 的 transfer/color 配置变化必须不兼容")
        XCTAssertEqual(Set(facts.prefix(4).map(\.decoderConfigurationDigest)).count, 4,
                       "entry mode、codec config、color/HDR boxes 必须进入兼容事实")

        var compressedFacts: [FMP4InitializationCompatibilityFacts] = []
        for (offset, kind) in [SegmentedFMP4TrackKind.ac3, .eac3].enumerated() {
            let harness = kind == .ac3
                ? try Task17AC3Harness(seed: UInt64(39_260 + offset))
                : nil
            let eac3Harness = kind == .eac3
                ? try Task17EAC3Harness(seed: UInt64(39_260 + offset))
                : nil
            let unit = try harness?.makeAccessUnit(presentationTimeStamp: .zero)
                ?? eac3Harness!.makeSixMemberAccessUnit()
            let collector = Task17ObjectCollector()
            let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
            let binding = Task17Fixtures.binding(seed: UInt64(39_260 + offset))
            try boundary.registerAudioRendition(
                binding.renditionIdentity,
                accessUnit: kind == .ac3 ? .ac3(sampleRate: 48_000)
                    : .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536),
                firstEffectiveStart: .zero)
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(39_260 + offset), kind: kind,
                writerBinding: binding,
                sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: unit),
                boundary: boundary,
                compressedFormatConfiguration: unit.formatConfiguration,
                collector: collector,
                releaseTransfersImmediately: true)
            try writer.start(at: .zero)
            try await writer.appendCompressedAwaitingReadiness(
                unit.writerSubmission,
                coordinator: harness?.coordinator ?? eac3Harness!.coordinator,
                ticket: try boundary.issueCompressedAudioAppend(
                    for: unit, writerBinding: writer.binding))
            _ = try await writer.finish()
            compressedFacts.append(try SealedDecodeCoverageMap.initializationCompatibilityFacts(
                try XCTUnwrap(collector.objects.first { $0.kind == .initialization }),
                mediaType: .audio))
        }
        XCTAssertEqual(compressedFacts.map(\.sampleEntryMode), [.audio, .audio])
        XCTAssertNotEqual(compressedFacts[0].decoderConfigurationDigest,
                          compressedFacts[1].decoderConfigurationDigest,
                          "ac-3/ec-3 sample entry 与压缩配置 box 必须不兼容")
    }
}
