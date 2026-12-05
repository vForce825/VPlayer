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

final class SegmentedFMP4VideoRemuxWriterTests: SegmentedFMP4WriterTestCase {
    func testAsyncVideoBackpressureResumesSameTicketExactlyOnce() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_001)
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "系统 append 已等待背压")
        native.observeAsyncAppend(entered: { entered.fulfill() })
        let ticket = try fixture.boundary.issueVideoAppend(
            for: fixture.output, writerBinding: fixture.writer.binding)
        let writer = fixture.writer
        let output = fixture.output
        let append = Task {
            try await writer.appendVideoAwaitingReadiness(output, ticket: ticket)
        }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertNil(fixture.writer.terminalReceipt, "暂时不可写不得终结 writer")
        XCTAssertEqual(native.appendCount, 0)
        native.setReadyForMoreMediaData(true)
        try await append.value
        let terminal = try await fixture.writer.finish()
        XCTAssertEqual(terminal.terminalReason, .finished)
        XCTAssertEqual(terminal.inputCount, 1)
        XCTAssertEqual(native.appendCount, 1, "恢复后同一票据只能提交一次")
    }

    func testAsyncVideoRejectsSourceHeaderMutationDuringNativeWait() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_004)
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "副本 append 已挂起")
        native.observeAsyncAppend(entered: { entered.fulfill() })
        let writer = fixture.writer
        let output = fixture.output
        let ticket = try fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
        let append = Task { try await writer.appendVideoAwaitingReadiness(output, ticket: ticket) }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(CMSampleBufferSetOutputPresentationTimeStamp(output.sampleBuffer,
            newValue: CMTime(value: 1, timescale: 1)), noErr)
        native.setReadyForMoreMediaData(true)
        do {
            try await append.value
            XCTFail("原 header 变更不得提交已冻结票据")
        } catch {
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
        }
        XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
        XCTAssertEqual(writer.terminalReceipt?.inputCount, 0)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertEqual(native.appendCount, 1)
    }

    func testAsyncVideoRejectsPayloadMutationDuringNativeWait() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_008)
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        native.setReadyForMoreMediaData(false)
        let entered = expectation(description: "Native append is suspended before payload mutation")
        native.observeAsyncAppend(entered: { entered.fulfill() })
        let writer = fixture.writer
        let output = fixture.output
        let ticket = try fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
        let append = Task { try await writer.appendVideoAwaitingReadiness(output, ticket: ticket) }
        await fulfillment(of: [entered], timeout: 2)
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(output.sampleBuffer))
        var byte: UInt8 = 0
        XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 1,
            destination: &byte), noErr)
        byte ^= 0xFF
        XCTAssertEqual(CMBlockBufferReplaceDataBytes(with: &byte, blockBuffer: block,
            offsetIntoDestination: 0, dataLength: 1), noErr)
        native.setReadyForMoreMediaData(true)
        do {
            try await append.value
            XCTFail("A payload changed during native wait must not commit its frozen ticket")
        } catch {
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
        }
        XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
        XCTAssertEqual(writer.terminalReceipt?.inputCount, 0)
        XCTAssertNil(ticket.committedBoundary)
    }

    func testAsyncVideoAcceptsRemovedBufferAttachmentsInBothModes() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_031)
        let key = "VPlayer.Native.Removed" as CFString
        for mode in [kCMAttachmentMode_ShouldPropagate, kCMAttachmentMode_ShouldNotPropagate] {
            CMSetAttachment(fixture.output.sampleBuffer, key: key, value: kCFBooleanTrue, attachmentMode: mode)
            CMRemoveAttachment(fixture.output.sampleBuffer, key: key)
            XCTAssertNil(CMGetAttachment(fixture.output.sampleBuffer, key: key, attachmentModeOut: nil))
        }
        try await fixture.writer.appendVideoAwaitingReadiness(fixture.output,
            ticket: fixture.boundary.issueVideoAppend(for: fixture.output, writerBinding: fixture.writer.binding))
        XCTAssertEqual(fixture.factory.lastWriter?.appendCount, 1)
        let terminal = try await fixture.writer.finish()
        XCTAssertEqual(terminal.inputCount, 1)
    }

    func testAsyncVideoPreservesPopulatedBufferAttachmentsIncludingNestedEmptyDictionary() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_032)
        let modes = [kCMAttachmentMode_ShouldPropagate, kCMAttachmentMode_ShouldNotPropagate]
        for (index, mode) in modes.enumerated() {
            CMSetAttachment(fixture.output.sampleBuffer, key: "VPlayer.Native.Boolean.\(index)" as CFString,
                value: kCFBooleanTrue, attachmentMode: mode)
            CMSetAttachment(fixture.output.sampleBuffer, key: "VPlayer.Native.EmptyValue.\(index)" as CFString,
                value: NSDictionary(), attachmentMode: mode)
        }
        try await fixture.writer.appendVideoAwaitingReadiness(fixture.output,
            ticket: fixture.boundary.issueVideoAppend(for: fixture.output, writerBinding: fixture.writer.binding))
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        for (index, mode) in modes.enumerated() {
            let boolean = try native.inputAttachment(at: 0, key: "VPlayer.Native.Boolean.\(index)" as CFString)
            XCTAssertEqual((boolean.value as? NSNumber)?.boolValue, true)
            XCTAssertEqual(boolean.mode, mode)
            let nested = try native.inputAttachment(at: 0, key: "VPlayer.Native.EmptyValue.\(index)" as CFString)
            XCTAssertEqual(try XCTUnwrap(nested.value as? NSDictionary).count, 0)
            XCTAssertEqual(nested.mode, mode, "A present key with an empty dictionary value is still an attachment")
        }
        let terminal = try await fixture.writer.finish()
        XCTAssertEqual(terminal.inputCount, 1)
    }

    func testAsyncVideoRejectsBufferAttachmentChangesDuringNativeWait() async throws {
        let modes = [kCMAttachmentMode_ShouldPropagate, kCMAttachmentMode_ShouldNotPropagate]
        let mutations = ["insert", "remove", "value", "mode", "removeNestedEmpty"]
        for (modeIndex, mode) in modes.enumerated() {
            for (mutationIndex, mutation) in mutations.enumerated() {
                let fixture = try makeAsyncVideoFixture(seed: 92_040 + UInt64(modeIndex * mutations.count + mutationIndex))
                let writer = fixture.writer
                let output = fixture.output
                let key = "VPlayer.Native.Mutation" as CFString
                if mutation != "insert" {
                    let value: CFTypeRef = mutation == "removeNestedEmpty" ? NSDictionary() : kCFBooleanTrue
                    CMSetAttachment(output.sampleBuffer, key: key, value: value, attachmentMode: mode)
                }
                let native = try XCTUnwrap(fixture.factory.lastWriter)
                native.setReadyForMoreMediaData(false)
                let entered = expectation(description: "Native append suspended before attachment \(mutation)")
                native.observeAsyncAppend(entered: { entered.fulfill() })
                let ticket = try fixture.boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
                let append = Task { try await writer.appendVideoAwaitingReadiness(output, ticket: ticket) }
                await fulfillment(of: [entered], timeout: 2)
                switch mutation {
                case "remove", "removeNestedEmpty":
                    CMRemoveAttachment(output.sampleBuffer, key: key)
                case "mode":
                    CMSetAttachment(output.sampleBuffer, key: key, value: kCFBooleanTrue,
                        attachmentMode: modes[1 - modeIndex])
                default:
                    CMSetAttachment(output.sampleBuffer, key: key,
                        value: mutation == "value" ? kCFBooleanFalse : kCFBooleanTrue, attachmentMode: mode)
                }
                native.setReadyForMoreMediaData(true)
                do {
                    try await append.value
                    XCTFail("Attachment \(mutation) in mode \(mode) must invalidate frozen input facts")
                } catch {
                    XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
                }
                XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
                XCTAssertEqual(writer.terminalReceipt?.inputCount, 0)
                XCTAssertNil(ticket.committedBoundary)
            }
        }
    }

    func testAsyncVideoPreservesNonpropagatingDecoderAttachment() async throws {
        let fixture = try makeAsyncVideoFixture(seed: 92_007)
        CMSetAttachment(fixture.output.sampleBuffer,
            key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding, value: kCFBooleanTrue,
            attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
        try await fixture.writer.appendVideoAwaitingReadiness(fixture.output,
            ticket: try fixture.boundary.issueVideoAppend(for: fixture.output,
                writerBinding: fixture.writer.binding))
        let native = try XCTUnwrap(fixture.factory.lastWriter)
        XCTAssertEqual(native.resetDecoderAttachments, [true])
        let terminal = try await fixture.writer.finish()
        XCTAssertEqual(terminal.inputCount, 1)
    }

    func testDefaultRemuxWriterAcceptsLargeIDRThenSmallFramesAndLargerSecondIDR() throws {
        for codec in [VideoCodec.h264, .hevc] {
            let sampleEntry: HLSVideoSampleEntry = codec == .h264 ? .avc1 : .hvc1
            let payloads = (0...210).map { index in
                index == 0 ? 648_828 : (index == 180 ? 900_000 : (index > 180 ? 90_000 : 128))
            }
            let fixture = try Task17Fixtures.remuxFixture(codec: codec, sampleEntry: sampleEntry,
                seed: codec == .h264 ? 81_000 : 81_001,
                frames: payloads.indices.map { .init(pts: 300 + Int64($0), dts: 300 + Int64($0),
                    isIDR: $0 == 0 || $0 == 180) },
                frameTimestampTimescale: 30, payloadByteCounts: payloads,
                includeHDRMetadata: false,
                minimumPassthroughInterval: CMTime(value: 6, timescale: 1),
                maximumPassthroughInterval: CMTime(value: 6, timescale: 1))
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeWriter(seed: 81_000, kind: .video,
                writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary, factory: factory, ownershipLimits: nil,
                releaseTransfersImmediately: true)
            defer { _ = writer.cancel() }
            try writer.start(at: CMTime(value: 10, timescale: 1))
            let native = try XCTUnwrap(factory.lastWriter)
            native.setReleasesInputsOnFlush(true)
            for index in payloads.indices {
                let input = try fixture.builder.makeSubmission(for: fixture.timed[index], admission: fixture.admissions[index])
                XCTAssertEqual(input.remuxPayloadByteCount, payloads[index])
                try writer.appendRemuxVideo(input,
                    ticket: fixture.boundary.issueRemuxVideoAppend(for: input, writerBinding: fixture.binding))
            }
            XCTAssertEqual(native.appendCount, payloads.count)
            XCTAssertEqual(native.calls.filter { $0 == .flush }.count, 1)
            XCTAssertEqual(factory.configurations.count, 1)
            XCTAssertEqual(writer.usage.initializationCount, 1)
            XCTAssertNil(writer.usage.rolloverReason)
        }
    }

    func testDefaultRemuxWriterAdmitsExactByteCeilingAndRejectsOneByteMoreBeforeAllocation() throws {
        let ceiling = 10_840_648
        for extra in [0, 1] {
            let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1,
                seed: UInt64(81_050 + extra), frames: [.init(pts: 300, dts: 300, isIDR: true)],
                frameTimestampTimescale: 30, payloadByteCounts: [ceiling - 64 + extra],
                minimumPassthroughInterval: CMTime(value: 6, timescale: 1),
                maximumPassthroughInterval: CMTime(value: 6, timescale: 1))
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeWriter(seed: 81_050, kind: .video,
                writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary, factory: factory, ownershipLimits: nil,
                releaseTransfersImmediately: true)
            defer { _ = writer.cancel() }
            try writer.start(at: CMTime(value: 10, timescale: 1))
            let input = try fixture.builder.makeSubmission(for: fixture.timed[0], admission: fixture.admissions[0])
            let ticket = try fixture.boundary.issueRemuxVideoAppend(for: input, writerBinding: fixture.binding)
            let before = writer.usage
            let boundaryBefore = fixture.boundary.usage
            if extra == 0 {
                try writer.appendRemuxVideo(input, ticket: ticket)
                XCTAssertEqual(writer.usage.liveInputBytes, ceiling)
                XCTAssertNotNil(ticket.committedBoundary)
            } else {
                XCTAssertThrowsError(try writer.appendRemuxVideo(input, ticket: ticket)) {
                    XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
                }
                XCTAssertEqual(writer.usage, before)
                XCTAssertEqual(fixture.boundary.usage, boundaryBefore)
                XCTAssertEqual(factory.lastWriter?.appendCount, 0)
                XCTAssertNil(ticket.committedBoundary)
            }
        }
    }

    func testDefaultRemuxSegmentByteCeilingSurvivesNativeReleaseAndRejectsBeforeClaim() throws {
        // Baseline level 3.1 declares 14.28 Mbit/s, including existing overhead.
        let ceiling = 10_840_648 // ceil(14_280_000 * 182 / 30 / 8) + 64 * 182
        let firstCharge = 648_828 + 64
        // Leave 127 bytes in the cumulative window; the next 128-byte charge
        // crosses the exact ceiling by one even though native inputs were freed.
        let payloads = [firstCharge - 64, ceiling - firstCharge - 64 - 127, 64]
        let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: 81_100,
            frames: payloads.indices.map { .init(pts: 300 + Int64($0), dts: 300 + Int64($0), isIDR: $0 == 0) },
            frameTimestampTimescale: 30, payloadByteCounts: payloads,
            minimumPassthroughInterval: CMTime(value: 6, timescale: 1),
            maximumPassthroughInterval: CMTime(value: 6, timescale: 1))
        XCTAssertEqual(fixture.admissions[0].bitrateEnvelope.declaredBitsPerSecond, 14_280_000)
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(seed: 81_100, kind: .video,
            writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: factory, ownershipLimits: nil,
            releaseTransfersImmediately: true)
        defer { _ = writer.cancel() }
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let native = try XCTUnwrap(factory.lastWriter)
        native.setRetainsInputs(false)
        for index in 0..<2 {
            let input = try fixture.builder.makeSubmission(for: fixture.timed[index], admission: fixture.admissions[index])
            try writer.appendRemuxVideo(input,
                ticket: fixture.boundary.issueRemuxVideoAppend(for: input, writerBinding: fixture.binding))
            XCTAssertEqual(writer.usage.liveInputBytes, 0)
        }
        let pending = try fixture.builder.makeSubmission(for: fixture.timed[2], admission: fixture.admissions[2])
        let before = writer.usage
        let boundaryBefore = fixture.boundary.usage
        for _ in 0..<2 {
            let attempt = try pending.claimWriterAttempt(binding: fixture.binding)
            let ticket = try fixture.boundary.issueRemuxVideoAppend(for: attempt)
            XCTAssertThrowsError(try writer.appendRemuxVideo(attempt, ticket: ticket)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
            }
            XCTAssertNil(ticket.committedBoundary)
            XCTAssertEqual(writer.usage, before)
            XCTAssertEqual(fixture.boundary.usage, boundaryBefore)
            XCTAssertEqual(native.appendCount, 2)
            XCTAssertEqual(native.cancelCount, 0)
        }
    }

#if DEBUG
    func testDefaultRemuxSuccessorPreservesPendingInputUntilPredecessorAliasesLeaveHeadroom() async throws {
        let nativeVideo = try Task17NativeRetentionFixtures.h264()
        let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: 80_700,
            frames: (0...720).map { .init(pts: 600 + Int64($0), dts: 600 + Int64($0), isIDR: true) },
            frameDuration: CMTime(value: 1, timescale: 60), frameTimestampTimescale: 60,
            parameterSetsOverride: nativeVideo.parameterSets,
            idrOverride: nativeVideo.idr,
            minimumPassthroughInterval: CMTime(value: 6, timescale: 1),
            maximumPassthroughInterval: CMTime(value: 6, timescale: 1))
        let factory = AVAssetSegmentedFMP4SystemWriterFactory()
        var first: SegmentedFMP4Writer? = try Task17Fixtures.makeWriter(seed: 80_700, kind: .video,
            writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: factory, ownershipLimits: nil, releaseTransfersImmediately: true)
        let weakFirst = TestWeakReference(first)
        let aliases = Task17RetainedNativeInputAliases(capacity: 720)
        defer { aliases.releaseAll() }
        try first!.observeNativeInputAliasesForTesting { aliases.retainReference(to: $0) }
        XCTAssertThrowsError(try first!.observeNativeInputAliasesForTesting { _ in })
        try first!.start(at: CMTime(value: 10, timescale: 1))
        XCTAssertThrowsError(try first!.observeNativeInputAliasesForTesting { _ in })
        for index in 0..<720 {
            let input = try fixture.builder.makeSubmission(for: fixture.timed[index], admission: fixture.admissions[index])
            try await first!.appendRemuxVideoAwaitingReadiness(input,
                ticket: fixture.boundary.issueRemuxVideoAppend(for: input, writerBinding: first!.binding))
            if index == 360 {
                // Wait for the first real segment callback before accumulating
                // the next segment's evidence; all 361 input aliases stay held.
                _ = try await waitUntilWriterCondition(timeout: .seconds(5), pollInterval: .milliseconds(5)) {
                    first!.usage.mediaCallbackCount > 0
                }
                XCTAssertEqual(first!.usage.mediaCallbackCount, 1)
                guard first!.usage.mediaCallbackCount == 1 else {
                    throw SegmentedFMP4WriterFailure.systemFailure
                }
            }
        }
        XCTAssertEqual(aliases.count, 720)
        let pending = try fixture.builder.makeSubmission(for: fixture.timed[720], admission: fixture.admissions[720])
        await assertWriterThrowsError(try await first!.appendRemuxVideoAwaitingReadiness(pending,
            ticket: fixture.boundary.issueRemuxVideoAppend(for: pending, writerBinding: first!.binding))) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        let continuation = try await first!.finishWriterWindow()
        first = nil
        XCTAssertNil(weakFirst.value)
        let nextBinding = Task17Fixtures.rolloverBinding(from: fixture.binding, writerIdentity: .init(rawValue: 80_701))
        let nextFactory = Task17FakeSystemWriterFactory()
        let next = try Task17Fixtures.makeWriter(seed: 80_701, kind: .video,
            writerBinding: nextBinding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: nextFactory, ownershipLimits: nil,
            writerWindowContinuation: continuation, releaseTransfersImmediately: true)
        defer { _ = next.cancel() }
        try next.start(at: .zero)
        XCTAssertEqual(next.usage.liveInputCount, 720)
        // The genuine continuation grants the pending AU's one-shot successor attempt.
        let attempt = try pending.claimWriterAttempt(binding: nextBinding,
            admission: XCTUnwrap(next.writerWindowAdmission))
        let ticket = try fixture.boundary.issueRemuxVideoAppend(for: attempt)
        let boundaryBefore = fixture.boundary.usage
        let before = next.usage
        XCTAssertThrowsError(try next.appendRemuxVideo(attempt, ticket: ticket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .predecessorInputCapacityPending)
        }
        XCTAssertEqual(nextFactory.lastWriter?.appendCount, 0)
        XCTAssertEqual(nextFactory.lastWriter?.calls.filter { $0 == .flush }.count, 0)
        XCTAssertEqual(nextFactory.lastWriter?.cancelCount, 0)
        XCTAssertEqual(next.usage, before, "capacity refusal must not spend input/evidence admission or request another rollover")
        XCTAssertEqual(fixture.boundary.usage, boundaryBefore)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertNil(next.terminalReceipt)
        XCTAssertEqual(aliases.count, 720)
        aliases.releaseAll()
        XCTAssertEqual(next.usage.liveInputCount, 0)
        // A materialized remux attempt could not be reclaimed here. This retries
        // the exact pending AU, on the same already-created successor writer.
        XCTAssertThrowsError(try pending.claimWriterAttempt(binding:
            Task17Fixtures.rolloverBinding(from: nextBinding, writerIdentity: .init(rawValue: 80_799))))
        let retry = try pending.claimWriterAttempt(binding: nextBinding)
        let retryTicket = try fixture.boundary.issueRemuxVideoAppend(for: retry)
        try next.appendRemuxVideo(retry, ticket: retryTicket)
        XCTAssertEqual(nextFactory.lastWriter?.appendCount, 1)
        XCTAssertNotNil(retryTicket.committedBoundary)
        XCTAssertEqual(nextFactory.configurations.count, 1)
        XCTAssertEqual(next.usage.liveInputCount, 1)
    }
#endif

    func testWriterMetadataAndEvidenceExhaustionPrecedeRemuxMaterializationAndBoundaryEffects() throws {
        // New reservations are rejected at the soft threshold even below the hard
        // cap. Leave exactly enough headroom for metadata only in the second case.
        for metadataHeadroom in [0, WriterInputAdmission.metadataBytes] {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: UInt64(80_000 + metadataHeadroom))
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeWriter(seed: 80_000, kind: .video,
                writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary, factory: factory, applicationLedger: ledger)
            defer { _ = writer.cancel() }
            try writer.start(at: .zero)
            let pending = try fixture.builder.makeSubmission(for: fixture.timed[0], admission: fixture.admissions[0])
            let attempt = try pending.claimWriterAttempt(binding: writer.binding)
            let ticket = try fixture.boundary.issueRemuxVideoAppend(for: attempt)
            let before = fixture.boundary.usage
            let blocker = try ledger.reserve(allocationIdentity: UUID(),
                bytes: HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes - ledger.chargedBytes - metadataHeadroom)
            let pressure = ledger.chargedBytes
            XCTAssertThrowsError(try writer.appendRemuxVideo(attempt, ticket: ticket)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure,
                    metadataHeadroom == 0
                        ? .terminalOwnershipCapacityExceeded : .inputEvidenceCapacityExceeded)
            }
            XCTAssertEqual(factory.lastWriter?.appendCount, 0)
            XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 0)
            XCTAssertEqual(factory.lastWriter?.cancelCount, 0)
            XCTAssertNil(ticket.committedBoundary)
            XCTAssertNil(writer.terminalReceipt)
            XCTAssertEqual(writer.usage.liveInputCount, 0)
            XCTAssertEqual(writer.usage.segmentEvidenceCount, 0)
            XCTAssertEqual(fixture.boundary.usage, before)
            XCTAssertEqual(ledger.chargedBytes, pressure)
            ledger.release(blocker)
            let retry = try pending.claimWriterAttempt(binding: writer.binding)
            try writer.appendRemuxVideo(retry, ticket: fixture.boundary.issueRemuxVideoAppend(for: retry))
            XCTAssertEqual(factory.lastWriter?.appendCount, 1)
        }
    }

    func testAsyncPostNativeVideoAndRemuxRecordFaultsReturnPrivateLedgerToBaseline() async throws {
        for remuxed in [false, true] {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let factory = Task17FakeSystemWriterFactory()
            let writer: SegmentedFMP4Writer
            if remuxed {
                let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: 80_610)
                writer = try Task17Fixtures.makeWriter(seed: 80_610, kind: .video,
                    writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
                    boundary: fixture.boundary, factory: factory, recordAppendFailureOrdinal: 1,
                    applicationLedger: ledger)
                try writer.start(at: .zero)
                let submission = try fixture.builder.makeSubmission(for: fixture.timed[0], admission: fixture.admissions[0])
                let ticket = try fixture.boundary.issueRemuxVideoAppend(for: submission, writerBinding: writer.binding)
                await assertWriterThrowsError(try await writer.appendRemuxVideoAwaitingReadiness(submission, ticket: ticket))
            } else {
                let fixture = try Task17Fixtures.realH264Sample()
                let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero, videoMode: .passthrough))
                writer = try Task17Fixtures.makeWriter(seed: 80_611, kind: .video,
                    sourceFormatHint: fixture.format, boundary: boundary, factory: factory,
                    recordAppendFailureOrdinal: 1, applicationLedger: ledger)
                try writer.start(at: .zero)
                let output = Task17Fixtures.videoOutput(fixture: fixture, generation: 1, accessUnitID: 1, sequenceNumber: 1)
                let ticket = try boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
                await assertWriterThrowsError(try await writer.appendVideoAwaitingReadiness(output, ticket: ticket))
            }
            let terminal = try XCTUnwrap(writer.terminalReceipt)
            XCTAssertEqual(terminal.terminalReason, .failed)
            XCTAssertEqual(terminal.inputCount, 0)
            XCTAssertEqual(factory.lastWriter?.appendCount, 1)
            XCTAssertEqual(factory.lastWriter?.retainedInputSampleCount, 0)
            XCTAssertEqual(writer.usage.liveInputCount, 0)
            XCTAssertEqual(writer.usage.inputAllocationCount, 1)
            XCTAssertEqual(writer.usage.inputReleaseCount, 1)
            XCTAssertEqual(writer.usage.segmentEvidenceCount, 0)
            XCTAssertEqual(ledger.chargedBytes, 0)
            XCTAssertEqual(writer.cancel(), terminal)
            XCTAssertEqual(factory.lastWriter?.cancelCount, 1)
        }
    }

    func testRealVideoWriterProducesRecognizableInitializationAndMediaCallbacks() async throws {
        let fixture = try Task17Fixtures.realH264Sample()
        let collector = Task17ObjectCollector()
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let writer = try Task17Fixtures.makeWriter(
            seed: 1_800,
            kind: .video,
            sourceFormatHint: fixture.format,
            boundary: boundary,
            collector: collector
        )
        let output = Task17Fixtures.videoOutput(
            fixture: fixture,
            generation: 1,
            accessUnitID: 1,
            sequenceNumber: 1
        )
        try writer.start(at: .zero)
        try await writer.appendVideoAwaitingReadiness(
            output,
            ticket: try boundary.issueVideoAppend(for: output, writerBinding: writer.binding)
        )
        let receipt = try await writer.finish()
        let initialization = try XCTUnwrap(collector.objects.first { $0.kind == .initialization })
        let media = try XCTUnwrap(collector.objects.first { $0.kind == .media })
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("ftyp", in: initialization.bytes))
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("moov", in: initialization.bytes))
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("moof", in: media.bytes))
        XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("mdat", in: media.bytes))
        XCTAssertEqual(receipt.initializationCallbackCount, 1)
        XCTAssertGreaterThanOrEqual(receipt.mediaCallbackCount, 1)
        XCTAssertTrue(media.report.identity == receipt.lastCallbackReportIdentity)
        XCTAssertTrue(try XCTUnwrap(media.publicationEvidence).matches(media))
        for (index, start) in [CMTime(value: 1, timescale: 48_000), CMTime(value: 1, timescale: 90_000)].enumerated() {
            let duration = CMTime(value: 1_001, timescale: 30_000)
            let exactFixture = try Task17Fixtures.realH264Sample(presentationTimeStamp: start, duration: duration)
            let exactCollector = Task17ObjectCollector()
            let exactBoundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: start, videoMode: .passthrough))
            let exactWriter = try Task17Fixtures.makeWriter(seed: UInt64(1_810 + index), kind: .video,
                sourceFormatHint: exactFixture.format, boundary: exactBoundary, collector: exactCollector)
            let exactOutput = Task17Fixtures.videoOutput(fixture: exactFixture, generation: 1, accessUnitID: 1, sequenceNumber: 1)
            try exactWriter.start(at: start)
            let ticket = try exactBoundary.issueVideoAppend(for: exactOutput, writerBinding: exactWriter.binding)
            XCTAssertNil(ticket.committedBoundary)
            try await exactWriter.appendVideoAwaitingReadiness(exactOutput, ticket: ticket)
            XCTAssertEqual(try XCTUnwrap(ticket.committedBoundary).commonStart, try ExactMediaTime(start))
            _ = try await exactWriter.finish()
            let exactMedia = try XCTUnwrap(exactCollector.objects.first { $0.kind == .media })
            XCTAssertEqual(try ExactMediaTime(XCTUnwrap(exactMedia.report.earliestPresentationTimeStamp)), try ExactMediaTime(start))
            XCTAssertEqual(try ExactMediaTime(XCTUnwrap(exactMedia.report.duration)), try ExactMediaTime(duration))
            XCTAssertTrue(try XCTUnwrap(exactMedia.publicationEvidence).matches(exactMedia))
        }
    }

    func testRemuxSubmissionWritesFourSampleEntriesFromRealInspectedBytes() throws {
        for (index, sampleEntry) in [
            HLSVideoSampleEntry.avc1, .avc3, .hvc1, .hev1,
        ].enumerated() {
            let codec: VideoCodec = index < 2 ? .h264 : .hevc
            let fixture = try Task17Fixtures.remuxFixture(
                codec: codec,
                sampleEntry: sampleEntry,
                seed: UInt64(9_100 + index)
            )
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(9_100 + index),
                kind: .video,
                writerBinding: fixture.binding,
                sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary,
                factory: factory
            )
            try writer.start(at: CMTime(value: 10, timescale: 1))
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[0], admission: fixture.admissions[0]
            )
            let ticket = try fixture.boundary.issueRemuxVideoAppend(
                for: submission, writerBinding: writer.binding
            )
            try writer.appendRemuxVideo(submission, ticket: ticket)

            XCTAssertEqual(factory.lastWriter?.appendCount, 1)
            let appended = try XCTUnwrap(factory.lastWriter?.capturedPayloads.first)
            let appendedNALUnits = try Task17Fixtures.lengthPrefixedNALUnits(appended)
            let canonicalParameterSets = codec == .h264
                ? [AssemblerTestFixtures.h264SPS, AssemblerTestFixtures.h264PPS]
                : Task17Fixtures.task22HEVCParameterSets()
            let metadata = codec == .hevc ? [Task17Fixtures.task22HEVCHDRSEI()] : []
            let vcl = codec == .h264 ? Data([0x65, 0xB8]) : Data([0x26, 0x01, 0xA0])
            XCTAssertEqual(
                appendedNALUnits,
                (sampleEntry == .avc3 || sampleEntry == .hev1)
                    ? canonicalParameterSets + metadata + [vcl]
                    : metadata + [vcl],
                "SDK 收到的私有 sample 必须按 entry 真实 strip/preserve 参数集"
            )
            XCTAssertEqual(
                CMFormatDescriptionGetMediaSubType(submission.formatDescription),
                sampleEntry.fourCharacterCode
            )
            if codec == .hevc {
                let dimensions = CMVideoFormatDescriptionGetDimensions(
                    submission.formatDescription
                )
                XCTAssertEqual(dimensions.width, 3_840)
                XCTAssertEqual(dimensions.height, 2_160)
                let extensions = try XCTUnwrap(
                    CMFormatDescriptionGetExtensions(submission.formatDescription)
                        as? [CFString: Any]
                )
                XCTAssertEqual(
                    extensions[kCMFormatDescriptionExtension_TransferFunction] as? String,
                    kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
                )
                XCTAssertEqual(
                    (extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume]
                        as? Data)?.count, 24
                )
                XCTAssertEqual(
                    (extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo]
                        as? Data)?.count, 4
                )
            }
            XCTAssertEqual(submission.sourceSHA256, fixture.admissions[0].source.identity.sourceSHA256)
            XCTAssertEqual(
                submission.outputContainsParameterSets,
                sampleEntry == .avc3 || sampleEntry == .hev1
            )
            if sampleEntry == .avc1 || sampleEntry == .hvc1 {
                XCTAssertNotEqual(submission.sourceSHA256, submission.outputSHA256,
                                  "strip 后源摘要与输出摘要不能混用")
            }
        }
    }

    func testRemuxNotReadyAbortsOnlyTicketAndRetriesSameSubmissionWhenReady() throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 9_110
        )
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 9_110, kind: .video, writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: factory
        )
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let submission = try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0]
        )
        let firstTicket = try fixture.boundary.issueRemuxVideoAppend(
            for: submission, writerBinding: writer.binding
        )
        factory.lastWriter?.setReadyForMoreMediaData(false)
        XCTAssertThrowsError(try writer.appendRemuxVideo(submission, ticket: firstTicket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .notReady)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        XCTAssertEqual(factory.lastWriter?.cancelCount, 0)
        XCTAssertNil(firstTicket.committedBoundary)

        factory.lastWriter?.setReadyForMoreMediaData(true)
        let retryAttempt = try submission.claimWriterAttempt(binding: writer.binding)
        let retryTicket = try fixture.boundary.issueRemuxVideoAppend(for: retryAttempt)
        XCTAssertNoThrow(try writer.appendRemuxVideo(retryAttempt, ticket: retryTicket))
        XCTAssertEqual(factory.lastWriter?.appendCount, 1)
        XCTAssertNotNil(retryTicket.committedBoundary)
        XCTAssertThrowsError(try writer.appendRemuxVideo(
            submission,
            ticket: try fixture.boundary.issueRemuxVideoAppend(
                for: submission, writerBinding: writer.binding
            )
        ), "成功 append 后 submission 仍必须保持一次性")
    }

    func testRemuxPendingCallbackBackpressureDoesNotConsumeSubmissionBeforeRetry() throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264,
            sampleEntry: .avc1,
            seed: 9_115,
            frames: (7...11).map {
                .init(pts: Int64($0 * 1_000), dts: Int64($0 * 1_000), isIDR: true)
            }
        )
        let factory = Task17FakeSystemWriterFactory(defersMediaCallback: true)
        let writer = try Task17Fixtures.makeWriter(
            seed: 9_115,
            kind: .video,
            writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary,
            factory: factory
        )
        defer { _ = writer.cancel() }
        try writer.start(at: CMTime(value: 10, timescale: 1))

        for index in 0..<4 {
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[index], admission: fixture.admissions[index]
            )
            try writer.appendRemuxVideo(
                submission,
                ticket: try fixture.boundary.issueRemuxVideoAppend(
                    for: submission, writerBinding: writer.binding
                )
            )
        }
        XCTAssertEqual(writer.usage.pendingCallbackCount, 3)
        XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 3)

        let blocked = try fixture.builder.makeSubmission(
            for: fixture.timed[4], admission: fixture.admissions[4]
        )
        let blockedTicket = try fixture.boundary.issueRemuxVideoAppend(
            for: blocked, writerBinding: writer.binding
        )
        XCTAssertThrowsError(try writer.appendRemuxVideo(blocked, ticket: blockedTicket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .relayCapacityExceeded)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 4)
        XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 3)
        XCTAssertEqual(factory.lastWriter?.cancelCount, 0)
        XCTAssertNil(blockedTicket.committedBoundary)
        XCTAssertEqual(writer.usage.pendingCallbackCount, 3)

        factory.lastWriter?.emitDeferredMediaCallbacks()
        XCTAssertEqual(writer.usage.pendingCallbackCount, 0)
        let retryAttempt = try blocked.claimWriterAttempt(binding: writer.binding)
        let retryTicket = try fixture.boundary.issueRemuxVideoAppend(for: retryAttempt)
        XCTAssertNoThrow(try writer.appendRemuxVideo(retryAttempt, ticket: retryTicket))
        XCTAssertEqual(factory.lastWriter?.appendCount, 5)
        XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 4)
        XCTAssertEqual(factory.lastWriter?.cancelCount, 0)
        XCTAssertNotNil(retryTicket.committedBoundary)
        XCTAssertThrowsError(try writer.appendRemuxVideo(
            blocked,
            ticket: try fixture.boundary.issueRemuxVideoAppend(
                for: blocked, writerBinding: writer.binding
            )
        ), "成功后同一 submission 不能再次消费")
    }

    func testProductionDefaultRemuxCallbackBackpressureRemainsRetryableWithoutFormatFailure() throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264,
            sampleEntry: .avc1,
            seed: 9_115,
            frames: (7...11).map {
                .init(pts: Int64($0 * 1_000), dts: Int64($0 * 1_000), isIDR: true)
            }
        )
        let factory = Task17FakeSystemWriterFactory(defersMediaCallback: true)
        let writer = try Task17Fixtures.makeWriter(
            seed: 9_115,
            kind: .video,
            writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary,
            factory: factory, ownershipLimits: nil
        )
        defer { _ = writer.cancel() }
        try writer.start(at: CMTime(value: 10, timescale: 1))

        for index in 0..<4 {
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[index], admission: fixture.admissions[index]
            )
            try writer.appendRemuxVideo(
                submission,
                ticket: try fixture.boundary.issueRemuxVideoAppend(
                    for: submission, writerBinding: writer.binding
                )
            )
        }
        XCTAssertEqual(writer.usage.pendingCallbackCount, 3)
        XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 3)

        let blocked = try fixture.builder.makeSubmission(
            for: fixture.timed[4], admission: fixture.admissions[4]
        )
        let blockedTicket = try fixture.boundary.issueRemuxVideoAppend(
            for: blocked, writerBinding: writer.binding
        )
        let usageBeforePressure = writer.usage
        let boundaryBeforePressure = fixture.boundary.usage
        XCTAssertThrowsError(try writer.appendRemuxVideo(blocked, ticket: blockedTicket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .relayCapacityExceeded)
        }
        XCTAssertEqual(writer.usage, usageBeforePressure)
        XCTAssertEqual(fixture.boundary.usage, boundaryBeforePressure)
        XCTAssertNil(writer.terminalReceipt)
        XCTAssertEqual(factory.lastWriter?.appendCount, 4)
        XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 3)
        XCTAssertEqual(factory.lastWriter?.cancelCount, 0)
        XCTAssertNil(blockedTicket.committedBoundary)
        XCTAssertEqual(writer.usage.pendingCallbackCount, 3)

        factory.lastWriter?.emitDeferredMediaCallbacks()
        XCTAssertEqual(writer.usage.pendingCallbackCount, 0)
        let retryAttempt = try blocked.claimWriterAttempt(binding: writer.binding)
        let retryTicket = try fixture.boundary.issueRemuxVideoAppend(for: retryAttempt)
        XCTAssertNoThrow(try writer.appendRemuxVideo(retryAttempt, ticket: retryTicket))
        XCTAssertEqual(factory.lastWriter?.appendCount, 5)
        XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count, 4)
        XCTAssertEqual(factory.lastWriter?.cancelCount, 0)
        XCTAssertNotNil(retryTicket.committedBoundary)
        XCTAssertThrowsError(try writer.appendRemuxVideo(
            blocked,
            ticket: try fixture.boundary.issueRemuxVideoAppend(
                for: blocked, writerBinding: writer.binding
            )
        ), "成功后同一 submission 不能再次消费")
    }

    func testRemuxBuilderCanonicalizesReorderedDuplicateActiveParameterSets() throws {
        let h264Sets = [
            AssemblerTestFixtures.h264PPS, AssemblerTestFixtures.h264SPS,
            AssemblerTestFixtures.h264SPS, AssemblerTestFixtures.h264PPS,
        ]
        let hevcCanonical = Task17Fixtures.task22HEVCParameterSets()
        let hevcSets = [
            hevcCanonical[2], hevcCanonical[0], hevcCanonical[1],
            hevcCanonical[0], hevcCanonical[2], hevcCanonical[1],
        ]
        let cases: [(VideoCodec, HLSVideoSampleEntry, [Data])] = [
            (.h264, .avc1, h264Sets),
            (.h264, .avc3, h264Sets),
            (.hevc, .hvc1, hevcSets),
            (.hevc, .hev1, hevcSets),
        ]
        for (index, value) in cases.enumerated() {
            let fixture = try Task17Fixtures.remuxFixture(
                codec: value.0, sampleEntry: value.1, seed: UInt64(9_120 + index),
                inBandParameterSetsOverride: value.2
            )
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[0], admission: fixture.admissions[0]
            )
            let factory = Task17FakeSystemWriterFactory()
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(9_120 + index), kind: .video,
                writerBinding: fixture.binding,
                sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary, factory: factory
            )
            try writer.start(at: CMTime(value: 10, timescale: 1))
            try writer.appendRemuxVideo(
                submission,
                ticket: try fixture.boundary.issueRemuxVideoAppend(
                    for: submission, writerBinding: writer.binding
                )
            )
            let nals = try Task17Fixtures.lengthPrefixedNALUnits(
                try XCTUnwrap(factory.lastWriter?.capturedPayloads.first)
            )
            let metadata = value.0 == .hevc ? [Task17Fixtures.task22HEVCHDRSEI()] : []
            let vcl = value.0 == .h264 ? Data([0x65, 0xB8]) : Data([0x26, 0x01, 0xA0])
            XCTAssertEqual(
                nals,
                value.1 == .avc3 || value.1 == .hev1
                    ? value.2 + metadata + [vcl]
                    : metadata + [vcl],
                "规范化只服务 format；payload 必须按 entry 保持或剥离原始重复参数 NAL"
            )
            XCTAssertEqual(
                CMFormatDescriptionGetMediaSubType(fixture.builder.formatDescription),
                value.1.fourCharacterCode
            )
        }
    }

    func testRemuxFormatPreservesRealSDRAndHLGInspectionMetadata() throws {
        for (index, transfer) in [(UInt8(1), DemuxColorTransfer.bt709),
                                  (UInt8(18), DemuxColorTransfer.hlg)].enumerated() {
            let fixture = try Task17Fixtures.remuxFixture(
                codec: .hevc, sampleEntry: .hvc1, seed: UInt64(9_130 + index),
                parameterSetsOverride: Task17Fixtures.task22HEVCParameterSets(
                    transferCharacteristics: transfer.0
                ),
                includeHDRMetadata: false
            )
            XCTAssertEqual(fixture.admissions[0].source.format.transfer, transfer.1)
            let extensions = try XCTUnwrap(
                CMFormatDescriptionGetExtensions(fixture.builder.formatDescription)
                    as? [CFString: Any]
            )
            XCTAssertEqual(
                extensions[kCMFormatDescriptionExtension_TransferFunction] as? String,
                transfer.1 == .hlg
                    ? kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
                    : kCVImageBufferTransferFunction_ITU_R_709_2 as String
            )
        }
    }

    func testRemuxSubmissionRejectsCrossTimelineTimingAttachmentAndWriterBindingMutation() throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 9_200
        )
        let foreign = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 9_201
        )
        XCTAssertThrowsError(try fixture.builder.makeSubmission(
            for: foreign.timed[0], admission: foreign.admissions[0]
        )) { error in
            XCTAssertEqual(error as? HLSVideoRemuxSubmissionFailure, .timelineMismatch)
        }

        try Task17Fixtures.setVideoNotSync(fixture.timed[0].source.sampleBuffer, true)
        XCTAssertThrowsError(try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0]
        )) { error in
            XCTAssertEqual(error as? HLSVideoRemuxSubmissionFailure, .syncAttachmentMismatch)
        }
    }

    func testRemuxWriterAcceptsReorderedPTSWithIncreasingDTSAndRejectsDTSRegression() async throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264,
            sampleEntry: .avc3,
            seed: 9_300,
            frames: [
                .init(pts: 7_000, dts: 6_999, isIDR: true),
                .init(pts: 7_066, dts: 7_000, isIDR: false),
                .init(pts: 7_100, dts: 7_020, isIDR: false),
                .init(pts: 7_033, dts: 7_033, isIDR: false),
            ]
        )
        let writer = try Task17Fixtures.makeWriter(
            seed: 9_300, kind: .video, writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary
        )
        try writer.start(at: CMTime(value: 10, timescale: 1))
        for index in [0, 1, 3] {
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[index], admission: fixture.admissions[index]
            )
            try await writer.appendRemuxVideoAwaitingReadiness(
                submission,
                ticket: try fixture.boundary.issueRemuxVideoAppend(
                    for: submission, writerBinding: writer.binding
                )
            )
        }
        let regressed = try fixture.builder.makeSubmission(
            for: fixture.timed[2], admission: fixture.admissions[2]
        )
        let ticket = try fixture.boundary.issueRemuxVideoAppend(
            for: regressed, writerBinding: writer.binding
        )
        await assertWriterThrowsError(try await writer.appendRemuxVideoAwaitingReadiness(regressed, ticket: ticket)) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
        }
        XCTAssertNil(ticket.committedBoundary,
                     "DTS 倒退必须在系统 append 与边界提交之前失败")
    }

    func testRemuxTicketIsSingleUseAndAppendFailureDoesNotCommitBoundary() throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .hevc, sampleEntry: .hvc1, seed: 9_400
        )
        let failedFactory = Task17FakeSystemWriterFactory(failurePoint: .append)
        let failedWriter = try Task17Fixtures.makeWriter(
            seed: 9_400, kind: .video, writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: failedFactory
        )
        try failedWriter.start(at: CMTime(value: 10, timescale: 1))
        let submission = try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0]
        )
        let otherBinding = Task17Fixtures.binding(seed: 9_401)
        XCTAssertThrowsError(try fixture.boundary.issueRemuxVideoAppend(
            for: submission, writerBinding: otherBinding
        )) { error in
            XCTAssertEqual(error as? HLSVideoRemuxSubmissionFailure, .writerAttemptMismatch)
        }
        let ticket = try fixture.boundary.issueRemuxVideoAppend(
            for: submission, writerBinding: failedWriter.binding
        )
        XCTAssertThrowsError(try failedWriter.appendRemuxVideo(submission, ticket: ticket))
        XCTAssertEqual(fixture.boundary.commonBoundaries.count, 1,
                       "系统 append 失败不得提交边界")
        XCTAssertThrowsError(try failedWriter.appendRemuxVideo(submission, ticket: ticket),
                             "失败 ticket 不得重放")
    }

    func testRemuxBuilderRejectsParameterAndFormatDriftBeforeTicket() throws {
        let frozen = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 9_500
        )
        var changedSPS = AssemblerTestFixtures.h264SPS
        changedSPS[3] = changedSPS[3] &+ 1
        let drift = try Task17Fixtures.remuxFixture(
            codec: .h264,
            sampleEntry: .avc1,
            seed: 9_501,
            parameterSetsOverride: [changedSPS, AssemblerTestFixtures.h264PPS]
        )
        XCTAssertThrowsError(try frozen.builder.makeSubmission(
            for: drift.timed[0], admission: drift.admissions[0]
        )) { error in
            XCTAssertEqual(error as? HLSVideoRemuxSubmissionFailure, .formatMismatch)
        }
        XCTAssertEqual(frozen.boundary.commonBoundaries.count, 1,
                       "格式漂移必须在旧 writer ticket 之前拒绝")
    }

    func testRemuxSubmissionFreezesOutputBeforeMutableSourceSampleChanges() throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 9_600
        )
        let submission = try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0]
        )
        let sourceSample = fixture.timed[0].source.sampleBuffer
        let sourceLength = CMBlockBufferGetDataLength(try XCTUnwrap(
            CMSampleBufferGetDataBuffer(sourceSample)
        ))
        try Task17Fixtures.replacePayload(
            sourceSample, with: Data(repeating: 0xA5, count: sourceLength)
        )
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 9_600, kind: .video, writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: factory
        )
        try writer.start(at: CMTime(value: 10, timescale: 1))
        try writer.appendRemuxVideo(
            submission,
            ticket: try fixture.boundary.issueRemuxVideoAppend(
                for: submission, writerBinding: writer.binding
            )
        )
        XCTAssertEqual(factory.lastWriter?.appendCount, 1,
                       "writer 只能物化 builder 已冻结且未外露的输出 bytes")
    }

    func testRemuxOutputAdmissionRejectsBeforeMaterializationWithoutLedgerSideEffect() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 9_700,
            applicationLedger: ledger
        )
        let remaining = HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes
            - ledger.chargedBytes
        let blocker = try ledger.reserve(allocationIdentity: UUID(), bytes: remaining)
        defer { ledger.release(blocker) }
        let before = ledger.chargedBytes
        XCTAssertThrowsError(try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0]
        )) { error in
            XCTAssertEqual(error as? HLSVideoRemuxSubmissionFailure, .allocationRejected)
        }
        XCTAssertEqual(ledger.chargedBytes, before,
                       "拒绝必须发生在 Data/CMBlockBuffer 构造及新 reservation 之前")
        XCTAssertEqual(fixture.boundary.commonBoundaries.count, 1,
                       "准入拒绝不能签发或提交 writer ticket")
    }

    func testRealSystemWriterConsumesPrivateRemuxPayloadAndProducesValidatedObjects()
        async throws {
        for (index, entry) in [
            HLSVideoSampleEntry.avc1, .avc3, .hvc1, .hev1,
        ].enumerated() {
            let fixture = try Task17Fixtures.remuxFixture(
                codec: index < 2 ? .h264 : .hevc,
                sampleEntry: entry,
                seed: UInt64(9_800 + index)
            )
            let collector = Task17ObjectCollector()
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(9_800 + index), kind: .video,
                writerBinding: fixture.binding,
                sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary, collector: collector
            )
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[0], admission: fixture.admissions[0]
            )
            try writer.start(at: CMTime(value: 10, timescale: 1))
            try await writer.appendRemuxVideoAwaitingReadiness(
                submission,
                ticket: try fixture.boundary.issueRemuxVideoAppend(
                    for: submission, writerBinding: writer.binding
                )
            )
            _ = try await writer.finish()
            let initialization = try XCTUnwrap(
                collector.objects.first { $0.kind == .initialization }
            )
            let media = try XCTUnwrap(collector.objects.first { $0.kind == .media })
            let proof = try FinalFMP4Validator(
                binding: writer.binding, mediaType: .video
            ).validateInitialization(initialization)
            XCTAssertNoThrow(
                try SegmentTimelineValidator(proof: proof).validate(media, using: proof)
            )
            let marker = String(bytes: [
                UInt8(truncatingIfNeeded: entry.fourCharacterCode >> 24),
                UInt8(truncatingIfNeeded: entry.fourCharacterCode >> 16),
                UInt8(truncatingIfNeeded: entry.fourCharacterCode >> 8),
                UInt8(truncatingIfNeeded: entry.fourCharacterCode),
            ], encoding: .ascii)!
            XCTAssertTrue(Task17Fixtures.hasTopLevelMarker(marker, in: initialization.bytes))
            XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("moof", in: media.bytes))
            if entry == .hvc1 || entry == .hev1 {
                XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("colr", in: initialization.bytes))
                XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("mdcv", in: initialization.bytes))
                XCTAssertTrue(Task17Fixtures.hasTopLevelMarker("clli", in: initialization.bytes))
                XCTAssertNotNil(
                    media.bytes.range(of: Task17Fixtures.task22HEVCHDRSEI()),
                    "真实 HEVC SEI 必须保留在 sealed media 字节中"
                )
            }
            XCTAssertTrue(try XCTUnwrap(initialization.publicationEvidence).matches(initialization))
            XCTAssertTrue(try XCTUnwrap(media.publicationEvidence).matches(media))

            let frozenBytes = initialization.bytes
            var callerCopy = frozenBytes
            callerCopy[callerCopy.startIndex] ^= 0xFF
            XCTAssertEqual(initialization.bytes, frozenBytes,
                           "回调对象必须保留 immutable copy，调用方副本不能回写")
        }
    }

    func testRemuxRolloverResignsImmutableAttemptForSamePendingCore() async throws {
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 39_100,
            frames: [
                .init(pts: 10_000, dts: 10_000, isIDR: true),
                .init(pts: 11_000, dts: 11_000, isIDR: true),
            ],
            frameDuration: CMTime(value: 1, timescale: 1)
        )
        let transferGate = Task22TransferReleaseGate()
        let first = try Task17Fixtures.makeWriter(
            seed: 39_100, kind: .video,
            writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 2),
            transferGate: transferGate
        )
        try first.start(at: CMTime(value: 10, timescale: 1))
        let accepted = try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0]
        )
        try await first.appendRemuxVideoAwaitingReadiness(
            accepted,
            ticket: try fixture.boundary.issueRemuxVideoAppend(
                for: accepted, writerBinding: first.binding)
        )
        let pending = try fixture.builder.makeSubmission(
            for: fixture.timed[1], admission: fixture.admissions[1]
        )
        let oldAttempt = try pending.claimWriterAttempt(binding: first.binding)
        let oldTicket = try fixture.boundary.issueRemuxVideoAppend(for: oldAttempt)
        await assertWriterThrowsError(try await first.appendRemuxVideoAwaitingReadiness(oldAttempt, ticket: oldTicket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        XCTAssertNil(oldTicket.committedBoundary)

        let finishReturned = DispatchSemaphore(value: 0)
        let finishTask = Task {
            defer { finishReturned.signal() }
            return try await first.finishWriterWindow()
        }
        XCTAssertTrue(transferGate.waitForObjectCount(2))
        XCTAssertEqual(finishReturned.wait(timeout: .now()), .timedOut,
                       "真实 terminal 不能越过仍被 publication 持有的 transfer")
        transferGate.releaseAll()
        let continuation = try await finishTask.value
        let nextBinding = Task17Fixtures.rolloverBinding(
            from: first.binding,
            writerIdentity: .init(rawValue: 39_101)
        )
        let next = try Task17Fixtures.makeWriter(
            seed: 39_101, kind: .video,
            writerBinding: nextBinding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 2),
            writerWindowContinuation: continuation,
            releaseTransfersImmediately: true
        )
        let admission = try XCTUnwrap(next.writerWindowAdmission)
        let nextAttempt = try pending.claimWriterAttempt(
            binding: next.binding, admission: admission
        )
        XCTAssertEqual(oldAttempt.pendingIdentity, nextAttempt.pendingIdentity)
        XCTAssertNotEqual(oldAttempt.attemptIdentity, nextAttempt.attemptIdentity)
        try next.start(at: .zero)
        let nextTicket = try fixture.boundary.issueRemuxVideoAppend(for: nextAttempt)
        await assertWriterNoThrow(try await next.appendRemuxVideoAwaitingReadiness(nextAttempt, ticket: nextTicket))
        let staleTicket = try fixture.boundary.issueRemuxVideoAppend(for: oldAttempt)
        await assertWriterThrowsError(try await next.appendRemuxVideoAwaitingReadiness(oldAttempt, ticket: staleTicket))
        XCTAssertNil(staleTicket.committedBoundary)
        XCTAssertThrowsError(try pending.claimWriterAttempt(
            binding: next.binding, admission: admission
        ))
        _ = next.cancel()
    }

    func testSuccessorAttemptAllocationBackpressureDoesNotConsumeAdmissionOrPending()
        async throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 39_105,
            frames: [
                .init(pts: 0, dts: 0, isIDR: true),
                .init(pts: 1, dts: 1, isIDR: true),
            ], frameDuration: CMTime(value: 1, timescale: 1),
            frameTimestampTimescale: 1,
            applicationLedger: ledger)
        let first = try Task17Fixtures.makeWriter(
            seed: 39_105, kind: .video, writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 2),
            releaseTransfersImmediately: true)
        try first.start(at: .zero)
        let accepted = try fixture.builder.makeSubmission(
            for: fixture.timed[0], admission: fixture.admissions[0])
        try await first.appendRemuxVideoAwaitingReadiness(
            accepted,
            ticket: try fixture.boundary.issueRemuxVideoAppend(
                for: accepted, writerBinding: first.binding))
        let pending = try fixture.builder.makeSubmission(
            for: fixture.timed[1], admission: fixture.admissions[1])
        let oldAttempt = try pending.claimWriterAttempt(binding: first.binding)
        let oldTicket = try fixture.boundary.issueRemuxVideoAppend(for: oldAttempt)
        await assertWriterThrowsError(try await first.appendRemuxVideoAwaitingReadiness(oldAttempt, ticket: oldTicket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        let continuation = try await first.finishWriterWindow()
        let nextBinding = Task17Fixtures.rolloverBinding(
            from: first.binding, writerIdentity: .init(rawValue: 39_106))
        let nextFactory = Task17FakeSystemWriterFactory()
        let next = try Task17Fixtures.makeWriter(
            seed: 39_106, kind: .video, writerBinding: nextBinding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: nextFactory,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 2),
            writerWindowContinuation: continuation,
            releaseTransfersImmediately: true)
        let admission = try XCTUnwrap(next.writerWindowAdmission)
        let beforePressure = ledger.chargedBytes
        let pressure = try ledger.reserve(
            allocationIdentity: UUID(),
            bytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes
                - beforePressure)
        let pressured = ledger.chargedBytes
        XCTAssertThrowsError(try pending.claimWriterAttempt(
            binding: nextBinding, admission: admission)) {
            XCTAssertEqual($0 as? HLSVideoRemuxSubmissionFailure, .allocationRejected)
        }
        XCTAssertEqual(ledger.chargedBytes, pressured)
        XCTAssertEqual(nextFactory.lastWriter?.appendCount, 0)
        XCTAssertNil(oldTicket.committedBoundary)
        XCTAssertEqual(fixture.boundary.usage.lastLogicalSequence, 0)
        ledger.release(pressure)
        XCTAssertEqual(ledger.chargedBytes, beforePressure)
        let retry = try pending.claimWriterAttempt(
            binding: nextBinding, admission: admission)
        XCTAssertEqual(retry.pendingIdentity, ObjectIdentifier(pending))
        XCTAssertEqual(nextFactory.lastWriter?.appendCount, 0)
        _ = next.cancel()
    }

    func testRemuxSuccessorRejectsFirstDecodeCadenceGapDuplicateAndBackwardWithoutMutation()
        async throws {
        let candidateIndexes = [3, 1, 0]
        for (offset, candidateIndex) in candidateIndexes.enumerated() {
            let seed = UInt64(39_300 + offset * 10)
            let predecessor = try await makeRealRemuxWindowContinuation(
                seed: seed, acceptedInputCount: 2)
            guard case let .remuxVideo(_, expectedDTS) = predecessor.continuation.cadence
            else { return XCTFail("remux continuation 必须携带 exact-next DTS") }
            let candidate = try Task17Fixtures.remuxFixture(
                codec: .h264, sampleEntry: .avc1, seed: seed,
                frames: [
                    .init(pts: 10, dts: 10, isIDR: true),
                    .init(pts: 11, dts: 11, isIDR: true),
                    .init(pts: 12, dts: 12, isIDR: true),
                    .init(pts: 13, dts: 13, isIDR: true),
                ],
                frameDuration: CMTime(value: 1, timescale: 1),
                frameTimestampTimescale: 1)
            let nextBinding = Task17Fixtures.rolloverBinding(
                from: predecessor.binding,
                writerIdentity: .init(rawValue: seed + 50_000))
            let next = try Task17Fixtures.makeWriter(
                seed: seed + 1, kind: .video, writerBinding: nextBinding,
                sourceFormatHint: predecessor.format,
                boundary: predecessor.boundary,
                ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 2),
                writerWindowContinuation: predecessor.continuation,
                releaseTransfersImmediately: true)
            let invalid = try candidate.builder.makeSubmission(
                for: candidate.timed[candidateIndex],
                admission: candidate.admissions[candidateIndex])
            let attempt = try invalid.claimWriterAttempt(
                binding: nextBinding,
                admission: try XCTUnwrap(next.writerWindowAdmission))
            let actualDTS = try XCTUnwrap(attempt.decodeTimeStamp)
            if offset == 0 {
                XCTAssertGreaterThan(CMTimeCompare(actualDTS.cmTime, expectedDTS.cmTime), 0)
            } else if offset == 1 {
                XCTAssertEqual(actualDTS, try expectedDTS.subtracting(
                    ExactMediaTime(value: 1, timescale: 1)))
            } else {
                XCTAssertLessThan(CMTimeCompare(actualDTS.cmTime, expectedDTS.cmTime), 0)
            }
            try next.start(at: .zero)
            let before = predecessor.boundary.usage
            let ticket = try predecessor.boundary.issueRemuxVideoAppend(for: attempt)
            await assertWriterThrowsError(try await next.appendRemuxVideoAwaitingReadiness(attempt, ticket: ticket)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
            }
            XCTAssertNil(ticket.committedBoundary)
            XCTAssertEqual(predecessor.boundary.usage, before)
            XCTAssertEqual(next.usage.retainedTerminalOwnershipCount, 0)
            _ = next.cancel()
        }
    }

    func testRealSystemVTSuccessorRejectsFirstPTSAndDurationDiscontinuityWithoutMutation()
        async throws {
        try requireAppleTVHardwareVTTestEnvironment()
        for mutation in Task22GenericVideoPublicationHarness.SystemVTCadenceMutation.allCases {
            let harness = try Task22GenericVideoPublicationHarness(
                audioKind: .ac3, videoMode: .systemVT)
            try await harness.exerciseSystemVTSuccessorFirstCadenceRejection(mutation)
        }
    }

    func testRealRemuxExceeds384AppendsAcrossThreePhysicalWriterWindows()
        async throws {
        let frames = (0..<385).map { index in
            Task17Fixtures.RemuxFrame(
                pts: 300_000 + Int64(index * 1_000),
                dts: 300_000 + Int64(index * 1_000),
                isIDR: true)
        }
        let fixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 39_500,
            frames: frames,
            frameDuration: CMTime(value: 1, timescale: 30),
            frameTimestampTimescale: 30_000)
        var binding = fixture.binding
        var builder = fixture.builder
        var writer = try Task17Fixtures.makeWriter(
            seed: 39_500, kind: .video, writerBinding: binding,
            sourceFormatHint: builder.formatDescription,
            boundary: fixture.boundary,
            ownershipLimits: .init(rolloverThreshold: 160, hardCapacity: 384),
            releaseTransfersImmediately: true)
        try writer.start(at: CMTime(value: 10, timescale: 1))

        var inputIndex = 0
        var windowInputCounts: [Int] = []
        while inputIndex < fixture.timed.count {
            let submission = try builder.makeSubmission(
                for: fixture.timed[inputIndex],
                admission: fixture.admissions[inputIndex])
            do {
                try await writer.appendRemuxVideoAwaitingReadiness(
                    submission,
                    ticket: try fixture.boundary.issueRemuxVideoAppend(
                        for: submission, writerBinding: writer.binding))
                inputIndex += 1
            } catch SegmentedFMP4WriterFailure.rolloverRequired {
                XCTAssertLessThanOrEqual(
                    writer.usage.retainedTerminalOwnershipCount, 384)
                let continuation = try await writer.finishWriterWindow()
                windowInputCounts.append(continuation.predecessorTerminal.inputCount)
                binding = Task17Fixtures.rolloverBinding(
                    from: binding,
                    writerIdentity: .init(rawValue: 49_500
                        + UInt64(windowInputCounts.count)))
                writer = try Task17Fixtures.makeWriter(
                    seed: 39_500, kind: .video, writerBinding: binding,
                    sourceFormatHint: builder.formatDescription,
                    boundary: fixture.boundary,
                    ownershipLimits: .init(rolloverThreshold: 160, hardCapacity: 384),
                    writerWindowContinuation: continuation,
                    releaseTransfersImmediately: true)
                let admission = try XCTUnwrap(writer.writerWindowAdmission)
                builder = try HLSVideoRemuxSubmissionBuilder(
                    resuming: builder, binding: binding, admission: admission)
                let attempt = try submission.claimWriterAttempt(
                    binding: binding, admission: admission)
                try writer.start(at: .zero)
                try await writer.appendRemuxVideoAwaitingReadiness(
                    attempt,
                    ticket: try fixture.boundary.issueRemuxVideoAppend(for: attempt))
                inputIndex += 1
            }
        }
        let final = try await writer.finish()
        windowInputCounts.append(final.inputCount)
        XCTAssertEqual(windowInputCounts.count, 3)
        XCTAssertEqual(windowInputCounts.reduce(0, +), 385)
        XCTAssertTrue(windowInputCounts.allSatisfy { $0 <= 384 })
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
    }

    func testCurrentFinalVideoProjectionAuthenticatesLogicalScopeAcrossRealWriterRollover() async throws {
        try await exerciseRealRemuxAndCompressedAudioPublication(.ac3, verifyFinalVideoContinuation: true)
    }

    func testRealRemuxThreeWriterWindowsKeepCanonicalInitAndServeEachWindowOverHTTP()
        async throws {
        try await exerciseRealRemuxAndCompressedAudioPublication(.ac3)
    }

    func testRealRemuxAndEAC3ThreeWriterWindowsServeCanonicalResourcesOverHTTP()
        async throws {
        try await exerciseRealRemuxAndCompressedAudioPublication(.eac3)
    }

    func testRealSystemVTOutputExceeds384AcrossThreeWriterWindowsAndHTTP()
        async throws {
        try requireAppleTVHardwareVTTestEnvironment()
        try await exerciseRealRemuxAndCompressedAudioPublication(
            .ac3, videoMode: .systemVT)
    }
}
