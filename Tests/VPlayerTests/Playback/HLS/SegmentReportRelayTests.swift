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

final class SegmentReportRelayTests: SegmentedFMP4WriterTestCase {
    func testRelayAcceptsOutOfOrderSynchronousAsynchronousAndSlowCurrentCallbacks() throws {
        let binding = Task17Fixtures.binding(seed: 300)
        let collector = Task17ObjectCollector()
        let relay = SegmentReportRelay(
            binding: binding,
            limits: .audio,
            capacity: 8,
            objectSink: collector.append
        )
        let tickets = try (0..<3).map {
            try relay.reserve(
                kind: .media,
                logicalSequence: UInt64($0),
                projectedByteCount: 32
            )
        }
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "org.vplayer.tests.task17.callbacks", attributes: .concurrent)
        for index in [2, 0, 1] {
            group.enter()
            queue.async {
                if index == 1 { usleep(20_000) }
                let result = relay.receive(Task17Fixtures.delivery(
                    binding: binding,
                    ticket: tickets[index],
                    logicalSequence: UInt64(index),
                    byte: UInt8(index + 1)
                ))
                if case let .accepted(acceptance) = result {
                    XCTAssertTrue(relay.consumePublication(acceptance) { $0() })
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(collector.objects.map(\.logicalSequence).sorted(), [0, 1, 2])
        XCTAssertEqual(relay.usage.reservedSlots, 0)
        XCTAssertEqual(relay.usage.writerBacklogSegmentCount, 0)
        XCTAssertEqual(relay.usage.writerBacklogBytes, 0)
    }

    func testRelayRejectsDuplicateStaleAndMismatchedCallbacksAndZerosReservations() throws {
        let first = Task17Fixtures.binding(seed: 400, generation: 1)
        let second = Task17Fixtures.binding(seed: 400, generation: 2)
        let collector = Task17ObjectCollector()
        let relay = SegmentReportRelay(binding: first, limits: .audio, capacity: 8, objectSink: collector.append)
        let acceptedTicket = try relay.reserve(kind: .media, logicalSequence: 0, projectedByteCount: 8)
        let accepted = Task17Fixtures.delivery(binding: first, ticket: acceptedTicket, logicalSequence: 0, byte: 1)
        guard case let .accepted(acceptance) = relay.receive(accepted) else {
            return XCTFail("首个 callback 必须被 relay 接纳")
        }
        XCTAssertTrue(relay.consumePublication(acceptance) { $0() })
        XCTAssertEqual(relay.receive(accepted), .discarded)

        let staleTicket = try relay.reserve(kind: .media, logicalSequence: 1, projectedByteCount: 8)
        XCTAssertTrue(relay.rebind(to: second))
        XCTAssertEqual(relay.receive(Task17Fixtures.delivery(
            binding: first,
            ticket: staleTicket,
            logicalSequence: 1,
            byte: 2
        )), .fatal(.callbackIdentityMismatch))

        let wrongTicket = try relay.reserve(kind: .media, logicalSequence: 2, projectedByteCount: 8)
        var wrongWriter = Task17Fixtures.delivery(binding: second, ticket: wrongTicket, logicalSequence: 2, byte: 3)
        wrongWriter = wrongWriter.replacing(writerIdentity: FMP4WriterIdentity(rawValue: 999))
        XCTAssertEqual(relay.receive(wrongWriter), .fatal(.callbackIdentityMismatch))

        let wrongSequence = try relay.reserve(kind: .media, logicalSequence: 3, projectedByteCount: 8)
        XCTAssertEqual(relay.receive(Task17Fixtures.delivery(
            binding: second,
            ticket: wrongSequence,
            logicalSequence: 4,
            byte: 4
        )), .fatal(.callbackIdentityMismatch))

        XCTAssertEqual(collector.objects.count, 1)
        XCTAssertEqual(relay.usage.reservedSlots, 0)
        XCTAssertEqual(relay.usage.writerBacklogSegmentCount, 0)
        XCTAssertEqual(relay.usage.writerBacklogBytes, 0)
    }

    func testSystemFailuresAndIllegalOrderDoNotPublishAndReleaseOwnershipExactlyOnce() throws {
        let cases: [(Task17SystemFailurePoint, Int)] = [
            (.start, 0),
            (.readiness, 0),
            (.append, 1),
            (.flush, 47),
        ]
        for (offset, entry) in cases.enumerated() {
            let factory = Task17FakeSystemWriterFactory(failurePoint: entry.0)
            let collector = Task17ObjectCollector()
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(500 + offset),
                kind: .aac,
                factory: factory,
                collector: collector
            )
            if entry.0 == .start {
                XCTAssertThrowsError(try writer.start(at: CMTime(value: 10, timescale: 1))) { error in
                    XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .systemFailure)
                }
            } else {
                try writer.start(at: CMTime(value: 10, timescale: 1))
                let epoch: AACEncodedEpoch
                if entry.0 == .flush {
                    // 47 个连续 AU 恰好到一秒边界；后块沿用同一 identity、时间和首尾 trim。
                    let complete = try Task17Fixtures.aacEpoch(bufferCount: 49)
                    let first = Task17TerminalAACChunk.make(complete, range: 0..<47)
                    try writer.appendAACEncodedEpoch(
                        first,
                        coordinator: try Task17Fixtures.aacCoordinator(epoch: first, writer: writer)
                    )
                    epoch = Task17TerminalAACChunk.make(complete, range: 47..<49)
                } else {
                    epoch = try Task17Fixtures.aacEpoch(bufferCount: 1)
                }
                XCTAssertThrowsError(try writer.appendAACEncodedEpoch(
                    epoch,
                    coordinator: try Task17Fixtures.aacCoordinator(epoch: epoch, writer: writer)
                )) { error in
                    XCTAssertEqual(error as? SegmentedFMP4WriterFailure,
                                   entry.0 == .readiness ? .notReady : .systemFailure)
                }
            }
            XCTAssertEqual(factory.lastWriter?.appendCount ?? 0, entry.1)
            XCTAssertEqual(factory.lastWriter?.calls.filter { $0 == .flush }.count,
                           entry.0 == .flush ? 1 : 0)
            XCTAssertEqual(factory.lastWriter?.cancelCount, 1)
            XCTAssertTrue(factory.lastWriter?.isTerminal == true)
            XCTAssertTrue(collector.objects.filter { $0.kind == .media }.isEmpty)
            XCTAssertEqual(writer.terminalReceipt?.terminalReason, .failed)
            XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
            XCTAssertEqual(writer.usage.pendingCallbackCount, 0)
            let receipt = try XCTUnwrap(writer.terminalReceipt)
            XCTAssertEqual(writer.cancel(), receipt)
            XCTAssertEqual(factory.lastWriter?.cancelCount, 1)
        }

        let illegal = try Task17Fixtures.makeWriter(
            seed: 510,
            kind: .aac,
            factory: Task17FakeSystemWriterFactory()
        )
        let illegalEpoch = try Task17Fixtures.aacEpoch(bufferCount: 1)
        XCTAssertThrowsError(try illegal.appendAACEncodedEpoch(
            illegalEpoch,
            coordinator: try Task17Fixtures.aacCoordinator(epoch: illegalEpoch, writer: illegal)
        )) { error in
            XCTAssertEqual(error as? SegmentedFMP4WriterFailure, .illegalState)
        }
    }

    func testSealedObjectCopiesMutableInputSeparatesKindsAndIsOneShot() throws {
        let binding = Task17Fixtures.binding(seed: 1_700)
        let collector = Task17ObjectCollector()
        let relay = SegmentReportRelay(binding: binding, limits: .audio, capacity: 8, objectSink: collector.append)
        let mutable = NSMutableData(data: Data([1, 2, 3, 4]))
        let ticket = try relay.reserve(kind: .initialization, logicalSequence: 0, projectedByteCount: 4)
        let delivery = SegmentCallbackDelivery(
            binding: binding,
            writerIdentity: binding.writerIdentity,
            ticket: ticket,
            logicalSequence: 0,
            kind: .initialization,
            bytes: mutable,
            report: SegmentReportReference(evidence: .init(systemReport: nil, earliestPresentationTimeStamp: nil))
        )
        guard case let .accepted(acceptance) = relay.receive(delivery) else {
            return XCTFail("首个 callback 必须被 relay 接纳")
        }
        XCTAssertTrue(relay.consumePublication(acceptance) { $0() })
        var replacement = [UInt8](repeating: 9, count: 4)
        mutable.replaceBytes(in: NSRange(location: 0, length: 4), withBytes: &replacement)
        let sealed = try XCTUnwrap(collector.objects.first)
        XCTAssertEqual(sealed.bytes, Data([1, 2, 3, 4]))
        XCTAssertEqual(sealed.digest, Data(SHA256.hash(data: Data([1, 2, 3, 4]))))
        XCTAssertEqual(relay.receive(delivery), .discarded)
        XCTAssertEqual(collector.objects.count, 1)

        let wrongKind = try relay.reserve(kind: .media, logicalSequence: 1, projectedByteCount: 4)
        XCTAssertEqual(relay.receive(SegmentCallbackDelivery(
            binding: binding,
            writerIdentity: binding.writerIdentity,
            ticket: wrongKind,
            logicalSequence: 1,
            kind: .initialization,
            bytes: NSData(data: Data([5, 6, 7, 8])),
            report: SegmentReportReference(evidence: .init(systemReport: nil, earliestPresentationTimeStamp: nil))
        )), .fatal(.callbackIdentityMismatch))
        XCTAssertEqual(collector.objects.count, 1)
        XCTAssertEqual(relay.usage.reservedSlots, 0)
    }

    func testActualCallbackCapacityAndUnpublishedSequenceLeasesCannotBeBypassed() async throws {
        let limits = FMP4WriterLimits(
            writerSoftSegmentCount: 1,
            writerHardSegmentCount: 3,
            writerSoftByteCount: 192,
            writerHardByteCount: 256
        )
        let acceptedFactory = Task17FakeSystemWriterFactory(mediaPayloadByteCount: 240)
        let acceptedFixture = try Task17Fixtures.realH264Sample()
        let acceptedBoundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let acceptedWriter = try Task17Fixtures.makeWriter(
            seed: 2_700,
            kind: .video,
            sourceFormatHint: acceptedFixture.format,
            boundary: acceptedBoundary,
            factory: acceptedFactory,
            limits: limits
        )
        let output = Task17Fixtures.videoOutput(
            fixture: acceptedFixture,
            generation: 91,
            accessUnitID: 92,
            sequenceNumber: 93
        )
        try acceptedWriter.start(at: .zero)
        try acceptedWriter.appendVideo(
            output,
            ticket: try acceptedBoundary.issueVideoAppend(
                for: output,
                writerBinding: acceptedWriter.binding
            )
        )
        let acceptedReceipt = try await acceptedWriter.finish()
        XCTAssertEqual(acceptedReceipt.terminalReason, .finished)

        let rejectedFactory = Task17FakeSystemWriterFactory(mediaPayloadByteCount: 257)
        let rejectedFixture = try Task17Fixtures.realH264Sample()
        let rejectedBoundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let rejectedWriter = try Task17Fixtures.makeWriter(
            seed: 2_701,
            kind: .video,
            sourceFormatHint: rejectedFixture.format,
            boundary: rejectedBoundary,
            factory: rejectedFactory,
            limits: limits
        )
        let rejectedOutput = Task17Fixtures.videoOutput(
            fixture: rejectedFixture,
            generation: 94,
            accessUnitID: 95,
            sequenceNumber: 96
        )
        try rejectedWriter.start(at: .zero)
        try rejectedWriter.appendVideo(
            rejectedOutput,
            ticket: try rejectedBoundary.issueVideoAppend(
                for: rejectedOutput,
                writerBinding: rejectedWriter.binding
            )
        )
        do {
            _ = try await rejectedWriter.finish()
            XCTFail("actual callback 超过 hard cap 必须失败")
        } catch {}
        XCTAssertEqual(rejectedFactory.lastWriter?.cancelCount, 1)

        let cumulativeLimits = FMP4WriterLimits(
            writerSoftSegmentCount: 1,
            writerHardSegmentCount: 3,
            writerSoftByteCount: 128,
            writerHardByteCount: 256
        )
        let cumulativeFactory = Task17FakeSystemWriterFactory(mediaPayloadByteCount: 90)
        let cumulativeFixture = try Task17Fixtures.realH264Sample()
        let cumulativeBoundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let cumulativeWriter = try Task17Fixtures.makeWriter(
            seed: 2_704,
            kind: .video,
            sourceFormatHint: cumulativeFixture.format,
            boundary: cumulativeBoundary,
            factory: cumulativeFactory,
            limits: cumulativeLimits
        )
        try cumulativeWriter.start(at: .zero)
        for sequence in 0..<3 {
            let timedFixture = try Task17Fixtures.realH264Sample(
                presentationTimeStamp: CMTime(value: Int64(sequence), timescale: 1),
                duration: CMTime(value: 1, timescale: 30)
            )
            let timedOutput = Task17Fixtures.videoOutput(
                fixture: timedFixture,
                generation: 101,
                accessUnitID: UInt64(110 + sequence),
                sequenceNumber: UInt64(120 + sequence)
            )
            if sequence == 0 {
                try cumulativeWriter.appendVideo(
                    timedOutput,
                    ticket: try cumulativeBoundary.issueVideoAppend(
                        for: timedOutput,
                        writerBinding: cumulativeWriter.binding
                    )
                )
            } else {
                try cumulativeWriter.appendVideo(
                    timedOutput,
                    ticket: try cumulativeBoundary.issueVideoAppend(
                        for: timedOutput,
                        writerBinding: cumulativeWriter.binding
                    )
                )
            }
        }
        do {
            _ = try await cumulativeWriter.finish()
            XCTFail("三个未发布 actual callback 的累计值超过 hard cap 必须失败")
        } catch {}
        XCTAssertEqual(cumulativeFactory.lastWriter?.cancelCount, 1)

        let firstRelay = SegmentReportRelay(
            binding: Task17Fixtures.binding(seed: 2_702),
            limits: .audio,
            capacity: 3,
            objectSink: { _ in }
        )
        let secondRelay = SegmentReportRelay(
            binding: Task17Fixtures.binding(seed: 2_703),
            limits: .audio,
            capacity: 3,
            objectSink: { _ in }
        )
        let lease = try firstRelay.reserveUnpublishedLogicalSegment(logicalSequence: 7)
        XCTAssertFalse(secondRelay.releaseUnpublishedLogicalSegment(lease))
        XCTAssertTrue(firstRelay.releaseUnpublishedLogicalSegment(lease))
        XCTAssertFalse(firstRelay.releaseUnpublishedLogicalSegment(lease))
        XCTAssertEqual(firstRelay.usage.unpublishedLogicalSegmentCount, 0)
    }

    func testSegmentCallbackRetiresEvidenceButNativeAliasesRemainPastTerminal() throws {
        let ac3Harness = try Task17AC3Harness(seed: 3_400)
        let secondAC3Harness = try Task17AC3Harness(seed: 3_401,
            admission: .directCompressed(Task17Fixtures.compressedOwner(seed: 3_400),
                branchGeneration: 3_411, admissionFenceRevision: 3_412))
        // 每个 AU 为 1536/48000 秒；第 33 个的 1.024 秒起点首次跨过一秒边界。
        let ac3Inputs = try (0...32).map { index in
            let harness = index == 32 ? secondAC3Harness : ac3Harness
            return (unit: try harness.makeAccessUnit(
                presentationTimeStamp: CMTime(value: Int64(index * 1_536), timescale: 48_000)
            ), coordinator: harness.coordinator)
        }
        let firstAC3 = ac3Inputs[0].unit
        let ac3Boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
        let ac3Factory = Task17FakeSystemWriterFactory()
        let ac3Writer = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_400,
            kind: .ac3,
            boundary: ac3Boundary,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: firstAC3),
            compressedFormatConfiguration: firstAC3.formatConfiguration,
            factory: ac3Factory
        )
        defer { _ = ac3Writer.cancel() }
        try ac3Boundary.registerAudioRendition(ac3Writer.binding.renditionIdentity, accessUnit: .ac3(sampleRate: 48_000), firstEffectiveStart: .zero)
        try ac3Writer.start(at: .zero)
        for input in ac3Inputs {
            try ac3Writer.appendCompressed(
                input.unit.writerSubmission,
                coordinator: input.coordinator,
                ticket: try ac3Boundary.issueCompressedAudioAppend(for: input.unit, writerBinding: ac3Writer.binding)
            )
        }
        XCTAssertEqual(ac3Factory.lastWriter?.appendCount, ac3Inputs.count)
        XCTAssertEqual(ac3Factory.lastWriter?.calls.filter { $0 == .flush }.count, 1)
        XCTAssertEqual(ac3Writer.usage.pendingCallbackCount, 0)
        XCTAssertEqual(ac3Writer.usage.retainedTerminalOwnershipCount, ac3Inputs.count)
        for input in ac3Inputs {
            XCTAssertEqual(input.coordinator.branchLeaseState(try XCTUnwrap(input.unit.directLeaseIdentity)),
                           .transferred(.compressedAccessUnit(try XCTUnwrap(input.unit.directBundleIdentity))))
        }
        XCTAssertEqual(ac3Writer.usage.segmentEvidenceCount, 1)
        let ac3Native = try XCTUnwrap(ac3Factory.lastWriter)
        var ac3Aliases = try (0..<ac3Inputs.count).map { try ac3Native.makeInputBlockAlias(at: $0) }
        _ = ac3Writer.cancel()
        XCTAssertEqual(ac3Writer.usage.segmentEvidenceCount, 0)
        XCTAssertEqual(ac3Writer.usage.liveInputCount, ac3Inputs.count)
        XCTAssertEqual(ac3Aliases.count, ac3Inputs.count)
        ac3Aliases.removeAll()
        XCTAssertEqual(ac3Writer.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertEqual(ac3Factory.lastWriter?.cancelCount, 1)
        for input in ac3Inputs {
            XCTAssertNil(input.coordinator.branchLeaseState(try XCTUnwrap(input.unit.directLeaseIdentity)))
            XCTAssertEqual(input.unit.confirmWriterTerminal(using: input.coordinator), 0)
        }

        let eac3Harness = try Task17EAC3Harness(seed: 3_410)
        let secondEAC3Harness = try Task17EAC3Harness(seed: 3_411,
            admission: .eac3Aggregation(Task17Fixtures.compressedOwner(seed: 3_410),
                branchGeneration: 3_421, admissionFenceRevision: 3_422))
        let eac3Inputs = try (0...32).map { index in
            let harness = index == 32 ? secondEAC3Harness : eac3Harness
            return (unit: try harness.makeSixMemberAccessUnit(
                presentationBase: CMTime(value: Int64(index * 1_536), timescale: 48_000)
            ), coordinator: harness.coordinator)
        }
        let firstEAC3 = eac3Inputs[0].unit
        let eac3Boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
        let eac3Factory = Task17FakeSystemWriterFactory()
        let eac3Writer = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_410,
            kind: .eac3,
            boundary: eac3Boundary,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: firstEAC3),
            compressedFormatConfiguration: firstEAC3.formatConfiguration,
            factory: eac3Factory
        )
        defer { _ = eac3Writer.cancel() }
        try eac3Boundary.registerAudioRendition(eac3Writer.binding.renditionIdentity, accessUnit: .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536), firstEffectiveStart: .zero)
        try eac3Writer.start(at: .zero)
        for input in eac3Inputs {
            try eac3Writer.appendCompressed(
                input.unit.writerSubmission,
                coordinator: input.coordinator,
                ticket: try eac3Boundary.issueCompressedAudioAppend(for: input.unit, writerBinding: eac3Writer.binding)
            )
        }
        XCTAssertEqual(eac3Factory.lastWriter?.appendCount, eac3Inputs.count)
        XCTAssertEqual(eac3Factory.lastWriter?.calls.filter { $0 == .flush }.count, 1)
        XCTAssertEqual(eac3Writer.usage.pendingCallbackCount, 0)
        XCTAssertEqual(eac3Writer.usage.retainedTerminalOwnershipCount, eac3Inputs.count)
        for input in eac3Inputs {
            let proof = try XCTUnwrap(input.unit.aggregationProof)
            XCTAssertEqual(proof.orderedAggregationLeaseIdentities.count, 6)
            for lease in proof.orderedAggregationLeaseIdentities.values {
                XCTAssertEqual(input.coordinator.branchLeaseState(lease),
                               .transferred(.eac3AccessUnit(try XCTUnwrap(input.unit.eac3BundleIdentity))))
            }
        }
        XCTAssertEqual(eac3Writer.usage.segmentEvidenceCount, 1)
        let eac3Native = try XCTUnwrap(eac3Factory.lastWriter)
        var eac3Aliases = try (0..<eac3Inputs.count).map { try eac3Native.makeInputBlockAlias(at: $0) }
        _ = eac3Writer.cancel()
        XCTAssertEqual(eac3Writer.usage.segmentEvidenceCount, 0)
        XCTAssertEqual(eac3Writer.usage.liveInputCount, eac3Inputs.count)
        XCTAssertEqual(eac3Aliases.count, eac3Inputs.count)
        eac3Aliases.removeAll()
        XCTAssertEqual(eac3Writer.usage.retainedTerminalOwnershipCount, 0)
        XCTAssertEqual(eac3Factory.lastWriter?.cancelCount, 1)
        XCTAssertEqual(eac3Harness.states, Array<AudioServiceBranchLeaseState?>(repeating: nil, count: 32 * 6))
        XCTAssertEqual(secondEAC3Harness.states, Array<AudioServiceBranchLeaseState?>(repeating: nil, count: 6))
        for input in eac3Inputs {
            XCTAssertEqual(input.unit.confirmWriterTerminal(using: input.coordinator), 0)
        }
    }

    func testAACBatchAndCallbackCASAccountWholeProjectedAndRemainingBacklog() throws {
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 2)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1)))
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_500,
            kind: .aac,
            boundary: boundary,
            sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            factory: factory,
            limits: FMP4WriterLimits(writerSoftSegmentCount: 1, writerHardSegmentCount: 3, writerSoftByteCount: 120, writerHardByteCount: 150)
        )
        try boundary.registerAudioRendition(writer.binding.renditionIdentity, accessUnit: .aac(sampleRate: 48_000), firstEffectiveStart: CMTime(value: 10, timescale: 1))
        try writer.start(at: CMTime(value: 10, timescale: 1))
        XCTAssertThrowsError(try writer.appendAACEncodedEpoch(
            epoch,
            coordinator: boundary
        ))
        XCTAssertEqual(factory.lastWriter?.appendCount, 0)
        _ = writer.cancel()

        for (actual, accepted) in [(59, true), (60, true), (61, false)] {
            let binding = Task17Fixtures.binding(seed: UInt64(3_510 + actual))
            let relay = SegmentReportRelay(
                binding: binding,
                limits: FMP4WriterLimits(writerSoftSegmentCount: 2, writerHardSegmentCount: 3, writerSoftByteCount: 80, writerHardByteCount: 100),
                capacity: 8,
                objectSink: { _ in }
            )
            let first = try relay.reserve(kind: .media, logicalSequence: 0, projectedByteCount: 40)
            let second = try relay.reserve(kind: .media, logicalSequence: 1, projectedByteCount: 40)
            let result = relay.receive(SegmentCallbackDelivery(
                binding: binding,
                writerIdentity: binding.writerIdentity,
                ticket: first,
                logicalSequence: 0,
                kind: .media,
                bytes: NSData(data: Data(repeating: 0x5a, count: actual)),
                report: SegmentReportReference(evidence: .init(systemReport: nil, earliestPresentationTimeStamp: nil))
            ))
            if accepted {
                guard case .accepted = result else { return XCTFail("remaining projected + actual 位于 hard cap 内必须接纳") }
            } else {
                XCTAssertEqual(result, .fatal(.writerHardCapacityExceeded))
            }
            XCTAssertTrue(relay.discard(second))
        }
    }

    func testPublicationSinkReentrantCancelObservesFullyCommittedCallbackState() throws {
        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero, videoMode: .passthrough))
        let binding = Task17Fixtures.binding(seed: 3_600)
        let probe = Task17ReentrantPublicationProbe()
        let relay = SegmentReportRelay(binding: binding, limits: .video, capacity: 8, objectSink: probe.receive)
        let factory = Task17FakeSystemWriterFactory()
        let firstFixture = try Task17Fixtures.realH264Sample()
        let writer = try SegmentedFMP4Writer(
            binding: binding,
            trackKind: .video,
            sourceFormatHint: firstFixture.format,
            boundarySession: boundary.session,
            compressedFormatConfiguration: nil,
            relay: relay,
            systemFactory: factory
        )
        probe.writer = writer
        try writer.start(at: .zero)
        let first = Task17Fixtures.videoOutput(fixture: firstFixture, generation: 361, accessUnitID: 362, sequenceNumber: 363)
        try writer.appendVideo(first, ticket: try boundary.issueVideoAppend(for: first, writerBinding: binding))
        let secondFixture = try Task17Fixtures.realH264Sample(presentationTimeStamp: CMTime(value: 1, timescale: 1))
        let second = Task17Fixtures.videoOutput(fixture: secondFixture, generation: 361, accessUnitID: 364, sequenceNumber: 365)
        try writer.appendVideo(second, ticket: try boundary.issueVideoAppend(for: second, writerBinding: binding))
        XCTAssertEqual(probe.wait(timeout: .now() + 2), .success)
        let receipt = try XCTUnwrap(probe.receipt)
        XCTAssertEqual(receipt.terminalReason, .cancelled)
        XCTAssertEqual(receipt.mediaCallbackCount, 1)
        XCTAssertEqual(receipt.callbackEvidenceCount, 2)
        XCTAssertEqual(writer.usage.pendingCallbackCount, 0)
        XCTAssertEqual(factory.lastWriter?.cancelCount, 1)
    }

    func testSlowInitializationUsesIndependentSlotFromThreeMediaReservations() throws {
        let binding = Task17Fixtures.binding(seed: 3_700)
        let relay = SegmentReportRelay(
            binding: binding,
            limits: FMP4WriterLimits(writerSoftSegmentCount: 2, writerHardSegmentCount: 3, writerSoftByteCount: 1_024, writerHardByteCount: 2_048),
            capacity: 8,
            objectSink: { _ in }
        )
        let initialization = try relay.reserve(kind: .initialization, logicalSequence: 0, projectedByteCount: 0)
        let media = try (0..<3).map {
            try relay.reserve(kind: .media, logicalSequence: UInt64($0), projectedByteCount: 128)
        }
        XCTAssertEqual(relay.usage.reservedSlots, 4)
        XCTAssertEqual(relay.usage.writerBacklogSegmentCount, 3)
        XCTAssertThrowsError(try relay.reserve(kind: .media, logicalSequence: 3, projectedByteCount: 1)) { error in
            XCTAssertEqual(error as? SegmentReportRelayFailure, .writerHardCapacityExceeded)
        }
        XCTAssertTrue(relay.discard(initialization))
        media.forEach { XCTAssertTrue(relay.discard($0)) }
        XCTAssertEqual(relay.usage.reservedSlots, 0)
    }

    func testClosePublicationsRollsBackOnlyUnclaimedInitializationAndMediaOwnership() throws {
        for (claimInitialization, claimMedia) in [(false, false), (true, false), (false, true), (true, true)] {
            let binding = Task17Fixtures.binding(seed: 4_420)
            let collector = Task17ObjectCollector()
            let relay = SegmentReportRelay(binding: binding, limits: .audio, capacity: 8, objectSink: collector.append)
            var capabilities: [SegmentCallbackAcceptance] = []
            for (kind, sequence, byteCount) in [
                (SealedMediaObjectKind.initialization, UInt64(0), 17), (.media, 1, 29), (.media, 2, 37),
            ] {
                let ticket = try relay.reserve(kind: kind, logicalSequence: sequence, projectedByteCount: byteCount)
                guard case let .accepted(capability) = relay.receive(SegmentCallbackDelivery(
                    binding: binding, writerIdentity: binding.writerIdentity, ticket: ticket,
                    logicalSequence: sequence, kind: kind,
                    bytes: NSData(data: Data(repeating: 0x31, count: byteCount)),
                    report: SegmentReportReference(evidence: .init(systemReport: nil, earliestPresentationTimeStamp: nil))
                )) else { return XCTFail("有效 callback 必须先登记精确所有权") }
                capabilities.append(capability)
            }
            if claimInitialization { XCTAssertTrue(relay.consumePublication(capabilities[0]) { $0() }) }
            let scheduler = Task17DeferredPublicationScheduler()
            if claimMedia { XCTAssertTrue(relay.consumePublication(capabilities[1], schedule: scheduler.schedule)) }
            XCTAssertEqual(relay.usage.sealedObjectByteCount, 83)
            XCTAssertEqual(relay.usage.initializationSealedObjectByteCount, 17)
            XCTAssertEqual(relay.usage.mediaSealedObjectByteCount, 66)
            XCTAssertEqual(relay.usage.publicationCapabilityCount, 3 - (claimInitialization ? 1 : 0) - (claimMedia ? 1 : 0))
            XCTAssertEqual(relay.usage.unpublishedLogicalSegmentCount, 2)
            XCTAssertEqual(relay.usage.reservedSlots, 0)
            XCTAssertEqual(relay.usage.writerBacklogBytes, 0)

            for _ in 0..<2 {
                relay.closePublications()
                XCTAssertEqual(relay.usage.publicationCapabilityCount, 0)
                XCTAssertEqual(relay.usage.initializationSealedObjectByteCount, claimInitialization ? 17 : 0)
                XCTAssertEqual(relay.usage.mediaSealedObjectByteCount, claimMedia ? 29 : 0)
                XCTAssertEqual(relay.usage.sealedObjectByteCount, (claimInitialization ? 17 : 0) + (claimMedia ? 29 : 0))
                XCTAssertEqual(relay.usage.unpublishedLogicalSegmentCount, claimMedia ? 1 : 0)
                XCTAssertEqual(relay.usage.reservedSlots, 0)
                XCTAssertEqual(relay.usage.writerBacklogSegmentCount, 0)
                XCTAssertEqual(relay.usage.writerBacklogBytes, 0)
                for capability in capabilities {
                    XCTAssertFalse(relay.consumePublication(capability) { $0() })
                }
            }
            // 已领取但尚未调度的对象仍归下游；close 不能重复扣除这份所有权。
            scheduler.runTwice()
            XCTAssertEqual(collector.objects.count, (claimInitialization ? 1 : 0) + (claimMedia ? 1 : 0))
            if claimMedia {
                let object = try XCTUnwrap(collector.objects.first(where: { $0.kind == .media }))
                let lease = try XCTUnwrap(object.publicationLease)
                XCTAssertTrue(relay.releaseUnpublishedLogicalSegment(lease))
                XCTAssertFalse(relay.releaseUnpublishedLogicalSegment(lease))
            }
            XCTAssertEqual(relay.usage.sealedObjectByteCount, claimInitialization ? 17 : 0)
            XCTAssertEqual(relay.usage.unpublishedLogicalSegmentCount, 0)
            // 精确回滚也必须释放该逻辑序号，不能只让可见计数归零。
            XCTAssertNoThrow(try {
                let replacement = try relay.reserveUnpublishedLogicalSegment(logicalSequence: 2)
                XCTAssertTrue(relay.releaseUnpublishedLogicalSegment(replacement))
            }())
        }
    }

    func testPublicationCapabilityRejectsWrongRelayReplayDuplicateScheduleAndTerminalLateUse() throws {
        let binding = Task17Fixtures.binding(seed: 4_300)
        let collector = Task17ObjectCollector()
        let relay = SegmentReportRelay(
            binding: binding,
            limits: .audio,
            capacity: 8,
            objectSink: collector.append
        )
        let wrongRelay = SegmentReportRelay(
            binding: binding,
            limits: .audio,
            capacity: 8,
            objectSink: collector.append
        )
        let firstTicket = try relay.reserve(kind: .media, logicalSequence: 0, projectedByteCount: 16)
        guard case let .accepted(firstCapability) = relay.receive(Task17Fixtures.delivery(
            binding: binding,
            ticket: firstTicket,
            logicalSequence: 0,
            byte: 0x31
        )) else { return XCTFail("合法 callback 必须产生待领取 publication capability") }

        let scheduler = Task17DeferredPublicationScheduler()
        XCTAssertFalse(wrongRelay.consumePublication(firstCapability, schedule: scheduler.schedule))
        XCTAssertEqual(collector.objects.count, 0)
        XCTAssertTrue(relay.consumePublication(firstCapability, schedule: scheduler.schedule))
        XCTAssertFalse(relay.consumePublication(firstCapability, schedule: scheduler.schedule))
        scheduler.runTwice()
        XCTAssertEqual(collector.objects.count, 1)

        let lateTicket = try relay.reserve(kind: .media, logicalSequence: 1, projectedByteCount: 16)
        guard case let .accepted(lateCapability) = relay.receive(Task17Fixtures.delivery(
            binding: binding,
            ticket: lateTicket,
            logicalSequence: 1,
            byte: 0x32
        )) else { return XCTFail("第二个合法 callback 必须产生 capability") }
        relay.closePublications()
        XCTAssertFalse(relay.consumePublication(lateCapability, schedule: scheduler.schedule))
        scheduler.runTwice()
        XCTAssertEqual(collector.objects.count, 1)
    }
}
