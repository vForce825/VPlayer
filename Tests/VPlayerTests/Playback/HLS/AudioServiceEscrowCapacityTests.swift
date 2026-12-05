// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Darwin
import Foundation
import XCTest
@testable import VPlayerPlayback

final class AudioServiceEscrowCapacityTests: XCTestCase {
    func testFixedRegistriesFailBeforeSideEffectsAndReuseRetiredSlots() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        var proofs = [harness.admitted]
        for rawValue in 2...AudioServiceRegistryCapacity.admittedProofs {
            proofs.append(try harness.admitNextUnit(rawValue: UInt64(rawValue)))
        }
        XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.admittedProofs, AudioServiceRegistryCapacity.admittedProofs)
        XCTAssertThrowsError(try harness.admitNextUnit(rawValue: 99_000)) {
            XCTAssertEqual($0 as? AudioServiceSemanticFailure, .registryCapacityExceeded)
        }

        XCTAssertTrue(harness.coordinator.sealAudioServiceBranches(for: proofs[0]))
        XCTAssertTrue(harness.coordinator.retireAdmittedProof(proofs[0]))
        XCTAssertEqual(proofs[0].ownership.releaseCount, 1)
        XCTAssertNoThrow(try harness.admitNextUnit(rawValue: 99_001))
        XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.admittedProofs, AudioServiceRegistryCapacity.admittedProofs)
    }

    func testAuthoritativeProofIndexKeepsActiveTailAt16AndRetainsTransferredMediaOwners()
        throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        var harness: AudioServiceLeaseTestHarness? = try AudioServiceLeaseTestHarness(
            codec: .ac3, applicationLedger: ledger)
        let admission = try XCTUnwrap(harness).directAdmission()
        var entries: [(AdmittedAudioServiceInputUnitProof,
                       AudioServiceBranchLeaseIdentity,
                       CompressedAccessUnitBundleIdentity)] = []
        for index in 0..<32 {
            let value = try XCTUnwrap(harness)
            let proof = index == 0 ? value.admitted
                : try value.admitNextUnit(rawValue: UInt64(100_000 + index))
            XCTAssertTrue(try value.coordinator.registerEligibleCompressedPlan(
                admission, for: proof))
            let lease = try XCTUnwrap(try value.coordinator.issueAudioServiceBranchLease(
                for: proof, admission: admission))
            let identity = proof.identity.proofIdentity
            let bundle = CompressedAccessUnitBundleIdentity(
                inputUnitIdentity: identity.inputUnitIdentity,
                audioBranchAdmissionIdentity: admission,
                backingIdentity: identity.backingIdentity,
                backingOwnerIdentity: identity.backingOwnerIdentity,
                byteRange: identity.byteRange,
                digest: identity.evidenceDigest,
                bundleNonce: .init(rawValue: UInt64(200_000 + index)))
            XCTAssertEqual(value.coordinator.transferCompressedLease(
                lease.identity, to: bundle), .transferred)
            XCTAssertTrue(value.coordinator.retireAdmittedProof(proof))
            entries.append((proof, lease.identity, bundle))
        }
        XCTAssertEqual(try XCTUnwrap(harness).coordinator.audioServiceRegistryUsage.admittedProofs, 32)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        var escapedProof: AdmittedAudioServiceInputUnitProof? = entries.first?.0
        XCTAssertNotNil(escapedProof)
        for entry in entries {
            XCTAssertEqual(try XCTUnwrap(harness).coordinator.releaseAudioServiceBranchLease(
                entry.1, expectedOwner: .compressedAccessUnit(entry.2)), .released)
            XCTAssertEqual(entry.0.ownership.releaseCount, 1)
        }
        entries.removeAll()
        XCTAssertEqual(try XCTUnwrap(harness).coordinator.audioServiceRegistryUsage.admittedProofs, 0)
        harness = nil
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "索引退休不能回收外部proof alias占用的graph信用")
        escapedProof = nil
        XCTAssertEqual(ledger.chargedBytes, 0,
                       "proof graph末alias及authoritative索引owner都销毁后必须全额退费")
    }

    func testAuthoritativeProofEscrowExhaustsAt3472UntilLastRetiredAliasDeinitializes()
        throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let admission = harness.directAdmission()
        let encodedBytes = AssemblerTestFixtures.syntheticAC3Frame(bsmod: 0)
        var escapedProofs: [AdmittedAudioServiceInputUnitProof] = []
        escapedProofs.reserveCapacity(AudioServiceRegistryCapacity.authoritativeAdmittedProofs)

        for index in 0..<AudioServiceRegistryCapacity.authoritativeAdmittedProofs {
            let proof = index == 0 ? harness.admitted
                : try harness.admitNextUnit(rawValue: UInt64(400_000 + index), encodedBytes: encodedBytes)
            XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(
                admission, for: proof))
            let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
                for: proof, admission: admission))
            let identity = proof.identity.proofIdentity
            let bundle = CompressedAccessUnitBundleIdentity(
                inputUnitIdentity: identity.inputUnitIdentity,
                audioBranchAdmissionIdentity: admission,
                backingIdentity: identity.backingIdentity,
                backingOwnerIdentity: identity.backingOwnerIdentity,
                byteRange: identity.byteRange,
                digest: identity.evidenceDigest,
                bundleNonce: .init(rawValue: UInt64(500_000 + index)))
            XCTAssertEqual(harness.coordinator.transferCompressedLease(
                lease.identity, to: bundle), .transferred)
            XCTAssertTrue(harness.coordinator.retireAdmittedProof(proof))
            XCTAssertEqual(harness.coordinator.releaseAudioServiceBranchLease(
                lease.identity, expectedOwner: .compressedAccessUnit(bundle)), .released)
            escapedProofs.append(proof)
        }
        XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.admittedProofs, 0,
                       "语义索引已空，但外部proof alias仍须持有费用信用")
        XCTAssertThrowsError(try harness.admitNextUnit(rawValue: 900_000, encodedBytes: encodedBytes)) {
            XCTAssertEqual($0 as? AudioServiceSemanticFailure, .registryCapacityExceeded)
        }

        escapedProofs.removeLast()
        let reused = try harness.admitNextUnit(rawValue: 900_001, encodedBytes: encodedBytes)
        XCTAssertTrue(harness.coordinator.retireAdmittedProof(reused))
    }

    func testAuthoritativeProofIndexDerivationAndApplicationByteBoundaryHaveNoPartialInstall()
        throws {
        XCTAssertEqual(
            AudioServiceRegistryCapacity.authoritativeAdmittedProofs,
            16 + (192 + 384) * 6)
        XCTAssertEqual(AudioServiceRegistryCapacity.audioAccessUnits,
                       CompressedAudioRetentionPolicy.pendingHardCount)
        XCTAssertEqual(AudioServiceRegistryCapacity.compressedWriterInputs,
                       SegmentedFMP4WriterOwnershipLimits.standard.hardCapacity)
        let charge = AudioServiceRegistryCapacity.authoritativeAdmittedProofIndexChargeBytes
        XCTAssertGreaterThan(charge, 0)
        let soft = HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes

        let exactLedger = HLSDeliveryApplicationChargeLedger(
            fixedBookkeepingChargeBytes: soft - 1)
        var exact: AudioServiceLeaseState? = AudioServiceLeaseState(
            applicationLedger: exactLedger)
        XCTAssertEqual(exactLedger.chargedBytes, soft - 1 + charge)
        XCTAssertTrue(try XCTUnwrap(exact).hasAdmittedProofSpace)
        exact = nil
        XCTAssertEqual(exactLedger.chargedBytes, soft - 1)

        let overflowLedger = HLSDeliveryApplicationChargeLedger(
            fixedBookkeepingChargeBytes: soft)
        let overflow = AudioServiceLeaseState(applicationLedger: overflowLedger)
        XCTAssertFalse(overflow.hasAdmittedProofSpace)
        XCTAssertEqual(overflow.admittedProofCount, 0)
        XCTAssertEqual(overflowLedger.chargedBytes, soft,
                       "越界拒绝不得留下局部索引reservation")
    }

    func testRetainedStructureChargeUsesCheckedMultiplicationAndAddition() {
        XCTAssertEqual(AudioServiceRetainedStructureCharge.checkedTotal(
            indexSlotCount: 1,
            indexSlotStride: 2,
            indexObjectBytes: 3,
            escrowObjectBytes: 4,
            lockObjectBytes: 5,
            reservationObjectBytes: 6,
            proofCount: 7,
            proofGraphBytes: 8
        ), malloc_good_size(2) + 74)
        XCTAssertNil(AudioServiceRetainedStructureCharge.checkedTotal(
            indexSlotCount: Int.max,
            indexSlotStride: 2,
            indexObjectBytes: 0,
            escrowObjectBytes: 0,
            lockObjectBytes: 0,
            reservationObjectBytes: 0,
            proofCount: 0,
            proofGraphBytes: 0
        ), "索引 backing 乘法溢出必须在分配/预费前失败")
        XCTAssertNil(AudioServiceRetainedStructureCharge.checkedTotal(
            indexSlotCount: 0,
            indexSlotStride: 0,
            indexObjectBytes: 0,
            escrowObjectBytes: 0,
            lockObjectBytes: 0,
            reservationObjectBytes: 0,
            proofCount: Int.max,
            proofGraphBytes: 2
        ), "proof 图乘法溢出必须在分配/预费前失败")
        XCTAssertNil(AudioServiceRetainedStructureCharge.checkedTotal(
            indexSlotCount: 1,
            indexSlotStride: 1,
            indexObjectBytes: Int.max,
            escrowObjectBytes: 0,
            lockObjectBytes: 0,
            reservationObjectBytes: 0,
            proofCount: 0,
            proofGraphBytes: 0
        ), "固定项加法溢出必须在分配/预费前失败")
    }

    func testProofGraphChargeRejectsInnerMultiplicationOverflowBeforeOuterReservation() {
        let overflowCases: [(String, Int, Int, Int, Int, Int)] = [
            ("per-plan加法", 0, 0, Int.max, 1, 1),
            ("plan乘法", 0, 0, Int.max / 2 + 1, 0, 2),
            ("proof-state加法", Int.max, 1, 0, 0, 0),
            ("最终总和", 1, 0, Int.max, 0, 1),
            ("负值", -1, 0, 0, 0, 0)
        ]
        for (name, proof, state, participation, lease, count) in overflowCases {
            XCTAssertNil(AdmittedAudioServiceInputUnitProof.checkedMaximumRetainedGraphChargeBytes(
                proofBytes: proof, branchStateBytes: state,
                branchParticipationBytes: participation,
                branchLeaseRecordBytes: lease, branchPlanCount: count
            ), "\(name)必须在传给外层 reservation 前受控拒绝")
        }
        XCTAssertEqual(AdmittedAudioServiceInputUnitProof.checkedMaximumRetainedGraphChargeBytes(
            proofBytes: 1, branchStateBytes: 2, branchParticipationBytes: 3,
            branchLeaseRecordBytes: 4, branchPlanCount: 5), 38)
    }

    func testDuplicateAdmitUnderGlobalBackpressureDoesNotReleaseActiveOwnership()
        throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let harness = try AudioServiceLeaseTestHarness(
            codec: .ac3, applicationLedger: ledger)
        let bytes = HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes
            - ledger.chargedBytes
        let pressure = try ledger.reserve(
            allocationIdentity: UUID(), bytes: bytes)
        XCTAssertTrue(ledger.shouldBackpressure)

        XCTAssertEqual(harness.coordinator.admit(
            harness.admitted.identity.proofIdentity,
            ownership: harness.admitted.ownership), .ignored)
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 0,
                       "重复admit不能在容量路径提前释放活跃media owner")
        ledger.release(pressure)
    }

    func testDecoderTransferUsesProjectedJointTailAtSixteen() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let compressed = harness.directAdmission()
        var entries: [(proof: AdmittedAudioServiceInputUnitProof,
                       compressedLease: AudioServiceBranchLeaseIdentity,
                       bundle: CompressedAccessUnitBundleIdentity,
                       decoderLease: AudioServiceBranchLeaseIdentity)] = []
        for index in 0..<17 {
            let proof = index == 0 ? harness.admitted
                : try harness.admitNextUnit(rawValue: UInt64(300_000 + index))
            XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(
                compressed, for: proof))
            let compressedLease = try XCTUnwrap(
                try harness.coordinator.issueAudioServiceBranchLease(
                    for: proof, admission: compressed))
            let identity = proof.identity.proofIdentity
            let bundle = CompressedAccessUnitBundleIdentity(
                inputUnitIdentity: identity.inputUnitIdentity,
                audioBranchAdmissionIdentity: compressed,
                backingIdentity: identity.backingIdentity,
                backingOwnerIdentity: identity.backingOwnerIdentity,
                byteRange: identity.byteRange,
                digest: identity.evidenceDigest,
                bundleNonce: .init(rawValue: UInt64(310_000 + index)))
            XCTAssertEqual(harness.coordinator.transferCompressedLease(
                compressedLease.identity, to: bundle), .transferred)
            XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
                harness.decoderAdmission, for: proof))
            let decoderLease = try XCTUnwrap(
                try harness.coordinator.issueAudioServiceBranchLease(
                    for: proof, admission: .decoder(harness.decoderAdmission)))
            entries.append((proof, compressedLease.identity, bundle,
                            decoderLease.identity))
        }
        for index in 0..<15 {
            XCTAssertEqual(harness.coordinator.transferDecoderLease(
                entries[index].decoderLease,
                to: .init(rawValue: UInt64(320_000 + index))), .transferred)
        }
        XCTAssertEqual(harness.coordinator.releaseAudioServiceBranchLease(
            entries[15].compressedLease,
            expectedOwner: .compressedAccessUnit(entries[15].bundle)), .released)
        XCTAssertEqual(harness.coordinator.transferDecoderLease(
            entries[15].decoderLease, to: .init(rawValue: 320_015)), .transferred,
            "目标proof已在联合集合中时，count==16的原地transfer必须允许")
        XCTAssertEqual(harness.coordinator.transferDecoderLease(
            entries[16].decoderLease, to: .init(rawValue: 320_016)), .invalidTransition,
            "第17个decoder owner必须在同CAS拒绝且不得改写lease")
        XCTAssertEqual(harness.coordinator.branchLeaseState(entries[16].decoderLease),
                       .available)
        XCTAssertEqual(harness.coordinator.decoderDisposition(of: entries[16].proof),
                       .leased(entries[16].decoderLease.leaseNonce))
    }

    func testGateAndPCMBundleFixedSlotsRejectCapPlusOneAndReuseAfterRetirement() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        var decoderAdmissions: [SharedDecoderAdmissionIdentity] = []
        for offset in 0..<AudioServiceRegistryCapacity.branchGates {
            let admission = SharedDecoderAdmissionIdentity(
                sourceTrackIdentity: harness.decoderAdmission.sourceTrackIdentity,
                inputFormatGeneration: harness.decoderAdmission.inputFormatGeneration,
                outputLifecycleEpoch: harness.lifecycle,
                decoderLifecycleGeneration: UInt64(50_000 + offset),
                decoderAdmissionFenceRevision: UInt64(51_000 + offset)
            )
            XCTAssertTrue(harness.coordinator.openDecoderGate(admission))
            decoderAdmissions.append(admission)
        }
        let overflowDecoder = SharedDecoderAdmissionIdentity(
            sourceTrackIdentity: harness.decoderAdmission.sourceTrackIdentity,
            inputFormatGeneration: harness.decoderAdmission.inputFormatGeneration,
            outputLifecycleEpoch: harness.lifecycle,
            decoderLifecycleGeneration: 59_000,
            decoderAdmissionFenceRevision: 59_001
        )
        XCTAssertFalse(harness.coordinator.openDecoderGate(overflowDecoder))
        let retiredDecoderFence = try XCTUnwrap(harness.coordinator.closeDecoderGate(decoderAdmissions[0]))
        XCTAssertTrue(harness.coordinator.retireAudioServiceGate(retiredDecoderFence))
        XCTAssertTrue(harness.coordinator.openDecoderGate(overflowDecoder))

        let pcmHarness = try AudioServiceLeaseTestHarness(codec: .ac3)
        var subscriptions: [PCMConsumerAdmissionIdentity] = []
        for offset in 0..<AudioServiceRegistryCapacity.pcmSubscriptionGates {
            let admission = pcmHarness.pcmAdmission(offset: UInt64(offset))
            XCTAssertTrue(pcmHarness.coordinator.openPCMSubscription(admission))
            subscriptions.append(admission)
        }
        let overflowAdmission = pcmHarness.pcmAdmission(offset: 99_000)
        XCTAssertFalse(pcmHarness.coordinator.openPCMSubscription(overflowAdmission))
        let retiredFence = try XCTUnwrap(pcmHarness.coordinator.closePCMSubscription(subscriptions[0]))
        XCTAssertTrue(pcmHarness.coordinator.retirePCMSubscription(retiredFence))
        XCTAssertTrue(pcmHarness.coordinator.openPCMSubscription(overflowAdmission))

        var bundles: [DecodedPCMUnitBundle] = []
        for offset in 0..<AudioServiceRegistryCapacity.pcmBundles {
            bundles.append(try pcmHarness.makePCMBundle(consumers: [], unit: UInt64(20_000 + offset)))
        }
        XCTAssertThrowsError(try pcmHarness.makePCMBundle(consumers: [], unit: 29_999)) {
            XCTAssertEqual($0 as? PCMConsumerSubscriptionFailure, .registryCapacityExceeded)
        }
        XCTAssertTrue(pcmHarness.coordinator.retireDecodedPCMUnitBundle(bundles[0]))
        XCTAssertNoThrow(try pcmHarness.makePCMBundle(consumers: [], unit: 30_000))
        XCTAssertEqual(pcmHarness.coordinator.audioServiceRegistryUsage.pcmBundles, AudioServiceRegistryCapacity.pcmBundles)
    }

    func testLongRunningUnitsReuseAdmittedSlotsWithoutGrowingRegistry() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        var proof = harness.admitted
        for rawValue in 2...65 {
            XCTAssertTrue(harness.coordinator.sealAudioServiceBranches(for: proof))
            XCTAssertTrue(harness.coordinator.retireAdmittedProof(proof))
            XCTAssertEqual(proof.ownership.releaseCount, 1)
            proof = try harness.admitNextUnit(rawValue: UInt64(rawValue))
            XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.admittedProofs, 1)
        }

        let pcmHarness = try AudioServiceLeaseTestHarness(codec: .ac3)
        for rawValue in 80_000..<80_064 {
            let bundle = try pcmHarness.makePCMBundle(consumers: [], unit: UInt64(rawValue))
            XCTAssertTrue(pcmHarness.coordinator.retireDecodedPCMUnitBundle(bundle))
            XCTAssertEqual(pcmHarness.coordinator.audioServiceRegistryUsage.pcmBundles, 0)
        }
    }
}
