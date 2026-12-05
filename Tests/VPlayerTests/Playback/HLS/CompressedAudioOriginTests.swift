// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class CompressedAudioOriginTests: XCTestCase {
    func testCompressedAuthorityWithoutSharedExecutorCannotBindOutputPlan() throws {
        let harness = try AC3CompressedAudioHarness(
            sampleRate: 48_000,
            fscod: 0,
            ownerSeed: 39_000,
            usesSharedControlExecutor: false
        )

        XCTAssertNil(harness.coordinator.bindCompressedOutputPlan(),
                     "配置压缩 authority 但没有共享控制 executor 时不得签发 binding")
    }

    func testSharedExecutorQueuesConcurrentTimelineResetBeforeStaleRegistration() throws {
        let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 39_100)
        let raw = try harness.makeUnregisteredMember(
            fscod: 0,
            frmsizecod: 20,
            presentationTimeStamp: .zero
        )
        let timeline = try harness.makeTimeline(origin: .zero)
        let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
        let authorization = try XCTUnwrap(harness.coordinator.authorizeCompressedCandidate(plan))
        let executor = try XCTUnwrap(harness.sharedControlExecutor)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        executor.submit {
            entered.signal()
            release.wait()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)

        let reset = TimelineResetProbe(
            timeline: timeline,
            tracks: harness.timelineTracks
        )
        DispatchQueue.global().async { reset.run() }
        XCTAssertEqual(reset.started.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(reset.completed.wait(timeout: .now() + 0.1), .timedOut,
                       "timeline reset 必须排到共享 executor，不能与 AudioService CAS 并发改状态")
        release.signal()
        XCTAssertEqual(reset.completed.wait(timeout: .now() + 1), .success)
        XCTAssertTrue(reset.succeeded)

        XCTAssertFalse(try harness.coordinator.registerEligibleCompressedPlan(
            authorization,
            for: raw.proof
        ))
        XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.branchGates, 0)
        XCTAssertEqual(harness.coordinator.issuedBranchLeaseCount, 0)
    }

    func testStaleAuthorizationAfterRegistrationCannotIssueLeaseOrConsumeOwnership() throws {
        let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 39_300)
        let ownership = AudioServiceInputUnitOwnership()
        let raw = try harness.makeUnregisteredMember(
            fscod: 0,
            frmsizecod: 20,
            presentationTimeStamp: .zero,
            ownership: ownership
        )
        let timeline = try harness.makeTimeline(origin: .zero)
        let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
        let authorization = try XCTUnwrap(harness.coordinator.authorizeCompressedCandidate(plan))
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(
            authorization,
            for: raw.proof
        ))
        let before = harness.coordinator.withAudioServiceCAS {
            let gate = harness.coordinator.audioServiceLeaseState.branchGates.first {
                $0.admissionIdentity == harness.admission
            }
            return (harness.coordinator.issuedBranchLeaseCount, gate?.outstandingCount)
        }

        _ = try timeline.consume(.discontinuity(harness.timelineTracks, reason: .timelineReset))

        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: raw.proof,
            admission: harness.admission
        ))
        let after = harness.coordinator.withAudioServiceCAS {
            let gate = harness.coordinator.audioServiceLeaseState.branchGates.first {
                $0.admissionIdentity == harness.admission
            }
            return (harness.coordinator.issuedBranchLeaseCount, gate?.outstandingCount)
        }
        XCTAssertEqual(after.0, before.0)
        XCTAssertEqual(after.1, before.1)
        XCTAssertEqual(ownership.releaseCount, 0)
    }

    func testCompressedAuthorizationGraphDoesNotRetainCoordinatorTimelineStateOrPlan() throws {
        weak var weakCoordinator: AudioServiceSemanticCoordinator?
        weak var weakTimeline: HLSTimelineCoordinator?
        weak var weakState: AudioServiceLeaseState?
        weak var weakPlan: HLSTimelineCompressedAudioCandidatePlan?
        weak var weakAuthorization: CompressedAudioCandidatePlanAuthorization?

        do {
            let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 39_500)
            let raw = try harness.makeUnregisteredMember(
                fscod: 0,
                frmsizecod: 20,
                presentationTimeStamp: .zero
            )
            let timeline = try harness.makeTimeline(origin: .zero)
            let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
            let authorization = try XCTUnwrap(harness.coordinator.authorizeCompressedCandidate(plan))
            XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(
                authorization,
                for: raw.proof
            ))

            weakCoordinator = harness.coordinator
            weakTimeline = timeline
            weakState = harness.coordinator.audioServiceLeaseState
            weakPlan = plan
            weakAuthorization = authorization
        }

        XCTAssertNil(weakCoordinator)
        XCTAssertNil(weakTimeline)
        XCTAssertNil(weakState, "gate/participation 的 authorization 不得反向保活 lease state")
        XCTAssertNil(weakPlan)
        XCTAssertNil(weakAuthorization)
    }

    func testTimelineOpaquePlanBindsRealOriginTargetCoordinatorAndFullAdmission() throws {
        let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 40_000)
        let raw = try harness.makeUnregisteredMember(
            fscod: 0,
            frmsizecod: 20,
            presentationTimeStamp: .zero
        )
        let timeline = try harness.makeTimeline(origin: .zero)
        let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
        let authorization = try XCTUnwrap(harness.coordinator.authorizeCompressedCandidate(plan))
        XCTAssertTrue(harness.coordinator.bindCompressedOutputPlan() === plan.outputBinding)
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(authorization, for: raw.proof))
        let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: raw.proof,
            admission: harness.admission
        ))
        XCTAssertEqual(harness.coordinator.branchLeaseState(lease.identity), .available)

        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: raw.proof,
            admission: harness.mutatedAdmissions()[0]
        ))

        let other = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 40_200)
        XCTAssertNil(other.coordinator.authorizeCompressedCandidate(plan),
                     "绑定目标 coordinator 的 plan 不能跨 issuer 使用")
    }

    func testAuthorizedDirectLeaseRejectsLegacyTransferBeforeAnyStateMutation() throws {
        let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 40_300)
        let member = try harness.makeMember(
            fscod: 0,
            frmsizecod: 20,
            presentationTimeStamp: .zero
        )
        let proof = member.proof.identity.proofIdentity
        let bundle = CompressedAccessUnitBundleIdentity(
            inputUnitIdentity: member.unit.identity,
            audioBranchAdmissionIdentity: harness.admission,
            backingIdentity: member.unit.backing.identity,
            backingOwnerIdentity: member.unit.backing.ownerIdentity,
            byteRange: member.unit.byteRange,
            digest: proof.evidenceDigest,
            bundleNonce: .init(rawValue: 40_301)
        )

        XCTAssertEqual(harness.coordinator.transferCompressedLease(
            member.lease.identity,
            to: bundle
        ), .invalidTransition)
        XCTAssertEqual(harness.coordinator.branchLeaseState(member.lease.identity), .available)
    }

    func testTimelineUnknownOrMiddleOriginCannotSignPlanOpenGateOrIssueLease() throws {
        let unknownHarness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 40_400)
        let raw = try unknownHarness.makeUnregisteredMember(
            fscod: 0,
            frmsizecod: 20,
            presentationTimeStamp: .zero
        )
        let unknown = try unknownHarness.makeTimelineWithoutOrigin()
        XCTAssertNil(unknown.makeCompressedAudioCandidatePlan())
        let middleHarness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 40_500)
        let middle = try middleHarness.makeTimelineWithMiddleVideoOrigin()
        XCTAssertNil(middle.makeCompressedAudioCandidatePlan())
        XCTAssertEqual(unknownHarness.coordinator.audioServiceRegistryUsage.branchGates, 0)
        XCTAssertEqual(middleHarness.coordinator.audioServiceRegistryUsage.branchGates, 0)
        XCTAssertEqual(unknownHarness.coordinator.issuedBranchLeaseCount, 0)
        XCTAssertEqual(middleHarness.coordinator.issuedBranchLeaseCount, 0)
        XCTAssertNil(try unknownHarness.coordinator.issueAudioServiceBranchLease(
            for: raw.proof,
            admission: unknownHarness.admission
        ))
    }

    func testTimelinePlanAndAuthorizationExpireAcrossGenerationChange() throws {
        let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 40_600)
        let raw = try harness.makeUnregisteredMember(
            fscod: 0,
            frmsizecod: 20,
            presentationTimeStamp: .zero
        )
        let timeline = try harness.makeTimeline(origin: .zero)
        let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
        let authorization = try XCTUnwrap(harness.coordinator.authorizeCompressedCandidate(plan))

        _ = try timeline.consume(.discontinuity(
            harness.timelineTracks,
            reason: .timelineReset
        ))

        XCTAssertNil(harness.coordinator.authorizeCompressedCandidate(plan))
        XCTAssertFalse(try harness.coordinator.registerEligibleCompressedPlan(authorization, for: raw.proof))
        XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.branchGates, 0)
        XCTAssertEqual(harness.coordinator.issuedBranchLeaseCount, 0)
    }

    func testAC3DirectAccessUnitPreservesExactInputBackingAtEveryPrimaryRate() throws {
        let cases: [(UInt8, Int32)] = [(0, 48_000), (1, 44_100), (2, 32_000)]

        for (fscod, sampleRate) in cases {
            let harness = try AC3CompressedAudioHarness(sampleRate: sampleRate, fscod: fscod, ownerSeed: UInt64(sampleRate))
            let member = try harness.makeMember(fscod: fscod, frmsizecod: 20, presentationTimeStamp: .zero)
            let builder = try AC3DirectAccessUnitBuilder(
                coordinator: harness.coordinator,
                authorization: member.authorization
            )

            let accessUnit = try builder.makeAccessUnit(
                inputUnit: member.unit,
                admittedProof: member.proof,
                directLease: member.lease,
                bundleNonce: .init(rawValue: UInt64(sampleRate + 1))
            )

            XCTAssertEqual(accessUnit.kind, .ac3Direct)
            XCTAssertEqual(accessUnit.codec, .ac3)
            XCTAssertEqual(accessUnit.sampleRate, sampleRate)
            XCTAssertEqual(accessUnit.channelCount, 2)
            XCTAssertEqual(accessUnit.sampleCount, 1_536)
            XCTAssertEqual(accessUnit.framesPerPacket, 1_536)
            XCTAssertEqual(accessUnit.presentationStart, .zero)
            XCTAssertEqual(accessUnit.presentationEnd, CMTime(value: 1_536, timescale: sampleRate))
            XCTAssertEqual(accessUnit.payload, member.unit.bytes)
            XCTAssertEqual(accessUnit.payloadRange, member.unit.byteRange)
            XCTAssertEqual(accessUnit.payloadDigest, member.proof.identity.proofIdentity.evidenceDigest)
            XCTAssertEqual(
                accessUnit.payloadIdentity,
                .audioService(
                    member.unit.backing.identity,
                    member.unit.backing.ownerIdentity
                )
            )
            XCTAssertTrue(accessUnit.directInputBacking === member.unit.backing)
            XCTAssertEqual(accessUnit.directBundleIdentity?.inputUnitIdentity, member.unit.identity)
            XCTAssertEqual(accessUnit.directBundleIdentity?.audioBranchAdmissionIdentity, harness.admission)
            XCTAssertEqual(
                harness.coordinator.branchLeaseState(member.lease.identity),
                .transferred(.compressedAccessUnit(try XCTUnwrap(accessUnit.directBundleIdentity)))
            )
            XCTAssertTrue(harness.coordinator.claimCompressedAudioWriterSubmission(
                accessUnit.writerSubmission,
                expectedIdentity: CompressedAudioWriterExpectedIdentity(
                    codec: .ac3,
                    admissionIdentity: harness.admission,
                    formatConfiguration: accessUnit.formatConfiguration
                )
            ))
            XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), 1)
            XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), 0)
        }
    }

    func testAC3Dac3UsesBitRateCodeAndAllowsOnly44100FrameSizeParityAlternation() throws {
        let harness = try AC3CompressedAudioHarness(sampleRate: 44_100, fscod: 1, ownerSeed: 50_000)
        let even = try harness.makeMember(fscod: 1, frmsizecod: 20, presentationTimeStamp: .zero)
        let builder = try AC3DirectAccessUnitBuilder(
            coordinator: harness.coordinator,
            authorization: even.authorization
        )
        let first = try builder.makeAccessUnit(
            inputUnit: even.unit,
            admittedProof: even.proof,
            directLease: even.lease,
            bundleNonce: .init(rawValue: 50_100)
        )
        let odd = try harness.makeMember(
            fscod: 1,
            frmsizecod: 21,
            presentationTimeStamp: CMTime(value: 1_536, timescale: 44_100)
        )
        let second = try builder.makeAccessUnit(
            inputUnit: odd.unit,
            admittedProof: odd.proof,
            directLease: odd.lease,
            bundleNonce: .init(rawValue: 50_101)
        )

        XCTAssertEqual(first.payload.count, 834)
        XCTAssertEqual(second.payload.count, 836)
        XCTAssertEqual(first.formatConfiguration, second.formatConfiguration)
        XCTAssertEqual(first.formatConfiguration.serializedBox, Data([
            0x00, 0x00, 0x00, 0x0B, 0x64, 0x61, 0x63, 0x33,
            0x50, 0x11, 0x40,
        ]))
        XCTAssertNoThrow(try first.formatConfiguration.validateFinalBoxes([
            first.formatConfiguration.serializedBox,
        ]))

        for (offset, mutation) in [(0, (UInt8(22), UInt8(2))), (1, (UInt8(20), UInt8(0)))] {
            let driftHarness = try AC3CompressedAudioHarness(
                sampleRate: 48_000,
                fscod: 0,
                ownerSeed: UInt64(51_000 + offset * 100)
            )
            let baseline = try driftHarness.makeMember(
                fscod: 0,
                frmsizecod: 20,
                presentationTimeStamp: .zero
            )
            let driftBuilder = try AC3DirectAccessUnitBuilder(
                coordinator: driftHarness.coordinator,
                authorization: baseline.authorization
            )
            _ = try driftBuilder.makeAccessUnit(
                inputUnit: baseline.unit,
                admittedProof: baseline.proof,
                directLease: baseline.lease,
                bundleNonce: .init(rawValue: UInt64(51_050 + offset * 100))
            )
            let changed = try driftHarness.makeMember(
                fscod: 0,
                frmsizecod: mutation.0,
                acmod: mutation.1,
                presentationTimeStamp: CMTime(value: Int64((offset + 1) * 1_536), timescale: 48_000)
            )
            XCTAssertThrowsError(try driftBuilder.makeAccessUnit(
                inputUnit: changed.unit,
                admittedProof: changed.proof,
                directLease: changed.lease,
                bundleNonce: .init(rawValue: UInt64(51_051 + offset * 100))
            ))
            XCTAssertEqual(driftHarness.coordinator.branchLeaseState(changed.lease.identity), .released)
        }
    }

    func testAC3AndEAC3OriginBoundaryMatrixFreezesOnlyEligibleCurrentOrNextAU() throws {
        for codec in [VPlayerPlayback.AudioCodec.ac3, .eac3] {
            let start = CMTime(value: 10_000, timescale: 48_000)
            let end = CMTime(value: 11_536, timescale: 48_000)
            let interval = try CompressedAudioAccessUnitInterval(start: start, end: end)
            let generation = AudioItemGenerationIdentity(rawValue: codec == .ac3 ? 60_000 : 60_001)

            let atStart = try CompressedAudioOriginPlanner.evaluate(
                codec: codec,
                accessUnitInterval: interval,
                mediaOrigin: start,
                itemGeneration: generation
            )
            let inMiddle = try CompressedAudioOriginPlanner.evaluate(
                codec: codec,
                accessUnitInterval: interval,
                mediaOrigin: CMTime(value: 10_001, timescale: 48_000),
                itemGeneration: generation
            )
            let atEnd = try CompressedAudioOriginPlanner.evaluate(
                codec: codec,
                accessUnitInterval: interval,
                mediaOrigin: end,
                itemGeneration: generation
            )
            let unknown = try CompressedAudioOriginPlanner.evaluate(
                codec: codec,
                accessUnitInterval: nil,
                mediaOrigin: start,
                itemGeneration: generation
            )

            XCTAssertEqual(atStart.decision, .eligible(.currentAccessUnit))
            XCTAssertEqual(atEnd.decision, .eligible(.nextAccessUnit))
            XCTAssertNotNil(atStart.compressedSideEffectAuthorization)
            XCTAssertNotNil(atEnd.compressedSideEffectAuthorization)
            for plan in [inMiddle, unknown] {
                XCTAssertEqual(plan.decision, .ineligible(.mediaOriginCutsCompressedAccessUnit))
                XCTAssertNil(plan.compressedSideEffectAuthorization)
                XCTAssertEqual(plan.sideEffects, .zero)
                XCTAssertFalse(plan.mayFreezePublicationParticipant)
                XCTAssertTrue(plan.sameChannelAACRemainsEligible)
                XCTAssertFalse(plan.mayReduceChannelCountToKeepCompressedCandidate)
            }
        }
    }

    func testOriginPlanCannotCrossItemGenerationAndNewGenerationReevaluatesNewOrigin() throws {
        let interval = try CompressedAudioAccessUnitInterval(
            start: CMTime(value: 100, timescale: 1_000),
            end: CMTime(value: 132, timescale: 1_000)
        )
        let oldGeneration = AudioItemGenerationIdentity(rawValue: 70_000)
        let newGeneration = AudioItemGenerationIdentity(rawValue: 70_001)
        let old = try CompressedAudioOriginPlanner.evaluate(
            codec: .eac3,
            accessUnitInterval: interval,
            mediaOrigin: CMTime(value: 101, timescale: 1_000),
            itemGeneration: oldGeneration
        )
        let reevaluated = try CompressedAudioOriginPlanner.evaluate(
            codec: .eac3,
            accessUnitInterval: interval,
            mediaOrigin: CMTime(value: 100, timescale: 1_000),
            itemGeneration: newGeneration
        )

        XCTAssertEqual(old.decision, .ineligible(.mediaOriginCutsCompressedAccessUnit))
        XCTAssertFalse(old.authorizes(itemGeneration: newGeneration))
        XCTAssertEqual(reevaluated.decision, .eligible(.currentAccessUnit))
        XCTAssertTrue(reevaluated.authorizes(itemGeneration: newGeneration))
        XCTAssertNotEqual(old.planIdentity, reevaluated.planIdentity)
    }

    func testWriterExpectedIdentityRejectsEveryOwnerAdmissionAndBundleFieldMutation() throws {
        for ownerKind in [Task16OwnerKind.audioVideo, .audioOnly] {
            let harness = try AC3CompressedAudioHarness(
                sampleRate: 48_000,
                fscod: 0,
                ownerSeed: ownerKind == .audioVideo ? 80_000 : 81_000,
                ownerKind: ownerKind
            )
            let member = try harness.makeMember(fscod: 0, frmsizecod: 20, presentationTimeStamp: .zero)
            let valid = try harness.build(member: member, admission: harness.admission, bundleNonce: 82_000)
            let expected = CompressedAudioWriterExpectedIdentity(
                codec: .ac3,
                admissionIdentity: harness.admission,
                formatConfiguration: valid.formatConfiguration
            )
            XCTAssertTrue(expected.accepts(valid.writerSubmission))

            for (name, admission) in harness.mutatedAdmissions().enumerated() {
                let mutationHarness = try AC3CompressedAudioHarness(
                    sampleRate: 48_000,
                    fscod: 0,
                    ownerSeed: ownerKind == .audioVideo ? 80_000 : 81_000,
                    ownerKind: ownerKind,
                    admissionAuthority: admission
                )
                let changed = try mutationHarness.makeMember(
                    fscod: 0,
                    frmsizecod: 20,
                    presentationTimeStamp: CMTime(value: Int64(name + 1) * 1_536, timescale: 48_000),
                    admission: admission
                )
                let output = try mutationHarness.build(
                    member: changed,
                    admission: admission,
                    bundleNonce: UInt64(82_100 + name)
                )
                XCTAssertFalse(expected.accepts(output.writerSubmission), "mutation=\(name), owner=\(ownerKind)")
            }

            let bundle = try XCTUnwrap(valid.directBundleIdentity)
            let wrongEAC3Bundle = EAC3AccessUnitBundleIdentity(
                accessUnitIdentity: .init(rawValue: 83_000),
                audioBranchAdmissionIdentity: harness.aggregationAdmission,
                outputBackingIdentity: .init(rawValue: 83_001),
                outputBackingOwnerIdentity: EAC3OutputBackingOwnerIdentity(),
                outputByteRange: valid.payloadRange,
                outputDigest: valid.payloadDigest,
                bundleNonce: .init(rawValue: bundle.bundleNonce.rawValue)
            )
            XCTAssertFalse(expected.accepts(CompressedAudioWriterSubmission(
                accessUnit: valid,
                bundleIdentity: .eac3(wrongEAC3Bundle),
                admissionIdentity: valid.admissionIdentity,
                payloadIdentity: valid.payloadIdentity,
                payloadRange: valid.payloadRange,
                payloadDigest: valid.payloadDigest,
                formatConfiguration: valid.formatConfiguration
            )))

            let wrongRange = AudioServiceByteRange(offset: 0, length: valid.payloadRange.length - 1)!
            let badSubmissions = [
                CompressedAudioWriterSubmission(
                    accessUnit: valid,
                    bundleIdentity: .direct(bundle),
                    admissionIdentity: harness.mutatedAdmissions()[0],
                    payloadIdentity: valid.payloadIdentity,
                    payloadRange: valid.payloadRange,
                    payloadDigest: valid.payloadDigest,
                    formatConfiguration: valid.formatConfiguration
                ),
                CompressedAudioWriterSubmission(
                    accessUnit: valid,
                    bundleIdentity: .direct(bundle),
                    admissionIdentity: valid.admissionIdentity,
                    payloadIdentity: .eac3(.init(rawValue: 1), EAC3OutputBackingOwnerIdentity()),
                    payloadRange: valid.payloadRange,
                    payloadDigest: valid.payloadDigest,
                    formatConfiguration: valid.formatConfiguration
                ),
                CompressedAudioWriterSubmission(
                    accessUnit: valid,
                    bundleIdentity: .direct(bundle),
                    admissionIdentity: valid.admissionIdentity,
                    payloadIdentity: valid.payloadIdentity,
                    payloadRange: wrongRange,
                    payloadDigest: valid.payloadDigest,
                    formatConfiguration: valid.formatConfiguration
                ),
                CompressedAudioWriterSubmission(
                    accessUnit: valid,
                    bundleIdentity: .direct(bundle),
                    admissionIdentity: valid.admissionIdentity,
                    payloadIdentity: valid.payloadIdentity,
                    payloadRange: valid.payloadRange,
                    payloadDigest: .zero,
                    formatConfiguration: valid.formatConfiguration
                ),
            ]
            for submission in badSubmissions {
                XCTAssertFalse(expected.accepts(submission))
            }
        }
    }

    func testWriterClaimIsOneShotAndReplayCannotReleaseOrAppendAgain() throws {
        let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 88_000)
        let member = try harness.makeMember(fscod: 0, frmsizecod: 20, presentationTimeStamp: .zero)
        let accessUnit = try harness.build(member: member, admission: harness.admission, bundleNonce: 88_100)
        let expected = CompressedAudioWriterExpectedIdentity(
            codec: .ac3,
            admissionIdentity: harness.admission,
            formatConfiguration: accessUnit.formatConfiguration
        )

        XCTAssertTrue(harness.coordinator.claimCompressedAudioWriterSubmission(
            accessUnit.writerSubmission,
            expectedIdentity: expected
        ))
        XCTAssertFalse(harness.coordinator.claimCompressedAudioWriterSubmission(
            accessUnit.writerSubmission,
            expectedIdentity: expected
        ))
        XCTAssertEqual(harness.coordinator.branchLeaseState(member.lease.identity),
                       .transferred(.compressedAccessUnit(try XCTUnwrap(accessUnit.directBundleIdentity))))
        XCTAssertEqual(accessUnit.confirmWriterTerminal(using: harness.coordinator), 1)
        XCTAssertFalse(harness.coordinator.claimCompressedAudioWriterSubmission(
            accessUnit.writerSubmission,
            expectedIdentity: expected
        ))
        XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 1)
    }

    func testPayloadRangeFailureIsExplicitAndCannotCreateWriterClaim() throws {
        let backing = EAC3AccessUnitBacking(identity: .init(rawValue: 89_000), bytes: Data([1, 2, 3, 4]))
        let invalidRange = AudioServiceByteRange(offset: 0, length: 5)!
        XCTAssertThrowsError(try CompressedAudioPayloadSeal.eac3(
            backing: backing,
            range: invalidRange,
            digest: .zero
        ))

        let harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 89_100)
        XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 0)
    }

    func testDac3AndDec3FinalValidationRejectsMissingDuplicateWrongTypeReservedAndTamperedFields() throws {
        let ac3Harness = try AC3CompressedAudioHarness(sampleRate: 48_000, fscod: 0, ownerSeed: 90_000)
        let ac3Member = try ac3Harness.makeMember(fscod: 0, frmsizecod: 20, presentationTimeStamp: .zero)
        let ac3 = try ac3Harness.build(member: ac3Member, admission: ac3Harness.admission, bundleNonce: 90_100)
            .formatConfiguration
        let eac3 = CompressedAudioFormatConfiguration.eac3(try EAC3CompressedAudioConfiguration(
            sampleRate: 48_000,
            bsid: 16,
            bsmod: 0,
            audioCodingMode: 2,
            hasLFE: false,
            asvc: false,
            maximumDataRateKbps: 24
        ))

        XCTAssertEqual(ac3.serializedBox, Data([
            0x00, 0x00, 0x00, 0x0B, 0x64, 0x61, 0x63, 0x33,
            0x10, 0x11, 0x40,
        ]))
        XCTAssertEqual(eac3.serializedBox, Data([
            0x00, 0x00, 0x00, 0x0D, 0x64, 0x65, 0x63, 0x33,
            0x00, 0xC0, 0x20, 0x04, 0x00,
        ]))

        for configuration in [ac3, eac3] {
            let valid = configuration.serializedBox
            XCTAssertThrowsError(try configuration.validateFinalBoxes([]))
            XCTAssertThrowsError(try configuration.validateFinalBoxes([valid, valid]))

            var wrongType = valid
            wrongType.replaceSubrange(4..<8, with: Data([0x66, 0x72, 0x65, 0x65]))
            XCTAssertThrowsError(try configuration.validateFinalBoxes([wrongType]))

            var wrongSize = valid
            wrongSize[3] &-= 1
            XCTAssertThrowsError(try configuration.validateFinalBoxes([wrongSize]))

            var reserved = valid
            if configuration.codec == .ac3 {
                reserved[10] |= 0x01
            } else {
                reserved[10] |= 0x01
            }
            XCTAssertThrowsError(try configuration.validateFinalBoxes([reserved]))

            var tampered = valid
            tampered[9] ^= 0x20
            XCTAssertThrowsError(try configuration.validateFinalBoxes([tampered]))
        }

        XCTAssertThrowsError(try ac3.validateFinalBoxes([eac3.serializedBox]))
        XCTAssertThrowsError(try eac3.validateFinalBoxes([ac3.serializedBox]))
        var associatedService = eac3.serializedBox
        associatedService[11] |= 0x80
        XCTAssertThrowsError(try eac3.validateFinalBoxes([associatedService]))
        let mismatchedEAC3 = CompressedAudioFormatConfiguration.eac3(try EAC3CompressedAudioConfiguration(
            sampleRate: 48_000,
            bsid: 15,
            bsmod: 0,
            audioCodingMode: 2,
            hasLFE: false,
            asvc: false,
            maximumDataRateKbps: 24
        ))
        XCTAssertThrowsError(try eac3.validateFinalBoxes([mismatchedEAC3.serializedBox]))
    }

    func testIneligibleOriginCannotOpenCompressedGateOrIssueLeaseAndDecoderSiblingConsumesOnce() throws {
        for originKind in 0..<2 {
            let harness = try AC3CompressedAudioHarness(
                sampleRate: 48_000,
                fscod: 0,
                ownerSeed: UInt64(101_000 + originKind * 100)
            )
            let raw = try harness.makeUnregisteredMember(
                fscod: 0,
                frmsizecod: 20,
                presentationTimeStamp: .zero
            )
            let timeline = originKind == 0
                ? try harness.makeTimelineWithMiddleVideoOrigin()
                : try harness.makeTimelineWithoutOrigin()
            XCTAssertNil(timeline.makeCompressedAudioCandidatePlan())
            XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.branchGates, 0)
            XCTAssertEqual(harness.coordinator.issuedBranchLeaseCount, 0)
            XCTAssertEqual(harness.coordinator.claimedCompressedWriterSubmissionCount, 0)

            let decoder = SharedDecoderAdmissionIdentity(
                sourceTrackIdentity: raw.proof.identity.proofIdentity.parentReceiptIdentity.sourceTrackIdentity,
                inputFormatGeneration: raw.proof.identity.proofIdentity.inputFormatGeneration,
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 101_500),
                decoderLifecycleGeneration: 101_501,
                decoderAdmissionFenceRevision: 101_502
            )
            XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(decoder, for: raw.proof))
            let decoderLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
                for: raw.proof,
                admission: .decoder(decoder)
            ))
            XCTAssertEqual(harness.coordinator.transferDecoderLease(
                decoderLease.identity,
                to: .init(rawValue: 101_503)
            ), .transferred)
            XCTAssertEqual(harness.coordinator.transferDecoderLease(
                decoderLease.identity,
                to: .init(rawValue: 101_503)
            ), .alreadyDisposed)
        }
    }

    func testEmittedAACUsesExactASCDespiteConventionalSampleEntryFields() throws {
        for asc in [Data([0x12, 0x08]), Data([0x12, 0x30]), Data([0x11, 0x90])] {
            let parsed = try AudioSpecificConfig.parse(asc)
            let facts = try FMP4CompressedAudioInspection.initialization(CompressedAudioMP4BoxBuilder.initialization(
                entry: "mp4a", children: CompressedAudioMP4BoxBuilder.box("esds", Data(repeating: 0, count: 4)
                    + parsed.coreAudioMagicCookie), timescale: parsed.outputSampleRate))
            XCTAssertEqual(facts.sampleEntry, 0x6d703461)
            XCTAssertEqual(facts.decoderConfiguration, asc)
            XCTAssertEqual(facts.timescale, parsed.outputSampleRate)
            XCTAssertEqual(facts.sampleEntryChannelCount, 2)
            XCTAssertEqual(facts.sampleEntrySampleRate, 48_000)
        }
    }

    func testActualDolbyConfigurationAndExactChannelBoxAreExtracted() throws {
        let ac3 = try AC3CompressedAudioConfiguration(inspection: .init(frameSize: 1_536,
            sampleRate: 48_000, sampleCount: 1_536, channelCount: 6,
            fscod: 0, bsid: 8, bsmod: 0, acmod: 7, lfeon: true, frmsizecod: 20))
        let eac3 = try EAC3CompressedAudioConfiguration(sampleRate: 48_000, bsid: 16,
            bsmod: 0, audioCodingMode: 7, hasLFE: true, asvc: false, maximumDataRateKbps: 6_144)
        for config: CompressedAudioFormatConfiguration in [.ac3(ac3), .eac3(eac3)] {
            let entry = config.codec == .ac3 ? "ac-3" : "ec-3"
            let channel = CompressedAudioMP4BoxBuilder.channel(bitmap: 0x60F)
            let data = CompressedAudioMP4BoxBuilder.initialization(entry: entry, children: config.serializedBox + channel)
            let facts = try FMP4CompressedAudioInspection.initialization(data)
            XCTAssertEqual(facts.decoderConfiguration, config.serializedBox)
            XCTAssertEqual(facts.channelLayout, .bitmap(0x60F))
            XCTAssertEqual(facts.sampleEntryChannelCount, 2,
                "Dolby channel count derives from dac3/dec3, not this conventional field")
            XCTAssertThrowsError(try FMP4CompressedAudioInspection.initialization(
                CompressedAudioMP4BoxBuilder.initialization(entry: entry, children: config.serializedBox + channel + channel)))
            let absent = try FMP4CompressedAudioInspection.initialization(
                CompressedAudioMP4BoxBuilder.initialization(entry: entry, children: config.serializedBox))
            XCTAssertNil(absent.channelLayout, "Missing layout is not inferred by parser")
        }
    }

    func testDolbyValidationUsesEmittedLayoutAndConfigurationForBothCodecs() throws {
        let ac3 = try AC3CompressedAudioConfiguration(inspection: .init(frameSize: 1_536,
            sampleRate: 48_000, sampleCount: 1_536, channelCount: 6,
            fscod: 0, bsid: 8, bsmod: 0, acmod: 7, lfeon: true, frmsizecod: 20))
        let eac3 = try EAC3CompressedAudioConfiguration(sampleRate: 48_000, bsid: 16,
            bsmod: 0, audioCodingMode: 7, hasLFE: true, asvc: false, maximumDataRateKbps: 6_144)
        for config: CompressedAudioFormatConfiguration in [.ac3(ac3), .eac3(eac3)] {
            let entry = config.codec == .ac3 ? "ac-3" : "ec-3"
            for mask: UInt64 in [0x3F, 0x60F] {
                let source = AudioChannelLayout(channelCount: 6, nativeMask: mask)
                let bytes = CompressedAudioMP4BoxBuilder.initialization(
                    entry: entry,
                    children: config.serializedBox + CompressedAudioMP4BoxBuilder.channel(bitmap: UInt32(mask))
                )
                let evidence = try DolbyWriterInitializationEvidence.validate(bytes, configuration: config, sourceLayout: source)
                XCTAssertEqual(evidence.channelPositions, UInt32(mask))
                XCTAssertThrowsError(try DolbyWriterInitializationEvidence.validate(
                    CompressedAudioMP4BoxBuilder.initialization(entry: entry, children: config.serializedBox),
                    configuration: config, sourceLayout: source)) { error in
                    XCTAssertEqual(error as? CompressedAudioInitializationRejection, .invalidConfiguration)
                }
                XCTAssertThrowsError(try DolbyWriterInitializationEvidence.validate(bytes,
                    configuration: config, sourceLayout: .init(channelCount: 6, nativeMask: mask == 0x3F ? 0x60F : 0x3F)))
            }
        }
    }

    func testWrongAACDescriptorDoesNotBecomeSourceConfigurationEvidence() throws {
        let cookie = try AudioSpecificConfig.parse(Data([0x11, 0x90])).coreAudioMagicCookie
        var wrongObjectType = cookie
        wrongObjectType[7] = 0x6B
        XCTAssertThrowsError(try FMP4CompressedAudioInspection.initialization(CompressedAudioMP4BoxBuilder.initialization(
            entry: "mp4a", children: CompressedAudioMP4BoxBuilder.box("esds", Data(repeating: 0, count: 4) + wrongObjectType))))
    }
}
