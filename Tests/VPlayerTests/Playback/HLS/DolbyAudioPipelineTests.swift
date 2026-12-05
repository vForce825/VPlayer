// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class DolbyAudioPipelineTests: XCTestCase {
    // MARK: - Source Producer

    func testInterleavedTransportClockProofsStayCurrentAfterOutputRetirement() throws {
        for codec: AudioCodec in [.ac3, .eac3] {
            let source = AudioTrackDescriptor(streamIndex: 1, codec: codec,
                timeBase: MediaRational(num: 1, den: 90_000)!, sampleRate: 48_000,
                channelLayout: .init(channelCount: 6, nativeMask: 0x60F), extradata: Data(),
                metadata: .init(role: .main, service: .independentMain, dispositions: [.default]))
            let harness = try DolbyProducerTestHarness(sourceDescriptor: source)
            defer { harness.producer.cancel() }
            let bytes: Data
            let samples: Int32
            if codec == .ac3 {
                bytes = AssemblerTestFixtures.syntheticAC3Frame(acmod: 7, lfeon: true)
                samples = 1_536
            } else {
                let fixture = try FixtureLoader.data("eac3-main-6x1block-5.1.eac3")
                let size = 2 * (((Int(fixture[2]) & 7) << 8 | Int(fixture[3])) + 1)
                bytes = Data(fixture.prefix(size))
                samples = try EAC3FrameInspector.inspect(bytes).sampleCount
            }
            let profile = try AudioCodecProfileRegistry.profile(for: source)
            for index in 0..<16 {
                let tail = HLSAudioCopyTail(try XCTUnwrap(harness.copies.compressedInput.acquire(bytes: bytes.count)))
                let pts = source.timeBase.cmTime(forFFmpegValue: Int64(index) * Int64(samples) * 90_000 / 48_000)
                let framed = FramedCompressedAudioFrame(payload: bytes, presentationTimeStamp: pts,
                    parserSampleCount: samples, parserSampleRate: 48_000, parserChannelLayout: source.channelLayout,
                    containerMarkedCorrupt: false, hlsCopyTail: tail)
                let proof = try harness.producer.makeProof(id: UInt64(index + 1), generation: .init(rawValue: 1),
                    framed: framed, inspected: profile.inspect(framed, source: source))
                if index == 0 { try harness.producer.beginOutput() }
                let admitted = try harness.producer.admitForOutput(proof)
                XCTAssertEqual(admitted.identity.proofIdentity.codecFacts, proof.codecFacts)
                XCTAssertTrue(harness.producer.coordinator.retireAdmittedProof(admitted))
                proof.forgetRetiredAdmission()
                XCTAssertTrue(harness.producer.isCurrent)
                XCTAssertNotNil(harness.producer.outputPlanBinding)
                XCTAssertEqual(harness.producer.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
            }
            try harness.producer.finishSourceInput()
            XCTAssertNoThrow(try harness.producer.requireSourceDrained(throughFrameID: 16))
        }
    }

    func testStartupFramesDoNotFillServiceRegistryBeforeOutputConsumesThem() throws {
        let harness = try DolbyProducerTestHarness()
        var proofs: [DolbyAudioFrameProof] = []
        for index in 0..<40 { proofs.append(try harness.proof(id: UInt64(index + 1), sample: Int64(index * 1_536))) }
        XCTAssertEqual(harness.producer.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
        for proof in proofs {
            let admitted = try harness.producer.admitForOutput(proof)
            XCTAssertEqual(admitted.identity.proofIdentity.codecFacts, proof.codecFacts)
            XCTAssertTrue(harness.producer.coordinator.retireAdmittedProof(admitted))
            XCTAssertThrowsError(try harness.producer.admitForOutput(proof), "Retirement cannot permit replay")
        }
        XCTAssertEqual(harness.producer.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
    }

    func testEmptyTransportExtradataUsesValidatedHeaderConfiguration() throws {
        let harness = try DolbyProducerTestHarness()
        let proof = try harness.proof(id: 1, sample: 0)
        XCTAssertTrue(harness.source.extradata.isEmpty)
        XCTAssertEqual(proof.configuration.codec, .eac3)
        XCTAssertEqual(proof.configuration.serializedBox.count, 13)
        XCTAssertEqual(proof.codecFacts.sampleCount, 1_536)
        XCTAssertEqual(proof.sourceLayout.nativeMask, 3)
        XCTAssertNotNil(harness.producer.outputPlanBinding)
    }

    func testOneBlockFramesHaveExactDurationAndDoNotInventCompleteAU() throws {
        let harness = try DolbyProducerTestHarness()
        let first = try harness.proof(id: 1, sample: 0, blocks: 1, convsync: true)
        let second = try harness.proof(id: 2, sample: 256, blocks: 1, convsync: false)
        XCTAssertEqual(first.codecFacts.eac3BlockCount, 1)
        XCTAssertEqual(first.duration, CMTime(value: 256, timescale: 48_000))
        XCTAssertEqual(second.presentationTimeStamp, CMTime(value: 256, timescale: 48_000))
        XCTAssertEqual(harness.producer.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
    }

    func testSixOneBlockMembersAggregateInOrderAndRetireEveryServiceProof() throws {
        let harness = try DolbyProducerTestHarness()
        var proofs: [DolbyAudioFrameProof] = []
        for index in 0..<6 {
            proofs.append(try harness.proof(id: UInt64(index + 1), sample: Int64(index * 256),
                blocks: 1, convsync: index == 0))
        }
        let authorization = try harness.authorization()
        let assembler = EAC3AccessUnitAssembler(coordinator: harness.producer.coordinator,
            authorization: authorization, allocator: harness.producer.allocator)
        var completed: CompressedAudioAccessUnit?
        for (index, proof) in proofs.enumerated() {
            let admitted = try harness.producer.admitForOutput(proof)
            XCTAssertTrue(try harness.producer.coordinator.registerEligibleCompressedPlan(authorization, for: admitted))
            let lease = try XCTUnwrap(harness.producer.coordinator.issueAudioServiceBranchLease(
                for: admitted, admission: authorization.admissionIdentity))
            completed = try assembler.append(inputUnit: proof.inputUnit, admittedProof: admitted, aggregationLease: lease)
            XCTAssertEqual(completed == nil, index < 5)
        }
        let unit = try XCTUnwrap(completed)
        XCTAssertEqual(unit.sampleCount, 1_536)
        XCTAssertEqual(unit.payload, proofs.reduce(into: Data()) { $0.append($1.inputUnit.bytes) })
        XCTAssertEqual(unit.presentationEnd, CMTime(value: 1_536, timescale: 48_000))
        let bundle = try XCTUnwrap(unit.eac3BundleIdentity)
        for lease in try XCTUnwrap(unit.aggregationProof).orderedAggregationLeaseIdentities.values {
            XCTAssertEqual(harness.producer.coordinator.releaseAudioServiceBranchLease(lease,
                expectedOwner: .eac3AccessUnit(bundle)), .released)
        }
        for proof in proofs {
            XCTAssertTrue(harness.producer.coordinator.retireAdmittedProof(try XCTUnwrap(proof.admittedProof)))
            proof.forgetRetiredAdmission()
            XCTAssertNil(proof.admittedProof)
            XCTAssertThrowsError(try harness.producer.admitForOutput(proof))
        }
        XCTAssertEqual(harness.producer.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
    }

    func testEOFMustBeActualDrainThroughExactFinalSourceID() throws {
        let harness = try DolbyProducerTestHarness()
        _ = try harness.proof(id: 1, sample: 0)
        _ = try harness.proof(id: 2, sample: 1_536)
        XCTAssertThrowsError(try harness.producer.requireSourceDrained(throughFrameID: 2))
        try harness.producer.finishSourceInput()
        XCTAssertNoThrow(try harness.producer.requireSourceDrained(throughFrameID: 2))
        XCTAssertThrowsError(try harness.producer.requireSourceDrained(throughFrameID: 1))
        XCTAssertThrowsError(try harness.proof(id: 3, sample: 3_072))
    }

    func testCancellationAndPoisonCannotBeSealedAsSourceEOF() throws {
        for cancel in [false, true] {
            let harness = try DolbyProducerTestHarness()
            _ = try harness.proof(id: 1, sample: 0)
            if cancel { harness.producer.cancel() } else { harness.producer.invalidateSourceInput() }
            XCTAssertThrowsError(try harness.producer.finishSourceInput())
            XCTAssertThrowsError(try harness.producer.requireSourceDrained(throughFrameID: 1))
        }
    }

    func testUnsupportedServiceDoesNotBecomeOutputAdmission() throws {
        for (streamType, bsmod, joc): (UInt8, UInt8, Bool) in [(1, 0, false), (0, 2, false), (0, 0, true)] {
            let harness = try DolbyProducerTestHarness()
            let data = EAC3AssemblerFixture.make(blockCount: 6, streamType: streamType,
                substreamID: 0, bsid: 16, bsmod: bsmod, convsync: nil, hasJOC: joc)
            XCTAssertThrowsError(try harness.proof(id: 1, sample: 0, payload: data))
            XCTAssertNil(harness.producer.outputPlanBinding)
        }
    }

    func testProofCannotBeConsumedByDifferentProducer() throws {
        let first = try DolbyProducerTestHarness()
        let second = try DolbyProducerTestHarness()
        let proof = try first.proof(id: 1, sample: 0)
        XCTAssertThrowsError(try second.producer.admitForOutput(proof))
        XCTAssertNoThrow(try first.producer.admitForOutput(proof))
    }

    func testSourceGenerationAndHeaderDriftPoisonOneProducer() throws {
        let harness = try DolbyProducerTestHarness()
        _ = try harness.proof(id: 1, sample: 0)
        XCTAssertThrowsError(try harness.proof(id: 2, sample: 1_536, generation: 2))
        XCTAssertThrowsError(try harness.producer.finishSourceInput())
    }

    // MARK: - Compressed Audio Rendition Branch

    func testForeignProducerAuthorizationCannotCreateBranchOrWriter() throws {
        let first = try DolbyProducerTestHarness()
        let second = try DolbyProducerTestHarness()
        _ = try first.proof(id: 1, sample: 0)
        let authorization = try first.authorization()
        XCTAssertThrowsError(try DolbyCompressedAudioRenditionBranch(producer: second.producer,
            authorization: authorization, boundary: SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero)),
            initialFormatAdmission: { _, _, _ in true }, writerFactory: { _, _, _ in
                XCTFail("Foreign authorization must not reach writer creation")
                throw DolbyAudioSourceFailure.invalidSourceProof
            }))
    }

    func testNoInputFinishCannotInventEOFOrCreateWriter() async throws {
        let harness = try DolbyProducerTestHarness()
        _ = try harness.proof(id: 1, sample: 0)
        let branch = try DolbyCompressedAudioRenditionBranch(producer: harness.producer,
            authorization: harness.authorization(), boundary: SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero)),
            initialFormatAdmission: { _, _, _ in true }, writerFactory: { _, _, _ in
                XCTFail("No output AU exists")
                throw DolbyAudioSourceFailure.invalidSourceProof
            })
        do { _ = try await branch.finish(); XCTFail("Expected missing source drain") }
        catch { XCTAssertEqual(error as? DolbyCompressedAudioRenditionFailure, .noWriter) }
        XCTAssertNil(branch.writer)
    }

    func testCancellationBeforeFirstWriterCannotBecomeSourceDrain() async throws {
        let harness = try DolbyProducerTestHarness()
        _ = try harness.proof(id: 1, sample: 0)
        let branch = try DolbyCompressedAudioRenditionBranch(producer: harness.producer,
            authorization: harness.authorization(), boundary: SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero)),
            initialFormatAdmission: { _, _, _ in true }, writerFactory: { _, _, _ in
                XCTFail("Cancelled branch must not create a writer")
                throw DolbyAudioSourceFailure.invalidSourceProof
            })
        await branch.cancelAndAwait()
        XCTAssertThrowsError(try harness.producer.finishSourceInput())
        XCTAssertThrowsError(try harness.producer.requireSourceDrained(throughFrameID: 1))
        XCTAssertEqual(branch.physicalWriterCount, 0)
    }

    // MARK: - Timeline Proof

    func testPublishedLongGOPMetadataPreservesSixtyPAndRejectsLargerBeforeClaim() throws {
        XCTAssertTrue(WriterDecodeCoveragePolicy.accepts(trackKind: .video,
            samplesPerSecond: 50, samplesPerAccessUnit: 1, segmentInputCount: 300))
        XCTAssertTrue(WriterDecodeCoveragePolicy.accepts(trackKind: .video,
            samplesPerSecond: 60, samplesPerAccessUnit: 1, segmentInputCount: 360))
        XCTAssertFalse(WriterDecodeCoveragePolicy.accepts(trackKind: .video,
            samplesPerSecond: 120, samplesPerAccessUnit: 1, segmentInputCount: 720))
        XCTAssertFalse(WriterDecodeCoveragePolicy.accepts(trackKind: .video,
            samplesPerSecond: 60, samplesPerAccessUnit: 1, segmentInputCount: 385))
        XCTAssertTrue(WriterDecodeCoveragePolicy.accepts(trackKind: .video,
            samplesPerSecond: 60, samplesPerAccessUnit: 1, segmentInputCount: 120))
        XCTAssertTrue(WriterDecodeCoveragePolicy.accepts(trackKind: .aac,
            samplesPerSecond: 48_000, samplesPerAccessUnit: 1_024, segmentInputCount: 282))
        XCTAssertFalse(WriterDecodeCoveragePolicy.accepts(trackKind: .aac,
            samplesPerSecond: 48_000, samplesPerAccessUnit: 1_024, segmentInputCount: 321))
    }

    func testPaidProducerMappingSurvivesDrainUntilExplicitRetirement() throws {
        let harness = try DolbyProducerTestHarness()
        let timeline = makeTimeline(harness)
        _ = try timeline.consume(.tracks(tracks(harness)))
        var frames: [HLSTimedAudioAccessUnit] = []
        for index in 0..<64 {
            frames += try timeline.consume(.packet(packet(index))).compactMap {
                if case let .audioSample(frame) = $0 { return frame }; return nil
            }
        }
        XCTAssertEqual(frames.count, 64)
        XCTAssertEqual(harness.producer.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
        let first = try XCTUnwrap(frames.first)
        XCTAssertTrue(first.validatesSourceMapping())
        XCTAssertEqual(first.timing.presentationTimeStamp, ExactMediaTime(value: 10, timescale: 1))
        XCTAssertEqual(first.source.presentationTimeStamp, CMTime(value: 900_000, timescale: 48_000))
        _ = try timeline.consume(.endOfStream)
        XCTAssertNoThrow(try harness.producer.requireSourceDrained(throughFrameID: 64))
        let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan(for: first))
        XCTAssertTrue(plan.isCurrent)
        XCTAssertEqual(plan.firstAuthorizedAccessUnitStart, first.source.presentationTimeStamp)
        XCTAssertNotNil(harness.producer.coordinator.authorizeCompressedCandidate(plan))
        timeline.retireCompressedGeneration()
        XCTAssertFalse(first.validatesSourceMapping())
        XCTAssertFalse(plan.isCurrent)
    }

    func testCopiedTimingCannotMintDolbyMappingAndFallbackKeepsFramerClock() throws {
        let harness = try DolbyProducerTestHarness()
        let timeline = makeTimeline(harness)
        _ = try timeline.consume(.tracks(tracks(harness)))
        let first = try XCTUnwrap(try timeline.consume(.packet(packet(0))).compactMap {
            if case let .audioSample(frame) = $0 { return frame }; return nil
        }.first)
        let copied = HLSTimedAudioAccessUnit(source: first.source, generation: first.generation,
            timing: first.timing, boundaryDecision: first.boundaryDecision)
        XCTAssertFalse(copied.validatesSourceMapping())
        XCTAssertNil(timeline.makeCompressedAudioCandidatePlan(for: copied))
        XCTAssertTrue(harness.producer.canAbandonBeforeOutput)
        XCTAssertEqual(harness.producer.coordinator.claimedCompressedWriterSubmissionCount, 0)
        try timeline.useCompatibleAudioBeforeSourceAppend()
        XCTAssertFalse(harness.producer.isCurrent)
        XCTAssertEqual(harness.producer.coordinator.claimedCompressedWriterSubmissionCount, 0)
        let second = try XCTUnwrap(try timeline.consume(.packet(packet(1))).compactMap {
            if case let .audioSample(frame) = $0 { return frame }; return nil
        }.first)
        XCTAssertNil(second.source.dolbyProof)
        XCTAssertFalse(first.validatesSourceMapping())
        XCTAssertEqual(second.source.id, 2)
        XCTAssertEqual(second.source.presentationTimeStamp, packet(1).presentationTimeStamp)
    }

    func testCompatibleFallbackAfterOutputBeginsRejectsWithoutRevokingCurrentMapping() throws {
        let harness = try DolbyProducerTestHarness()
        let timeline = makeTimeline(harness)
        defer { timeline.retireCompressedGeneration() }
        _ = try timeline.consume(.tracks(tracks(harness)))
        let first = try XCTUnwrap(try timeline.consume(.packet(packet(0))).compactMap {
            if case let .audioSample(frame) = $0 { return frame }; return nil
        }.first)
        try harness.producer.beginOutput()
        XCTAssertFalse(harness.producer.canAbandonBeforeOutput)
        XCTAssertThrowsError(try timeline.useCompatibleAudioBeforeSourceAppend()) {
            XCTAssertEqual($0 as? DolbyAudioSourceFailure, .sourceAlreadyConsumed)
        }
        XCTAssertTrue(harness.producer.isCurrent)
        XCTAssertTrue(first.validatesSourceMapping())
        let second = try XCTUnwrap(try timeline.consume(.packet(packet(1))).compactMap {
            if case let .audioSample(frame) = $0 { return frame }; return nil
        }.first)
        XCTAssertNotNil(second.source.dolbyProof)
        XCTAssertTrue(second.validatesSourceMapping())
        XCTAssertEqual(second.source.id, 2)
        XCTAssertEqual(second.source.presentationTimeStamp, packet(1).presentationTimeStamp)
    }

    func testRejectedFinalServiceCannotTurnAcceptedPrefixIntoNaturalEOF() throws {
        let harness = try DolbyProducerTestHarness()
        let timeline = makeTimeline(harness)
        _ = try timeline.consume(.tracks(tracks(harness)))
        _ = try timeline.consume(.packet(packet(0)))
        let rejected = EAC3AssemblerFixture.make(blockCount: 6, streamType: 0, substreamID: 0,
            bsid: 16, bsmod: 2, convsync: nil, hasJOC: false)
        XCTAssertThrowsError(try timeline.consume(.packet(packet(1, bytes: rejected))))
        XCTAssertThrowsError(try harness.producer.requireSourceDrained(throughFrameID: 1))
        XCTAssertThrowsError(try timeline.consume(.endOfStream))
    }

    private func makeTimeline(_ harness: DolbyProducerTestHarness) -> HLSTimelineCoordinator {
        let parser = ScriptedFFmpegParserFactory { handle, _, bytes, pts, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedAudioFrame(bytes: bytes, pts: pts,
                sampleRate: 48_000, channels: 2, frameSamples: 1_536, nativeMask: 3))
        }
        return HLSTimelineCoordinator(parserFactory: parser, hlsAudioCopyOwnership: harness.copies,
            sharedControlExecutor: harness.producer.sharedControlExecutor, dolbyProducer: harness.producer)
    }

    private func tracks(_ harness: DolbyProducerTestHarness) -> DemuxTrackSet {
        .init(selectedProgramID: 7, video: nil, audio: harness.source)
    }

    private func packet(_ index: Int, bytes: Data? = nil) -> DemuxPacket {
        .init(streamIndex: 1, codec: .audio(.eac3), data: bytes ?? EAC3AssemblerFixture.make(
            blockCount: 6, streamType: 0, substreamID: 0, bsid: 16, bsmod: 0, convsync: nil, hasJOC: false),
            presentationTimeStamp: CMTime(value: 900_000 + Int64(index) * 1_536, timescale: 48_000),
            decodeTimeStamp: .invalid, duration: .invalid, isKey: false, isCorrupt: false)
    }
}
