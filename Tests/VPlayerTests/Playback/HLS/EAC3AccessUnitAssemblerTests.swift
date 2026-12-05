// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class EAC3AccessUnitAssemblerTests: XCTestCase {
    func testSamePlanConsecutiveAccessUnitsAdvanceOnceAndGapOrReplayCannotAdvanceGate() throws {
        func exercise(invalidStart: CMTime, seed: UInt64) throws {
            let harness = try EAC3AssemblerHarness(ownerSeed: seed)
            let authorization = try harness.makeAuthorization()
            func assemble(at start: CMTime) throws
                -> (CompressedAudioAccessUnit, Task16EAC3Member) {
                let assembler = EAC3AccessUnitAssembler(
                    coordinator: harness.coordinator,
                    authorization: authorization,
                    allocator: PlaybackIdentityAllocator()
                )
                let member = try harness.makeMember(
                    blockCount: 6, convsync: nil,
                    presentationTimeStamp: start, authorization: authorization)
                return (try XCTUnwrap(try assembler.append(
                    inputUnit: member.unit, admittedProof: member.proof,
                    aggregationLease: member.aggregationLease)), member)
            }
            let first = try assemble(at: .zero)
            let second = try assemble(at: CMTime(value: 1_536, timescale: 48_000))
            XCTAssertEqual(first.0.presentationStart, .zero)
            XCTAssertEqual(second.0.presentationStart,
                           CMTime(value: 1_536, timescale: 48_000))
            let expectedNext = CMTime(value: 3_072, timescale: 48_000)
            XCTAssertTrue(harness.coordinator.acceptsNextCompressedPresentationStart(
                expectedNext, authorization: authorization))
            let assembler = EAC3AccessUnitAssembler(
                coordinator: harness.coordinator,
                authorization: authorization,
                allocator: PlaybackIdentityAllocator()
            )
            let member = try harness.makeMember(
                blockCount: 6,
                convsync: nil,
                presentationTimeStamp: invalidStart,
                authorization: authorization
            )
            XCTAssertThrowsError(try assembler.append(
                inputUnit: member.unit,
                admittedProof: member.proof,
                aggregationLease: member.aggregationLease
            ))
            XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 0)
            XCTAssertEqual(harness.coordinator.branchLeaseState(
                member.aggregationLease.identity), .released)
            XCTAssertTrue(harness.coordinator.retireAdmittedProof(member.proof))
            XCTAssertEqual(member.ownership.releaseCount, 1)
            for pair in [first, second] {
                let bundle = try XCTUnwrap(pair.0.eac3BundleIdentity)
                XCTAssertEqual(harness.coordinator.releaseAudioServiceBranchLease(
                    pair.1.aggregationLease.identity,
                    expectedOwner: .eac3AccessUnit(bundle)
                ), .released)
                XCTAssertTrue(harness.coordinator.retireAdmittedProof(pair.1.proof))
            }
        }
        try exercise(invalidStart: CMTime(value: 4_608, timescale: 48_000), seed: 12_800)
        try exercise(invalidStart: .zero, seed: 13_000)
    }

    func testStaleAuthorizationBeforeHoldKeepsLeaseAvailableAndCountersUnchanged() throws {
        let harness = try EAC3AssemblerHarness(ownerSeed: 1_100)
        let authorization = try harness.makeAuthorization()
        let member = try harness.makeMember(
            blockCount: 6,
            convsync: nil,
            presentationTimeStamp: .zero,
            authorization: authorization
        )
        let before = harness.coordinator.withAudioServiceCAS {
            let gate = harness.coordinator.audioServiceLeaseState.branchGates.first {
                $0.admissionIdentity == harness.admission
            }
            return (harness.coordinator.issuedBranchLeaseCount, gate?.outstandingCount)
        }

        try harness.resetAuthorizationTimeline()

        XCTAssertEqual(harness.coordinator.holdEAC3AggregationLease(
            member.aggregationLease.identity,
            partial: .init(rawValue: 1_101)
        ), .invalidTransition)
        XCTAssertEqual(harness.coordinator.branchLeaseState(member.aggregationLease.identity), .available)
        let after = harness.coordinator.withAudioServiceCAS {
            let gate = harness.coordinator.audioServiceLeaseState.branchGates.first {
                $0.admissionIdentity == harness.admission
            }
            return (harness.coordinator.issuedBranchLeaseCount, gate?.outstandingCount)
        }
        XCTAssertEqual(after.0, before.0)
        XCTAssertEqual(after.1, before.1)
        XCTAssertEqual(member.ownership.releaseCount, 0)
    }

    func testStaleAuthorizationRejectsSealedCommitAndWriterClaimWithoutLeaseMutation() throws {
        let commitHarness = try EAC3AssemblerHarness(ownerSeed: 1_200)
        let authorization = try commitHarness.makeAuthorization()
        let first = try commitHarness.makeMember(
            blockCount: 3,
            convsync: true,
            presentationTimeStamp: .zero,
            authorization: authorization
        )
        let second = try commitHarness.makeMember(
            blockCount: 3,
            convsync: false,
            presentationTimeStamp: CMTime(value: 768, timescale: 48_000),
            authorization: authorization
        )
        let partial = PartialAudioAggregationIdentity(rawValue: 1_201)
        XCTAssertEqual(commitHarness.coordinator.holdEAC3AggregationLease(
            first.aggregationLease.identity,
            partial: partial
        ), .held)
        XCTAssertEqual(commitHarness.coordinator.holdEAC3AggregationLease(
            second.aggregationLease.identity,
            partial: partial
        ), .held)
        let request = try commitHarness.sealedCommitRequest(
            authorization: authorization,
            partial: partial,
            members: [first, second]
        )
        try commitHarness.resetAuthorizationTimeline()

        XCTAssertEqual(commitHarness.coordinator.commitSealedEAC3AccessUnit(request), .identityMismatch)
        XCTAssertEqual(commitHarness.coordinator.branchLeaseState(first.aggregationLease.identity), .held(partial))
        XCTAssertEqual(commitHarness.coordinator.branchLeaseState(second.aggregationLease.identity), .held(partial))

        let writerHarness = try EAC3AssemblerHarness(ownerSeed: 1_250)
        let writerAuthorization = try writerHarness.makeAuthorization()
        let assembler = EAC3AccessUnitAssembler(
            coordinator: writerHarness.coordinator,
            authorization: writerAuthorization,
            allocator: PlaybackIdentityAllocator()
        )
        let writerMember = try writerHarness.makeMember(
            blockCount: 6,
            convsync: nil,
            presentationTimeStamp: .zero,
            authorization: writerAuthorization
        )
        let output = try XCTUnwrap(try assembler.append(
            inputUnit: writerMember.unit,
            admittedProof: writerMember.proof,
            aggregationLease: writerMember.aggregationLease
        ))
        try writerHarness.resetAuthorizationTimeline()

        XCTAssertFalse(writerHarness.coordinator.claimCompressedAudioWriterSubmission(
            output.writerSubmission,
            expectedIdentity: CompressedAudioWriterExpectedIdentity(
                codec: .eac3,
                admissionIdentity: writerHarness.admission,
                formatConfiguration: output.formatConfiguration
            )
        ))
        XCTAssertEqual(writerHarness.coordinator.claimedCompressedWriterSubmissionCount, 0)
        XCTAssertEqual(
            writerHarness.coordinator.branchLeaseState(writerMember.aggregationLease.identity),
            .transferred(.eac3AccessUnit(try XCTUnwrap(output.eac3BundleIdentity)))
        )
    }

    func testSealedCommitRejectsSubsetReverseAndWrongOutputBeforeAtomicTransfer() throws {
        let harness = try EAC3AssemblerHarness(ownerSeed: 500)
        let authorization = try harness.makeAuthorization()
        let first = try harness.makeMember(
            blockCount: 3,
            convsync: true,
            presentationTimeStamp: .zero,
            authorization: authorization
        )
        let second = try harness.makeMember(
            blockCount: 3,
            convsync: false,
            presentationTimeStamp: CMTime(value: 768, timescale: 48_000),
            authorization: authorization
        )
        let partial = PartialAudioAggregationIdentity(rawValue: 550)
        XCTAssertEqual(harness.coordinator.holdEAC3AggregationLease(
            first.aggregationLease.identity,
            partial: partial
        ), .held)
        XCTAssertEqual(harness.coordinator.holdEAC3AggregationLease(
            second.aggregationLease.identity,
            partial: partial
        ), .held)
        let exact = try harness.sealedCommitRequest(
            authorization: authorization,
            partial: partial,
            members: [first, second]
        )

        XCTAssertEqual(harness.coordinator.commitSealedEAC3AccessUnit(
            try harness.sealedCommitRequest(
                authorization: authorization,
                partial: partial,
                members: [first]
            )
        ), .identityMismatch)
        XCTAssertEqual(harness.coordinator.commitSealedEAC3AccessUnit(
            try harness.sealedCommitRequest(
                authorization: authorization,
                partial: partial,
                members: [second, first]
            )
        ), .identityMismatch)
        XCTAssertEqual(harness.coordinator.commitSealedEAC3AccessUnit(
            exact.replacingOutput(
                backing: EAC3AccessUnitBacking(identity: .init(rawValue: 551), bytes: Data(repeating: 0, count: 32)),
                range: AudioServiceByteRange(offset: 0, length: 31)!,
                digest: .zero
            )
        ), .identityMismatch)
        XCTAssertEqual(harness.coordinator.branchLeaseState(first.aggregationLease.identity), .held(partial))
        XCTAssertEqual(harness.coordinator.branchLeaseState(second.aggregationLease.identity), .held(partial))

        XCTAssertEqual(harness.coordinator.commitSealedEAC3AccessUnit(exact), .transferred)
        XCTAssertEqual(
            harness.coordinator.branchLeaseState(first.aggregationLease.identity),
            .transferred(.eac3AccessUnit(exact.bundleIdentity))
        )
        XCTAssertEqual(
            harness.coordinator.branchLeaseState(second.aggregationLease.identity),
            .transferred(.eac3AccessUnit(exact.bundleIdentity))
        )
    }

    func testTrustedEAC3ParserDomainRateLimitAcceptsBelowAndExactRejectsAboveAndChecksOverflow() throws {
        let harness = try EAC3AssemblerHarness(ownerSeed: 1_300)
        let authorization = try harness.makeAuthorization()
        let assembler = EAC3AccessUnitAssembler(
            coordinator: harness.coordinator,
            authorization: authorization,
            allocator: PlaybackIdentityAllocator()
        )
        let member = try harness.makeMember(
            blockCount: 6,
            convsync: nil,
            presentationTimeStamp: .zero,
            byteCount: 32,
            authorization: authorization
        )
        let output = try XCTUnwrap(try assembler.append(
            inputUnit: member.unit,
            admittedProof: member.proof,
            aggregationLease: member.aggregationLease
        ))
        guard case let .eac3(configuration) = output.formatConfiguration else {
            return XCTFail("应生成 E-AC-3 配置")
        }
        XCTAssertEqual(output.aggregationProof?.actualDataRateKbps, 8)
        XCTAssertEqual(configuration.maximumDataRateKbps, 6_144,
                       "dec3 data_rate 必须来自可信 parser 支持域，而非调用方标量或首 AU 猜测")
        XCTAssertNoThrow(try EAC3AccessUnitAssembler.validateActualDataRateKbps(6_143))
        XCTAssertNoThrow(try EAC3AccessUnitAssembler.validateActualDataRateKbps(6_144))
        XCTAssertThrowsError(try EAC3AccessUnitAssembler.validateActualDataRateKbps(6_145))
        XCTAssertThrowsError(try EAC3AccessUnitAssembler.checkedDataRateKbps(
            byteCount: Int.max,
            sampleRate: 48_000
        ))
    }

    func testEveryLegalGroupingProducesOneOrdered1536SampleAccessUnit() throws {
        let groupings = [[1, 1, 1, 1, 1, 1], [2, 2, 2], [3, 3], [6]]

        for (groupIndex, grouping) in groupings.enumerated() {
            let expectedActualDataRateKbps = UInt16(grouping.count * 4)
            let harness = try EAC3AssemblerHarness(ownerSeed: UInt64(1_000 + groupIndex * 100))
            let authorization = try harness.makeAuthorization()
            let assembler = EAC3AccessUnitAssembler(
                coordinator: harness.coordinator,
                authorization: authorization,
                allocator: PlaybackIdentityAllocator()
            )
            var members: [Task16EAC3Member] = []
            var output: CompressedAudioAccessUnit?
            var pts = CMTime.zero

            for (index, blockCount) in grouping.enumerated() {
                let member = try harness.makeMember(
                    blockCount: blockCount,
                    convsync: blockCount < 6 ? index == 0 : nil,
                    presentationTimeStamp: pts
                )
                members.append(member)
                output = try assembler.append(
                    inputUnit: member.unit,
                    admittedProof: member.proof,
                    aggregationLease: member.aggregationLease
                )
                pts = CMTimeAdd(pts, CMTime(value: Int64(blockCount * 256), timescale: 48_000))
            }

            let accessUnit = try XCTUnwrap(output, "grouping=\(grouping)")
            XCTAssertEqual(assembler.producedAccessUnitCount, 1)
            XCTAssertEqual(accessUnit.kind, .eac3Aggregated)
            XCTAssertEqual(accessUnit.codec, .eac3)
            XCTAssertEqual(accessUnit.sampleRate, 48_000)
            XCTAssertEqual(accessUnit.channelCount, 2)
            XCTAssertEqual(accessUnit.sampleCount, 1_536)
            XCTAssertEqual(accessUnit.framesPerPacket, 1_536)
            XCTAssertEqual(accessUnit.presentationStart, .zero)
            XCTAssertEqual(accessUnit.presentationEnd, CMTime(value: 1_536, timescale: 48_000))
            XCTAssertEqual(accessUnit.payload, members.reduce(into: Data()) { $0.append($1.unit.bytes) })
            XCTAssertEqual(accessUnit.payloadRange, AudioServiceByteRange(
                offset: 0,
                length: members.reduce(0) { $0 + $1.unit.byteRange.length }
            ))
            XCTAssertEqual(accessUnit.payloadDigest, accessUnit.payload.withUnsafeBytes(
                AudioServiceEvidenceDigest.init(bytes:)
            ))
            XCTAssertEqual(accessUnit.admissionIdentity, harness.admission)
            XCTAssertEqual(
                accessUnit.aggregationProof?.orderedSyncframeProofIdentities.values,
                members.map { $0.proof.identity }
            )
            XCTAssertEqual(
                accessUnit.aggregationProof?.orderedAggregationLeaseIdentities.values,
                members.map { $0.aggregationLease.identity }
            )
            XCTAssertEqual(accessUnit.aggregationProof?.blockCount, 6)
            XCTAssertEqual(accessUnit.aggregationProof?.sampleCount, 1_536)
            XCTAssertEqual(accessUnit.aggregationProof?.actualDataRateKbps, expectedActualDataRateKbps)
            XCTAssertFalse(accessUnit.formatConfiguration.declaresDolbyAtmos)
            for member in members {
                XCTAssertEqual(
                    harness.coordinator.branchLeaseState(member.aggregationLease.identity),
                    .transferred(.eac3AccessUnit(try XCTUnwrap(accessUnit.eac3BundleIdentity)))
                )
            }

            XCTAssertTrue(harness.coordinator.claimCompressedAudioWriterSubmission(
                accessUnit.writerSubmission,
                expectedIdentity: CompressedAudioWriterExpectedIdentity(
                    codec: .eac3,
                    admissionIdentity: harness.admission,
                    formatConfiguration: accessUnit.formatConfiguration
                )
            ))
            XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), grouping.count)
            XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), 0)
            for member in members {
                XCTAssertEqual(harness.coordinator.branchLeaseState(member.aggregationLease.identity), .released)
            }
        }
    }

    func testEAC3WriterExpectedIdentityRejectsEveryOwnerAdmissionAndBundleFieldMutation() throws {
        for ownerKind in [Task16EAC3OwnerKind.audioVideo, .audioOnly] {
            let harness = try EAC3AssemblerHarness(
                ownerSeed: ownerKind == .audioVideo ? 2_500 : 2_600,
                ownerKind: ownerKind
            )
            let assembler = EAC3AccessUnitAssembler(
                coordinator: harness.coordinator,
                authorization: try harness.makeAuthorization(),
                allocator: PlaybackIdentityAllocator()
            )
            let member = try harness.makeMember(blockCount: 6, convsync: nil, presentationTimeStamp: .zero)
            let accessUnit = try XCTUnwrap(try assembler.append(
                inputUnit: member.unit,
                admittedProof: member.proof,
                aggregationLease: member.aggregationLease
            ))
            let expected = CompressedAudioWriterExpectedIdentity(
                codec: .eac3,
                admissionIdentity: harness.admission,
                formatConfiguration: accessUnit.formatConfiguration
            )
            XCTAssertTrue(expected.accepts(accessUnit.writerSubmission))

            for (index, admission) in harness.mutatedAdmissions().enumerated() {
                let nextWriter = CompressedAudioWriterExpectedIdentity(
                    codec: .eac3,
                    admissionIdentity: admission,
                    formatConfiguration: accessUnit.formatConfiguration
                )
                XCTAssertFalse(nextWriter.accepts(accessUnit.writerSubmission), "mutation=\(index)")
            }

            let bundle = try XCTUnwrap(accessUnit.eac3BundleIdentity)
            let wrongRange = AudioServiceByteRange(
                offset: bundle.outputByteRange.offset,
                length: bundle.outputByteRange.length - 1
            )!
            let bundleMutations = [
                EAC3AccessUnitBundleIdentity(
                    accessUnitIdentity: .init(rawValue: bundle.accessUnitIdentity.rawValue + 1),
                    audioBranchAdmissionIdentity: bundle.audioBranchAdmissionIdentity,
                    outputBackingIdentity: bundle.outputBackingIdentity,
                    outputBackingOwnerIdentity: bundle.outputBackingOwnerIdentity,
                    outputByteRange: bundle.outputByteRange,
                    outputDigest: bundle.outputDigest,
                    bundleNonce: bundle.bundleNonce
                ),
                EAC3AccessUnitBundleIdentity(
                    accessUnitIdentity: bundle.accessUnitIdentity,
                    audioBranchAdmissionIdentity: harness.mutatedAdmissions()[0],
                    outputBackingIdentity: bundle.outputBackingIdentity,
                    outputBackingOwnerIdentity: bundle.outputBackingOwnerIdentity,
                    outputByteRange: bundle.outputByteRange,
                    outputDigest: bundle.outputDigest,
                    bundleNonce: bundle.bundleNonce
                ),
                EAC3AccessUnitBundleIdentity(
                    accessUnitIdentity: bundle.accessUnitIdentity,
                    audioBranchAdmissionIdentity: bundle.audioBranchAdmissionIdentity,
                    outputBackingIdentity: .init(rawValue: bundle.outputBackingIdentity.rawValue + 1),
                    outputBackingOwnerIdentity: bundle.outputBackingOwnerIdentity,
                    outputByteRange: bundle.outputByteRange,
                    outputDigest: bundle.outputDigest,
                    bundleNonce: bundle.bundleNonce
                ),
                EAC3AccessUnitBundleIdentity(
                    accessUnitIdentity: bundle.accessUnitIdentity,
                    audioBranchAdmissionIdentity: bundle.audioBranchAdmissionIdentity,
                    outputBackingIdentity: bundle.outputBackingIdentity,
                    outputBackingOwnerIdentity: EAC3OutputBackingOwnerIdentity(),
                    outputByteRange: bundle.outputByteRange,
                    outputDigest: bundle.outputDigest,
                    bundleNonce: bundle.bundleNonce
                ),
                EAC3AccessUnitBundleIdentity(
                    accessUnitIdentity: bundle.accessUnitIdentity,
                    audioBranchAdmissionIdentity: bundle.audioBranchAdmissionIdentity,
                    outputBackingIdentity: bundle.outputBackingIdentity,
                    outputBackingOwnerIdentity: bundle.outputBackingOwnerIdentity,
                    outputByteRange: wrongRange,
                    outputDigest: bundle.outputDigest,
                    bundleNonce: bundle.bundleNonce
                ),
                EAC3AccessUnitBundleIdentity(
                    accessUnitIdentity: bundle.accessUnitIdentity,
                    audioBranchAdmissionIdentity: bundle.audioBranchAdmissionIdentity,
                    outputBackingIdentity: bundle.outputBackingIdentity,
                    outputBackingOwnerIdentity: bundle.outputBackingOwnerIdentity,
                    outputByteRange: bundle.outputByteRange,
                    outputDigest: .zero,
                    bundleNonce: bundle.bundleNonce
                ),
                EAC3AccessUnitBundleIdentity(
                    accessUnitIdentity: bundle.accessUnitIdentity,
                    audioBranchAdmissionIdentity: bundle.audioBranchAdmissionIdentity,
                    outputBackingIdentity: bundle.outputBackingIdentity,
                    outputBackingOwnerIdentity: bundle.outputBackingOwnerIdentity,
                    outputByteRange: bundle.outputByteRange,
                    outputDigest: bundle.outputDigest,
                    bundleNonce: .init(rawValue: bundle.bundleNonce.rawValue + 1)
                ),
            ]
            for (index, mutation) in bundleMutations.enumerated() {
                let submission = CompressedAudioWriterSubmission(
                    accessUnit: accessUnit,
                    bundleIdentity: .eac3(mutation),
                    admissionIdentity: accessUnit.admissionIdentity,
                    payloadIdentity: accessUnit.payloadIdentity,
                    payloadRange: accessUnit.payloadRange,
                    payloadDigest: accessUnit.payloadDigest,
                    formatConfiguration: accessUnit.formatConfiguration
                )
                XCTAssertFalse(expected.accepts(submission), "bundle mutation=\(index)")
            }

            let directBundle = CompressedAccessUnitBundleIdentity(
                inputUnitIdentity: member.unit.identity,
                audioBranchAdmissionIdentity: harness.directAdmission,
                backingIdentity: member.unit.backing.identity,
                backingOwnerIdentity: member.unit.backing.ownerIdentity,
                byteRange: member.unit.byteRange,
                digest: member.proof.identity.proofIdentity.evidenceDigest,
                bundleNonce: bundle.bundleNonce
            )
            XCTAssertFalse(expected.accepts(CompressedAudioWriterSubmission(
                accessUnit: accessUnit,
                bundleIdentity: .direct(directBundle),
                admissionIdentity: accessUnit.admissionIdentity,
                payloadIdentity: accessUnit.payloadIdentity,
                payloadRange: accessUnit.payloadRange,
                payloadDigest: accessUnit.payloadDigest,
                formatConfiguration: accessUnit.formatConfiguration
            )))
        }
    }

    func testOneThroughFiveHeldMembersAreAllReleasedByEveryPartialTerminal() throws {
        let cases: [(Int, EAC3AggregationTerminationReason)] = [
            (1, .structuralFailure),
            (2, .cancelled),
            (3, .endOfStream),
            (4, .discontinuity),
            (5, .ownerRetired),
        ]

        for (memberCount, reason) in cases {
            let harness = try EAC3AssemblerHarness(ownerSeed: UInt64(3_000 + memberCount * 100))
            let assembler = EAC3AccessUnitAssembler(
                coordinator: harness.coordinator,
                authorization: try harness.makeAuthorization(),
                allocator: PlaybackIdentityAllocator()
            )
            var members: [Task16EAC3Member] = []
            var pts = CMTime.zero
            for index in 0..<memberCount {
                let member = try harness.makeMember(
                    blockCount: 1,
                    convsync: index == 0,
                    presentationTimeStamp: pts,
                    issueDecoderSibling: true
                )
                XCTAssertNil(try assembler.append(
                    inputUnit: member.unit,
                    admittedProof: member.proof,
                    aggregationLease: member.aggregationLease
                ))
                members.append(member)
                pts = CMTimeAdd(pts, CMTime(value: 256, timescale: 48_000))
            }

            assembler.terminate(reason)

            XCTAssertEqual(assembler.heldLeaseCount, 0, "memberCount=\(memberCount)")
            XCTAssertEqual(assembler.retainedInputByteCount, 0, "memberCount=\(memberCount)")
            XCTAssertEqual(assembler.failure, .terminated(reason), "memberCount=\(memberCount)")
            for member in members {
                XCTAssertEqual(
                    harness.coordinator.branchLeaseState(member.aggregationLease.identity),
                    .released,
                    "memberCount=\(memberCount)"
                )
                let sibling = try XCTUnwrap(member.decoderLease)
                XCTAssertEqual(harness.coordinator.branchLeaseState(sibling.identity), .available)
                XCTAssertEqual(
                    harness.coordinator.transferDecoderLease(
                        sibling.identity,
                        to: .init(rawValue: UInt64(5_000 + memberCount))
                    ),
                    .transferred
                )
            }
        }
    }

    func testStructuralRejectionsAreCandidateLocalAndReleaseEveryCollectedLease() throws {
        enum Mutation: Equatable {
            case wrongStart, unexpectedStart, nonzeroSubstream, tooManyBlocks
            case nonContinuousPTS, duplicateLease, mismatchedProofAndUnit, invariantDrift
        }
        let mutations: [Mutation] = [
            .wrongStart, .unexpectedStart, .nonzeroSubstream, .tooManyBlocks,
            .nonContinuousPTS, .duplicateLease, .mismatchedProofAndUnit, .invariantDrift,
        ]

        for (index, mutation) in mutations.enumerated() {
            let harness = try EAC3AssemblerHarness(ownerSeed: UInt64(6_000 + index * 100))
            let assembler = EAC3AccessUnitAssembler(
                coordinator: harness.coordinator,
                authorization: try harness.makeAuthorization(),
                allocator: PlaybackIdentityAllocator()
            )
            let first = try harness.makeMember(
                blockCount: mutation == .tooManyBlocks ? 3 : 1,
                convsync: mutation == .wrongStart ? false : true,
                presentationTimeStamp: .zero,
                issueDecoderSibling: true
            )

            if mutation == .wrongStart || mutation == .nonzeroSubstream {
                let rejected = mutation == .nonzeroSubstream
                    ? try harness.makeMember(
                        blockCount: 1,
                        convsync: true,
                        presentationTimeStamp: .zero,
                        substreamID: 1,
                        issueDecoderSibling: true
                    )
                    : first
                XCTAssertThrowsError(try assembler.append(
                    inputUnit: rejected.unit,
                    admittedProof: rejected.proof,
                    aggregationLease: rejected.aggregationLease
                ))
                XCTAssertEqual(harness.coordinator.branchLeaseState(rejected.aggregationLease.identity), .released)
                XCTAssertEqual(harness.coordinator.branchLeaseState(try XCTUnwrap(rejected.decoderLease).identity), .available)
                continue
            }

            XCTAssertNil(try assembler.append(
                inputUnit: first.unit,
                admittedProof: first.proof,
                aggregationLease: first.aggregationLease
            ))
            let second: Task16EAC3Member
            switch mutation {
            case .unexpectedStart:
                second = try harness.makeMember(
                    blockCount: 1,
                    convsync: true,
                    presentationTimeStamp: CMTime(value: 256, timescale: 48_000),
                    issueDecoderSibling: true
                )
            case .tooManyBlocks:
                second = try harness.makeMember(
                    blockCount: 6,
                    convsync: nil,
                    presentationTimeStamp: CMTime(value: 768, timescale: 48_000),
                    issueDecoderSibling: true
                )
            case .nonContinuousPTS:
                second = try harness.makeMember(
                    blockCount: 1,
                    convsync: false,
                    presentationTimeStamp: CMTime(value: 257, timescale: 48_000),
                    issueDecoderSibling: true
                )
            case .duplicateLease:
                second = first
            case .mismatchedProofAndUnit:
                second = try harness.makeMember(
                    blockCount: 1,
                    convsync: false,
                    presentationTimeStamp: CMTime(value: 256, timescale: 48_000),
                    issueDecoderSibling: true
                )
            case .invariantDrift:
                second = try harness.makeMember(
                    blockCount: 1,
                    convsync: false,
                    presentationTimeStamp: CMTime(value: 256, timescale: 48_000),
                    bsid: 15,
                    issueDecoderSibling: true
                )
            case .wrongStart, .nonzeroSubstream:
                fatalError("已在前面处理")
            }

            XCTAssertThrowsError(try assembler.append(
                inputUnit: mutation == .mismatchedProofAndUnit ? first.unit : second.unit,
                admittedProof: second.proof,
                aggregationLease: second.aggregationLease
            ), "mutation=\(mutation)")
            XCTAssertEqual(assembler.heldLeaseCount, 0, "mutation=\(mutation)")
            XCTAssertEqual(assembler.retainedInputByteCount, 0, "mutation=\(mutation)")
            XCTAssertEqual(harness.coordinator.branchLeaseState(first.aggregationLease.identity), .released)
            if second.aggregationLease.identity != first.aggregationLease.identity {
                XCTAssertEqual(harness.coordinator.branchLeaseState(second.aggregationLease.identity), .released)
            }
            XCTAssertEqual(harness.coordinator.branchLeaseState(try XCTUnwrap(first.decoderLease).identity), .available)
        }
    }

    func testUnsupportedServiceSemanticsNeverReachAggregationLayer() throws {
        let cases: [(UInt8, UInt8, Bool)] = [
            (0, 1, false), // associated
            (0, 2, false), // DVS
            (1, 0, false), // dependent
            (2, 0, false), // converted
            (0, 0, true),  // JOC
        ]

        for (index, entry) in cases.enumerated() {
            let bytes = EAC3AssemblerFixture.make(
                blockCount: 6,
                streamType: entry.0,
                substreamID: 0,
                bsid: 16,
                bsmod: entry.1,
                convsync: nil,
                hasJOC: entry.2
            )
            let harness = try EAC3AssemblerHarness(
                ownerSeed: UInt64(8_000 + index * 100),
                receiptFrame: bytes
            )
            let assembler = EAC3AccessUnitAssembler(
                coordinator: harness.coordinator,
                authorization: try harness.makeAuthorization(),
                allocator: PlaybackIdentityAllocator()
            )

            XCTAssertThrowsError(try harness.makeMember(from: bytes, blockCount: 6, presentationTimeStamp: .zero))
            XCTAssertEqual(assembler.appendCallCount, 0)
            XCTAssertEqual(assembler.producedAccessUnitCount, 0)
            XCTAssertEqual(harness.coordinator.issuedBranchLeaseCount, 0)
            XCTAssertEqual(harness.coordinator.failure, .unsupportedAudioServiceSemantic)
        }
    }

    func testAuthorizedEAC3BatchRejectsLegacyTransferBeforeAnyMemberMutation() throws {
        let harness = try EAC3AssemblerHarness(ownerSeed: 9_000)
        let first = try harness.makeMember(
            blockCount: 3,
            convsync: true,
            presentationTimeStamp: .zero
        )
        let second = try harness.makeMember(
            blockCount: 3,
            convsync: false,
            presentationTimeStamp: CMTime(value: 768, timescale: 48_000)
        )
        let partial = PartialAudioAggregationIdentity(rawValue: 9_100)
        XCTAssertEqual(harness.coordinator.holdEAC3AggregationLease(first.aggregationLease.identity, partial: partial), .held)
        XCTAssertEqual(harness.coordinator.holdEAC3AggregationLease(second.aggregationLease.identity, partial: partial), .held)
        let payload = first.unit.bytes + second.unit.bytes
        let backing = EAC3AccessUnitBacking(identity: .init(rawValue: 9_101), bytes: payload)
        let bundle = EAC3AccessUnitBundleIdentity(
            accessUnitIdentity: .init(rawValue: 9_102),
            audioBranchAdmissionIdentity: harness.admission,
            outputBackingIdentity: backing.identity,
            outputBackingOwnerIdentity: backing.ownerIdentity,
            outputByteRange: AudioServiceByteRange(offset: 0, length: payload.count)!,
            outputDigest: payload.withUnsafeBytes(AudioServiceEvidenceDigest.init(bytes:)),
            bundleNonce: .init(rawValue: 9_103)
        )

        XCTAssertEqual(
            harness.coordinator.transferEAC3AggregationLeases(
                [first.aggregationLease.identity, first.aggregationLease.identity],
                partial: partial,
                to: bundle
            ),
            .identityMismatch
        )
        XCTAssertEqual(harness.coordinator.branchLeaseState(first.aggregationLease.identity), .held(partial))
        XCTAssertEqual(harness.coordinator.branchLeaseState(second.aggregationLease.identity), .held(partial))
        XCTAssertEqual(
            harness.coordinator.transferEAC3AggregationLeases(
                [first.aggregationLease.identity, second.aggregationLease.identity],
                partial: .init(rawValue: 9_104),
                to: bundle
            ),
            .invalidTransition
        )
        XCTAssertEqual(harness.coordinator.branchLeaseState(first.aggregationLease.identity), .held(partial))
        XCTAssertEqual(harness.coordinator.branchLeaseState(second.aggregationLease.identity), .held(partial))

        XCTAssertEqual(
            harness.coordinator.transferEAC3AggregationLeases(
                [first.aggregationLease.identity, second.aggregationLease.identity],
                partial: partial,
                to: bundle
            ),
            .invalidTransition
        )
        XCTAssertEqual(harness.coordinator.branchLeaseState(first.aggregationLease.identity), .held(partial))
        XCTAssertEqual(harness.coordinator.branchLeaseState(second.aggregationLease.identity), .held(partial))
        let wrongBacking = EAC3AccessUnitBundleIdentity(
            accessUnitIdentity: bundle.accessUnitIdentity,
            audioBranchAdmissionIdentity: bundle.audioBranchAdmissionIdentity,
            outputBackingIdentity: .init(rawValue: bundle.outputBackingIdentity.rawValue + 1),
            outputBackingOwnerIdentity: EAC3OutputBackingOwnerIdentity(),
            outputByteRange: bundle.outputByteRange,
            outputDigest: .zero,
            bundleNonce: bundle.bundleNonce
        )
        XCTAssertEqual(
            harness.coordinator.transferEAC3AggregationLeases(
                [first.aggregationLease.identity, second.aggregationLease.identity],
                partial: partial,
                to: wrongBacking
            ),
            .invalidTransition
        )
    }

    func testAuthorizedEAC3SingleLeaseRejectsLegacyTransferBeforeHeldStateMutation() throws {
        let harness = try EAC3AssemblerHarness(ownerSeed: 9_300)
        let member = try harness.makeMember(
            blockCount: 6,
            convsync: nil,
            presentationTimeStamp: .zero
        )
        let partial = PartialAudioAggregationIdentity(rawValue: 9_301)
        XCTAssertEqual(harness.coordinator.holdEAC3AggregationLease(
            member.aggregationLease.identity,
            partial: partial
        ), .held)
        let bundle = harness.bundleIdentity(for: member.unit.bytes)

        XCTAssertEqual(harness.coordinator.transferEAC3AggregationLease(
            member.aggregationLease.identity,
            to: bundle
        ), .invalidTransition)
        XCTAssertEqual(harness.coordinator.branchLeaseState(member.aggregationLease.identity), .held(partial))
    }

    func testCloseHoldRetireAndBatchTransferLinearizationNeverRevivesTerminalLease() throws {
        let closeFirst = try EAC3AssemblerHarness(ownerSeed: 10_000)
        let closeFirstMember = try closeFirst.makeMember(blockCount: 6, convsync: nil, presentationTimeStamp: .zero)
        let closeFence = try XCTUnwrap(closeFirst.coordinator.closeCompressedGate(closeFirst.admission))
        XCTAssertEqual(closeFirst.coordinator.branchLeaseState(closeFirstMember.aggregationLease.identity), .released)
        XCTAssertEqual(
            closeFirst.coordinator.holdEAC3AggregationLease(
                closeFirstMember.aggregationLease.identity,
                partial: .init(rawValue: 10_050)
            ),
            .alreadyDisposed
        )
        XCTAssertTrue(closeFirst.coordinator.isDrained(closeFence))

        let holdFirst = try EAC3AssemblerHarness(ownerSeed: 10_100)
        let heldMember = try holdFirst.makeMember(blockCount: 6, convsync: nil, presentationTimeStamp: .zero)
        let partial = PartialAudioAggregationIdentity(rawValue: 10_150)
        XCTAssertEqual(holdFirst.coordinator.holdEAC3AggregationLease(heldMember.aggregationLease.identity, partial: partial), .held)
        XCTAssertTrue(holdFirst.coordinator.retireAdmittedProof(heldMember.proof))
        // Task 14 会在最后一张 lease 释放后回收 proof；nil 表示 terminal 记录已离开 registry。
        XCTAssertNil(holdFirst.coordinator.branchLeaseState(heldMember.aggregationLease.identity))
        XCTAssertEqual(
            holdFirst.coordinator.transferEAC3AggregationLeases(
                [heldMember.aggregationLease.identity],
                partial: partial,
                to: holdFirst.bundleIdentity(for: heldMember.unit.bytes)
            ),
            .identityMismatch
        )

        let transferFirst = try EAC3AssemblerHarness(ownerSeed: 10_200)
        let transferredMember = try transferFirst.makeMember(
            blockCount: 6,
            convsync: nil,
            presentationTimeStamp: .zero,
            bindAuthorization: false
        )
        let transferPartial = PartialAudioAggregationIdentity(rawValue: 10_250)
        XCTAssertEqual(
            transferFirst.coordinator.holdEAC3AggregationLease(
                transferredMember.aggregationLease.identity,
                partial: transferPartial
            ),
            .held
        )
        let bundle = transferFirst.bundleIdentity(for: transferredMember.unit.bytes)
        XCTAssertEqual(
            transferFirst.coordinator.transferEAC3AggregationLeases(
                [transferredMember.aggregationLease.identity],
                partial: transferPartial,
                to: bundle
            ),
            .transferred
        )
        let transferFence = try XCTUnwrap(transferFirst.coordinator.closeCompressedGate(transferFirst.admission))
        XCTAssertFalse(transferFirst.coordinator.isDrained(transferFence))
        XCTAssertEqual(
            transferFirst.coordinator.releaseAudioServiceBranchLease(
                transferredMember.aggregationLease.identity,
                expectedOwner: .eac3AccessUnit(bundle)
            ),
            .released
        )
        XCTAssertTrue(transferFirst.coordinator.isDrained(transferFence))
    }

    func testConvsyncVariableFrameSizesDataRateBoundaryAndConfigurationEvidence() throws {
        let harness = try EAC3AssemblerHarness(ownerSeed: 11_000)
        let assembler = EAC3AccessUnitAssembler(
            coordinator: harness.coordinator,
            authorization: try harness.makeAuthorization(),
            allocator: PlaybackIdentityAllocator()
        )
        let first = try harness.makeMember(
            blockCount: 3,
            convsync: true,
            presentationTimeStamp: .zero,
            byteCount: 16
        )
        let second = try harness.makeMember(
            blockCount: 3,
            convsync: false,
            presentationTimeStamp: CMTime(value: 768, timescale: 48_000),
            byteCount: 16
        )
        XCTAssertNil(try assembler.append(
            inputUnit: first.unit,
            admittedProof: first.proof,
            aggregationLease: first.aggregationLease
        ))
        let output = try XCTUnwrap(try assembler.append(
            inputUnit: second.unit,
            admittedProof: second.proof,
            aggregationLease: second.aggregationLease
        ))

        XCTAssertEqual(output.aggregationProof?.actualDataRateKbps, 8)
        XCTAssertEqual(output.formatConfiguration.serializedBox, Data([
            0x00, 0x00, 0x00, 0x0D, 0x64, 0x65, 0x63, 0x33,
            0xC0, 0x00, 0x20, 0x04, 0x00,
        ]))
        XCTAssertNoThrow(try output.formatConfiguration.validateFinalBoxes([
            output.formatConfiguration.serializedBox,
        ]))

    }

    func testCapacityIsSixAndIdenticalInputsHaveStablePayloadConfigurationAndDigest() throws {
        XCTAssertEqual(FixedEAC3MemberVector<AudioServiceBranchLeaseIdentity>.capacity, 6)
        XCTAssertThrowsError(try FixedEAC3MemberVector(Array(repeating: EAC3IdentityFixtures.lease, count: 7)))

        var stable: [(Data, Data, AudioServiceEvidenceDigest)] = []
        for offset in 0..<2 {
            let harness = try EAC3AssemblerHarness(ownerSeed: UInt64(12_000 + offset * 100))
            let assembler = EAC3AccessUnitAssembler(
                coordinator: harness.coordinator,
                authorization: try harness.makeAuthorization(),
                allocator: PlaybackIdentityAllocator()
            )
            let member = try harness.makeMember(blockCount: 6, convsync: nil, presentationTimeStamp: .zero)
            let output = try XCTUnwrap(try assembler.append(
                inputUnit: member.unit,
                admittedProof: member.proof,
                aggregationLease: member.aggregationLease
            ))
            stable.append((output.payload, output.formatConfiguration.serializedBox, output.payloadDigest))
        }

        XCTAssertEqual(stable[0].0, stable[1].0)
        XCTAssertEqual(stable[0].1, stable[1].1)
        XCTAssertEqual(stable[0].2, stable[1].2)

        let exhaustionHarness = try EAC3AssemblerHarness(ownerSeed: 12_400)
        let exhaustionAllocator = PlaybackIdentityAllocator()
        exhaustionAllocator.setIssuedValueForTesting(UInt64.max - 2, in: .nonce)
        let exhaustionAssembler = EAC3AccessUnitAssembler(
            coordinator: exhaustionHarness.coordinator,
            authorization: try exhaustionHarness.makeAuthorization(),
            allocator: exhaustionAllocator
        )
        let exhaustionMember = try exhaustionHarness.makeMember(
            blockCount: 6,
            convsync: nil,
            presentationTimeStamp: .zero
        )
        XCTAssertThrowsError(try exhaustionAssembler.append(
            inputUnit: exhaustionMember.unit,
            admittedProof: exhaustionMember.proof,
            aggregationLease: exhaustionMember.aggregationLease
        ))
        XCTAssertEqual(exhaustionAssembler.producedAccessUnitCount, 0)
        XCTAssertEqual(
            exhaustionHarness.coordinator.branchLeaseState(exhaustionMember.aggregationLease.identity),
            .released
        )
    }
}
