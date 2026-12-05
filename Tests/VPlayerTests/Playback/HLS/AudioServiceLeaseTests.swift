// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class AudioServiceLeaseTests: XCTestCase {
    func testDecoderDispositionIsGlobalOnceWhileEachCompressedBranchIssuesOnce() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let direct = harness.directAdmission()
        let secondDirect = harness.directAdmission(branchGeneration: 82, fence: 83)
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(direct, for: harness.admitted))
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(secondDirect, for: harness.admitted))

        let decoder = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        let firstCompressed = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: direct
        ))
        let secondCompressed = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: secondDirect
        ))

        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(for: harness.admitted, admission: direct))
        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(for: harness.admitted, admission: secondDirect))
        XCTAssertNotEqual(decoder.identity.leaseNonce, firstCompressed.identity.leaseNonce)
        XCTAssertNotEqual(firstCompressed.identity.leaseNonce, secondCompressed.identity.leaseNonce)
        XCTAssertEqual(harness.coordinator.issuedBranchLeaseCount, 3)
    }

    func testDecoderDispositionTransfersAndReleasesWithLeaseInSameCAS() throws {
        let harness = try AudioServiceLeaseTestHarness()
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))
        let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        let owner = DecoderInputOwnerIdentity(rawValue: 101)

        XCTAssertEqual(harness.coordinator.transferDecoderLease(lease.identity, to: owner), .transferred)
        XCTAssertEqual(harness.coordinator.decoderDisposition(of: harness.admitted), .transferred(owner))
        XCTAssertEqual(harness.coordinator.transferDecoderLease(lease.identity, to: owner), .alreadyDisposed)
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(lease.identity, expectedOwner: .decoder(owner)),
            .released
        )
        XCTAssertEqual(harness.coordinator.decoderDisposition(of: harness.admitted), .released)
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(lease.identity, expectedOwner: .decoder(owner)),
            .alreadyDisposed
        )
    }

    func testDecoderCloseBeforeIssueSuppressesSidecarAndCannotReopen() throws {
        let harness = try AudioServiceLeaseTestHarness()
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))

        let firstFence = try XCTUnwrap(harness.coordinator.closeDecoderGate(harness.decoderAdmission))
        let repeatedFence = try XCTUnwrap(harness.coordinator.closeDecoderGate(harness.decoderAdmission))

        XCTAssertEqual(firstFence, repeatedFence)
        XCTAssertEqual(firstFence.lastIssuedLeaseSequence, 0)
        XCTAssertEqual(firstFence.expectedOutstandingCount, 0)
        XCTAssertEqual(harness.coordinator.decoderDisposition(of: harness.admitted), .suppressed)
        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        XCTAssertFalse(harness.coordinator.openDecoderGate(harness.decoderAdmission))
        XCTAssertTrue(harness.coordinator.isDrained(firstFence))
    }

    func testDecoderCloseAfterIssueReleasesAvailableLeaseAndSidecarTogether() throws {
        let harness = try AudioServiceLeaseTestHarness()
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))
        let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))

        let fence = try XCTUnwrap(harness.coordinator.closeDecoderGate(harness.decoderAdmission))

        XCTAssertEqual(fence.lastIssuedLeaseSequence, 1)
        XCTAssertEqual(fence.expectedOutstandingCount, 1)
        XCTAssertEqual(harness.coordinator.branchLeaseState(lease.identity), .released)
        XCTAssertEqual(harness.coordinator.decoderDisposition(of: harness.admitted), .released)
        XCTAssertTrue(harness.coordinator.isDrained(fence))
    }

    func testEAC3LeaseSupportsHeldTransferReleaseAndCloseReleasesHeld() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .eac3)
        let admission = harness.aggregationAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(admission, for: harness.admitted))
        let first = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: admission
        ))
        let partial = PartialAudioAggregationIdentity(rawValue: 201)
        XCTAssertEqual(harness.coordinator.holdEAC3AggregationLease(first.identity, partial: partial), .held)

        let bundle = harness.eac3Bundle(admission: admission, bundleNonce: 202)
        XCTAssertEqual(harness.coordinator.transferEAC3AggregationLease(first.identity, to: bundle), .transferred)
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(first.identity, expectedOwner: .eac3AccessUnit(bundle)),
            .released
        )

        let secondHarness = try AudioServiceLeaseTestHarness(codec: .eac3)
        let secondAdmission = secondHarness.aggregationAdmission()
        XCTAssertTrue(try secondHarness.coordinator.registerEligibleCompressedPlan(
            secondAdmission,
            for: secondHarness.admitted
        ))
        let held = try XCTUnwrap(try secondHarness.coordinator.issueAudioServiceBranchLease(
            for: secondHarness.admitted,
            admission: secondAdmission
        ))
        XCTAssertEqual(secondHarness.coordinator.holdEAC3AggregationLease(
            held.identity,
            partial: .init(rawValue: 203)
        ), .held)
        let fence = try XCTUnwrap(secondHarness.coordinator.closeCompressedGate(secondAdmission))

        XCTAssertEqual(secondHarness.coordinator.branchLeaseState(held.identity), .released)
        XCTAssertEqual(fence.expectedOutstandingCount, 1)
        XCTAssertEqual(fence.lastIssuedLeaseSequence, 1)
        XCTAssertTrue(secondHarness.coordinator.isDrained(fence))
    }

    func testOrdinaryCompressedLeaseRejectsHeldAndRequiresExactBundleAdmission() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let direct = harness.directAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(direct, for: harness.admitted))
        let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: direct
        ))

        XCTAssertEqual(
            harness.coordinator.holdEAC3AggregationLease(
                lease.identity,
                partial: PartialAudioAggregationIdentity(rawValue: 1)
            ),
            .invalidTransition
        )
        XCTAssertEqual(
            harness.coordinator.transferCompressedLease(
                lease.identity,
                to: harness.directBundle(admission: harness.directAdmission(branchGeneration: 8_000, fence: 81))
            ),
            .identityMismatch
        )
        XCTAssertEqual(harness.coordinator.branchLeaseState(lease.identity), .available)
        XCTAssertEqual(
            harness.coordinator.transferCompressedLease(
                lease.identity,
                to: harness.directBundle(admission: direct)
            ),
            .transferred
        )
    }

    func testCloseBeforeIssueProducesZeroLeaseAndSingleStableFence() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let direct = harness.directAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(direct, for: harness.admitted))

        let firstFence = try XCTUnwrap(harness.coordinator.closeCompressedGate(direct))
        let secondFence = try XCTUnwrap(harness.coordinator.closeCompressedGate(direct))

        XCTAssertEqual(firstFence, secondFence)
        XCTAssertEqual(firstFence.lastIssuedLeaseSequence, 0)
        XCTAssertEqual(firstFence.expectedOutstandingCount, 0)
        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(for: harness.admitted, admission: direct))
        XCTAssertFalse(try harness.coordinator.registerEligibleCompressedPlan(direct, for: harness.admitted))
    }

    func testClosingUnissuedCompressedPlanTerminatesOwnershipAcrossGateRetirementOrdersAndReusesSlots() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let admission = harness.directAdmission(branchGeneration: 9_200, fence: 9_201)
        var proof = harness.admitted
        var previousRetiredProof: AdmittedAudioServiceInputUnitProof?

        for offset in 0...AudioServiceRegistryCapacity.admittedProofs {
            XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(admission, for: proof))
            if let previousRetiredProof {
                XCTAssertFalse(try harness.coordinator.registerEligibleCompressedPlan(
                    admission,
                    for: previousRetiredProof
                ))
            }

            let fence = try XCTUnwrap(harness.coordinator.closeCompressedGate(admission))
            XCTAssertEqual(fence.lastIssuedLeaseSequence, 0)
            XCTAssertEqual(fence.expectedOutstandingCount, 0)

            if offset.isMultiple(of: 2) {
                XCTAssertTrue(harness.coordinator.sealAudioServiceBranches(for: proof))
                XCTAssertTrue(harness.coordinator.retireAudioServiceGate(fence))
            } else {
                XCTAssertTrue(harness.coordinator.retireAudioServiceGate(fence))
                XCTAssertTrue(harness.coordinator.sealAudioServiceBranches(for: proof))
            }

            XCTAssertEqual(proof.ownership.releaseCount, 1, "offset=\(offset)")
            XCTAssertFalse(try harness.coordinator.registerEligibleCompressedPlan(admission, for: proof))
            XCTAssertTrue(harness.coordinator.retireAdmittedProof(proof))
            XCTAssertEqual(proof.ownership.releaseCount, 1, "offset=\(offset)")
            XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
            XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.branchGates, 0)

            previousRetiredProof = proof
            if offset < AudioServiceRegistryCapacity.admittedProofs {
                proof = try harness.admitNextUnit(rawValue: UInt64(9_300 + offset))
            }
        }
    }

    func testIssueBeforeCloseRegistersLeaseBeforeFenceAndCloseReleasesAvailable() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let direct = harness.directAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(direct, for: harness.admitted))
        let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: direct
        ))

        let fence = try XCTUnwrap(harness.coordinator.closeCompressedGate(direct))

        XCTAssertEqual(fence.lastIssuedLeaseSequence, 1)
        XCTAssertEqual(fence.expectedOutstandingCount, 1)
        XCTAssertEqual(harness.coordinator.branchLeaseState(lease.identity), .released)
        XCTAssertTrue(harness.coordinator.isDrained(fence))
    }

    func testTransferredCompressedLeaseKeepsFenceUndrainedUntilWriterTerminal() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let direct = harness.directAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(direct, for: harness.admitted))
        let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: direct
        ))
        let bundle = harness.directBundle(admission: direct)
        XCTAssertEqual(harness.coordinator.transferCompressedLease(
            lease.identity,
            to: bundle
        ), .transferred)

        let fence = try XCTUnwrap(harness.coordinator.closeCompressedGate(direct))

        XCTAssertEqual(fence.expectedOutstandingCount, 1)
        XCTAssertFalse(harness.coordinator.isDrained(fence))
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                lease.identity,
                expectedOwner: .compressedAccessUnit(bundle)
            ),
            .released
        )
        XCTAssertTrue(harness.coordinator.isDrained(fence))
    }

    func testCompressedOwnerTwoCasesAndEveryAdmissionFieldAreAuthoritative() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let expected = harness.directAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(expected, for: harness.admitted))

        for stale in harness.staleCompressedAdmissions(from: expected) {
            XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(for: harness.admitted, admission: stale))
        }
        XCTAssertNotEqual(harness.audioVideoOwner, harness.audioOnlyOwner)
        XCTAssertNotNil(try harness.coordinator.issueAudioServiceBranchLease(for: harness.admitted, admission: expected))
    }

    func testPCMBundleUsesExactlyThreePhysicalSlotsAndRejectsDuplicateAndOverflowBeforeVisible() throws {
        for count in 0...3 {
            let harness = try AudioServiceLeaseTestHarness()
            let consumers = (0..<count).map { harness.pcmAdmission(offset: UInt64($0)) }
            consumers.forEach { XCTAssertTrue(harness.coordinator.openPCMSubscription($0)) }

            let bundle = try harness.makePCMBundle(consumers: consumers, unit: UInt64(300 + count))
            XCTAssertEqual(bundle.consumerCount, count)
            XCTAssertEqual(bundle.consumerDispositionSlots.capacity, 3)
            XCTAssertEqual(bundle.consumerDispositionSlots.storageSlotCount, 3)
        }

        let harness = try AudioServiceLeaseTestHarness()
        let a = harness.pcmAdmission(offset: 0)
        XCTAssertThrowsError(try harness.makePCMBundle(consumers: [a, a], unit: 400)) {
            XCTAssertEqual($0 as? PCMConsumerSubscriptionFailure, .duplicateConsumer)
        }
        XCTAssertThrowsError(try harness.makePCMBundle(
            consumers: [a, harness.pcmAdmission(offset: 1), harness.pcmAdmission(offset: 2), harness.pcmAdmission(offset: 3)],
            unit: 402
        )) {
            XCTAssertEqual($0 as? PCMConsumerSubscriptionFailure, .consumerCapacityExceeded)
        }
        XCTAssertEqual(harness.coordinator.visiblePCMUnitCount, 0)
    }

    func testPCMEachUnitAndStableSubscriptionIssuesExactlyOneLease() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let consumer = harness.pcmAdmission(offset: 0)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        let first = try harness.makePCMBundle(consumers: [consumer], unit: 501)
        let second = try harness.makePCMBundle(consumers: [consumer], unit: 502)

        let firstLease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(
            from: first,
            consumerAdmissionIdentity: consumer
        ))
        let secondLease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(
            from: second,
            consumerAdmissionIdentity: consumer
        ))

        XCTAssertNil(try harness.coordinator.issuePCMConsumerLease(from: first, consumerAdmissionIdentity: consumer))
        XCTAssertNil(try harness.coordinator.issuePCMConsumerLease(from: second, consumerAdmissionIdentity: consumer))
        XCTAssertEqual(firstLease.identity.decodedPCMUnitIdentity, first.identity)
        XCTAssertEqual(secondLease.identity.decodedPCMUnitIdentity, second.identity)
        XCTAssertEqual(firstLease.identity.pcmConsumerAdmissionIdentity, consumer)
        XCTAssertNotEqual(firstLease.identity.leaseNonce, secondLease.identity.leaseNonce)
    }

    func testClosingConsumerSuppressesOnlyItsSlotWhileSiblingsContinue() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let a = harness.pcmAdmission(offset: 0)
        let b = harness.pcmAdmission(offset: 1)
        let c = harness.pcmAdmission(offset: 2)
        [a, b, c].forEach { XCTAssertTrue(harness.coordinator.openPCMSubscription($0)) }
        let bundle = try harness.makePCMBundle(consumers: [a, b, c])

        let fenceA = try XCTUnwrap(harness.coordinator.closePCMSubscription(a))

        XCTAssertEqual(harness.coordinator.pcmDisposition(in: bundle, consumer: a), .suppressed)
        XCTAssertNil(try harness.coordinator.issuePCMConsumerLease(from: bundle, consumerAdmissionIdentity: a))
        XCTAssertNotNil(try harness.coordinator.issuePCMConsumerLease(from: bundle, consumerAdmissionIdentity: b))
        XCTAssertNotNil(try harness.coordinator.issuePCMConsumerLease(from: bundle, consumerAdmissionIdentity: c))
        XCTAssertEqual(fenceA.expectedOutstandingCount, 0)
        XCTAssertTrue(harness.coordinator.receiptCommitIsValid)
    }

    func testLatePCMOutputStartsClosedConsumerSuppressedAndOpenSiblingUnclaimed() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let closed = harness.pcmAdmission(offset: 0)
        let open = harness.pcmAdmission(offset: 1)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(closed))
        XCTAssertTrue(harness.coordinator.openPCMSubscription(open))
        _ = harness.coordinator.closePCMSubscription(closed)

        let bundle = try harness.makePCMBundle(consumers: [closed, open], unit: 601)

        XCTAssertEqual(harness.coordinator.pcmDisposition(in: bundle, consumer: closed), .suppressed)
        XCTAssertEqual(harness.coordinator.pcmDisposition(in: bundle, consumer: open), .unclaimed)
        XCTAssertNil(try harness.coordinator.issuePCMConsumerLease(from: bundle, consumerAdmissionIdentity: closed))
        XCTAssertNotNil(try harness.coordinator.issuePCMConsumerLease(from: bundle, consumerAdmissionIdentity: open))
    }

    func testPCMTransferReleaseAndCloseFenceCountsAreAtomicAndIdempotent() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let consumer = harness.pcmAdmission(offset: 0)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        let first = try harness.makePCMBundle(consumers: [consumer], unit: 701)
        let second = try harness.makePCMBundle(consumers: [consumer], unit: 702)
        let firstLease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(from: first, consumerAdmissionIdentity: consumer))
        let secondLease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(from: second, consumerAdmissionIdentity: consumer))
        let owner = PCMInputOwnerIdentity(rawValue: 703)

        XCTAssertEqual(harness.coordinator.transferPCMConsumerLease(firstLease.identity, to: owner), .transferred)
        let fence = try XCTUnwrap(harness.coordinator.closePCMSubscription(consumer))

        XCTAssertEqual(fence.lastIssuedLeaseSequence, 3, "decoder lease先占用同一checked sequence命名空间")
        XCTAssertEqual(fence.expectedOutstandingCount, 2)
        XCTAssertEqual(harness.coordinator.pcmDisposition(in: second, consumer: consumer), .released)
        XCTAssertFalse(harness.coordinator.isDrained(fence))
        XCTAssertEqual(
            harness.coordinator.releasePCMConsumerLease(firstLease.identity, expectedOwner: owner),
            .released
        )
        XCTAssertTrue(harness.coordinator.isDrained(fence))
        XCTAssertEqual(
            harness.coordinator.releasePCMConsumerLease(firstLease.identity, expectedOwner: owner),
            .alreadyDisposed
        )
        XCTAssertEqual(harness.coordinator.transferPCMConsumerLease(secondLease.identity, to: owner), .alreadyDisposed)
    }

    func testPCMOwnerTwoCasesAndEveryAdmissionFieldCannotBeInterchanged() throws {
        let harness = try AudioServiceLeaseTestHarness()
        let expected = harness.pcmAdmission(offset: 0)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(expected))
        let bundle = try harness.makePCMBundle(consumers: [expected])
        let staleAdmissions = harness.stalePCMAdmissions(from: expected)

        for stale in staleAdmissions {
            XCTAssertNil(try harness.coordinator.issuePCMConsumerLease(from: bundle, consumerAdmissionIdentity: stale))
        }
        XCTAssertNotEqual(harness.audioVideoPCMOwner, harness.audioOnlyPCMOwner)
        XCTAssertNotNil(try harness.coordinator.issuePCMConsumerLease(from: bundle, consumerAdmissionIdentity: expected))
    }

    func testCompressedPlanIsBoundToExactProofEvenWhenStaleGateIsOpen() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let currentAdmission = harness.directAdmission()
        let nextAdmission = harness.directAdmission(branchGeneration: 8_002, fence: 8_003)
        let nextProof = try harness.admitNextUnit(rawValue: 2)

        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(
            currentAdmission,
            for: harness.admitted
        ))
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(
            nextAdmission,
            for: nextProof
        ))

        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: nextAdmission
        ))
        XCTAssertNotNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: currentAdmission
        ))
        XCTAssertNotNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: nextProof,
            admission: nextAdmission
        ))
    }

    func testBothOwnerCasesCanRegisterDirectAndAggregationPlans() throws {
        let directHarness = try AudioServiceLeaseTestHarness(codec: .ac3)
        for (offset, owner) in [directHarness.audioVideoOwner, directHarness.audioOnlyOwner].enumerated() {
            let admission = AudioBranchAdmissionIdentity.directCompressed(
                owner,
                branchGeneration: UInt64(9_000 + offset),
                admissionFenceRevision: UInt64(9_100 + offset)
            )
            XCTAssertTrue(try directHarness.coordinator.registerEligibleCompressedPlan(
                admission,
                for: directHarness.admitted
            ))
            XCTAssertNotNil(try directHarness.coordinator.issueAudioServiceBranchLease(
                for: directHarness.admitted,
                admission: admission
            ))
        }

        let aggregationHarness = try AudioServiceLeaseTestHarness(codec: .eac3)
        for (offset, owner) in [aggregationHarness.audioVideoOwner, aggregationHarness.audioOnlyOwner].enumerated() {
            let admission = AudioBranchAdmissionIdentity.eac3Aggregation(
                owner,
                branchGeneration: UInt64(9_200 + offset),
                admissionFenceRevision: UInt64(9_300 + offset)
            )
            XCTAssertTrue(try aggregationHarness.coordinator.registerEligibleCompressedPlan(
                admission,
                for: aggregationHarness.admitted
            ))
            XCTAssertNotNil(try aggregationHarness.coordinator.issueAudioServiceBranchLease(
                for: aggregationHarness.admitted,
                admission: admission
            ))
        }
    }

    func testWrongTransferredOwnerCannotReleaseBranchOrPCMLease() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let admission = harness.directAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(admission, for: harness.admitted))
        let branchLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: admission
        ))
        let bundle = harness.directBundle(admission: admission)
        XCTAssertEqual(harness.coordinator.transferCompressedLease(branchLease.identity, to: bundle), .transferred)
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                branchLease.identity,
                expectedOwner: .compressedAccessUnit(harness.directBundle(admission: admission, bundleNonce: 9_999))
            ),
            .identityMismatch
        )
        XCTAssertEqual(harness.coordinator.branchLeaseState(branchLease.identity), .transferred(.compressedAccessUnit(bundle)))
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                branchLease.identity,
                expectedOwner: .compressedAccessUnit(bundle)
            ),
            .released
        )

        let consumer = harness.pcmAdmission(offset: 0)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        let pcmBundle = try harness.makePCMBundle(consumers: [consumer], unit: 9_500)
        let pcmLease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(
            from: pcmBundle,
            consumerAdmissionIdentity: consumer
        ))
        let inputOwner = PCMInputOwnerIdentity(rawValue: 9_501)
        XCTAssertEqual(harness.coordinator.transferPCMConsumerLease(pcmLease.identity, to: inputOwner), .transferred)
        XCTAssertEqual(
            harness.coordinator.releasePCMConsumerLease(
                pcmLease.identity,
                expectedOwner: .init(rawValue: 9_502)
            ),
            .identityMismatch
        )
        XCTAssertEqual(
            harness.coordinator.releasePCMConsumerLease(pcmLease.identity, expectedOwner: inputOwner),
            .released
        )
    }

    func testPCMBundleRequiresExactTransferredDecoderLineage() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let consumer = harness.pcmAdmission(offset: 0)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))
        let decoderLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        let owner = DecoderInputOwnerIdentity(rawValue: 9_600)

        XCTAssertThrowsError(try harness.coordinator.makeDecodedPCMUnitBundle(
            proof: harness.admitted,
            sharedDecoderAdmissionIdentity: harness.decoderAdmission,
            decoderLeaseIdentity: decoderLease.identity,
            decoderInputOwner: owner,
            backingIdentity: .init(rawValue: 9_602),
            consumers: [consumer]
        )) { XCTAssertEqual($0 as? PCMConsumerSubscriptionFailure, .decoderLineageMismatch) }

        XCTAssertEqual(harness.coordinator.transferDecoderLease(decoderLease.identity, to: owner), .transferred)
        let staleDecoder = SharedDecoderAdmissionIdentity(
            sourceTrackIdentity: harness.decoderAdmission.sourceTrackIdentity,
            inputFormatGeneration: harness.decoderAdmission.inputFormatGeneration,
            outputLifecycleEpoch: harness.lifecycle,
            decoderLifecycleGeneration: harness.decoderAdmission.decoderLifecycleGeneration,
            decoderAdmissionFenceRevision: harness.decoderAdmission.decoderAdmissionFenceRevision + 1
        )
        XCTAssertThrowsError(try harness.coordinator.makeDecodedPCMUnitBundle(
            proof: harness.admitted,
            sharedDecoderAdmissionIdentity: staleDecoder,
            decoderLeaseIdentity: decoderLease.identity,
            decoderInputOwner: owner,
            backingIdentity: .init(rawValue: 9_604),
            consumers: [consumer]
        )) { XCTAssertEqual($0 as? PCMConsumerSubscriptionFailure, .decoderLineageMismatch) }

        XCTAssertNoThrow(try harness.coordinator.makeDecodedPCMUnitBundle(
            proof: harness.admitted,
            sharedDecoderAdmissionIdentity: harness.decoderAdmission,
            decoderLeaseIdentity: decoderLease.identity,
            decoderInputOwner: owner,
            backingIdentity: .init(rawValue: 9_606),
            consumers: [consumer]
        ))
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                decoderLease.identity,
                expectedOwner: .decoder(owner)
            ),
            .released
        )
        XCTAssertNoThrow(try harness.coordinator.makeDecodedPCMUnitBundle(
            proof: harness.admitted,
            sharedDecoderAdmissionIdentity: harness.decoderAdmission,
            decoderLeaseIdentity: decoderLease.identity,
            decoderInputOwner: owner,
            backingIdentity: .init(rawValue: 9_608),
            consumers: [consumer]
        ))
    }

    func testDecoderGateClosedBeforeLateAdmissionSuppressesItsSidecar() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        XCTAssertTrue(harness.coordinator.openDecoderGate(harness.decoderAdmission))
        _ = try XCTUnwrap(harness.coordinator.closeDecoderGate(harness.decoderAdmission))

        let lateProof = try harness.admitNextUnit(rawValue: 70_000)

        XCTAssertFalse(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: lateProof
        ))
        XCTAssertEqual(harness.coordinator.decoderDisposition(of: lateProof), .suppressed)
        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: lateProof,
            admission: .decoder(harness.decoderAdmission)
        ))
    }

    func testConcurrentPCMClaimAndTransferReleaseProduceOneLeaseAndOneTerminal() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let consumer = harness.pcmAdmission(offset: 0)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        let bundle = try harness.makePCMBundle(consumers: [consumer], unit: 31_000)
        let leaseBox = AudioServiceLockedValues<PCMConsumerSubscriptionLease>()

        DispatchQueue.concurrentPerform(iterations: 24) { _ in
            if let lease = try? harness.coordinator.issuePCMConsumerLease(
                from: bundle,
                consumerAdmissionIdentity: consumer
            ) {
                leaseBox.append(lease)
            }
        }
        let lease = try XCTUnwrap(leaseBox.values.first)
        XCTAssertEqual(leaseBox.values.count, 1)

        let owner = PCMInputOwnerIdentity(rawValue: 31_001)
        let results = AudioServiceLockedValues<AudioServiceLeaseMutationResult>()
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            let result = index == 0
                ? harness.coordinator.transferPCMConsumerLease(lease.identity, to: owner)
                : harness.coordinator.releasePCMConsumerLease(lease.identity, expectedOwner: nil)
            results.append(result)
        }
        if harness.coordinator.pcmDisposition(in: bundle, consumer: consumer) != .released {
            XCTAssertEqual(
                harness.coordinator.releasePCMConsumerLease(lease.identity, expectedOwner: owner),
                .released
            )
        }
        XCTAssertEqual(harness.coordinator.pcmDisposition(in: bundle, consumer: consumer), .released)
        XCTAssertEqual(results.values.filter { $0 == .transferred || $0 == .released }.count, 1)
    }

    func testConcurrentIssueCloseDuplicateAndTransferReleaseHaveOneTerminal() throws {
        for iteration in 0..<12 {
            let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
            let admission = harness.directAdmission(
                branchGeneration: UInt64(10_000 + iteration),
                fence: UInt64(11_000 + iteration)
            )
            XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(admission, for: harness.admitted))
            let leasesBox = AudioServiceLockedValues<AudioServiceBranchLease>()
            let fenceBox = AudioServiceLockedValue<AudioServiceBranchDrainFence?>(nil)
            DispatchQueue.concurrentPerform(iterations: 16) { index in
                if index == 0 {
                    fenceBox.set(harness.coordinator.closeCompressedGate(admission))
                } else if let lease = try? harness.coordinator.issueAudioServiceBranchLease(
                    for: harness.admitted,
                    admission: admission
                ) {
                    leasesBox.append(lease)
                }
            }
            let leases = leasesBox.values
            XCTAssertLessThanOrEqual(leases.count, 1)
            let closed = try XCTUnwrap(fenceBox.value)
            XCTAssertEqual(closed.lastIssuedLeaseSequence, UInt64(leases.count))
            XCTAssertTrue(harness.coordinator.isDrained(closed))
        }

        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))
        let lease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        let owner = DecoderInputOwnerIdentity(rawValue: 12_000)
        let resultsBox = AudioServiceLockedValues<AudioServiceLeaseMutationResult>()
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            let result = index == 0
                ? harness.coordinator.transferDecoderLease(lease.identity, to: owner)
                : harness.coordinator.releaseAudioServiceBranchLease(lease.identity, expectedOwner: nil)
            resultsBox.append(result)
        }
        if harness.coordinator.branchLeaseState(lease.identity) != .released {
            XCTAssertEqual(
                harness.coordinator.releaseAudioServiceBranchLease(
                    lease.identity,
                    expectedOwner: .decoder(owner)
                ),
                .released
            )
        }
        XCTAssertEqual(harness.coordinator.branchLeaseState(lease.identity), .released)
        XCTAssertEqual(resultsBox.values.filter { $0 == .transferred || $0 == .released }.count, 1)
    }

    func testBranchTerminalAndGenerationRetirementReleaseInputOwnershipExactlyOnce() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let admission = harness.directAdmission()
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(admission, for: harness.admitted))
        let decoderLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        let compressedLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: admission
        ))
        let decoderOwner = DecoderInputOwnerIdentity(rawValue: 13_000)
        let compressedOwner = harness.directBundle(admission: admission)
        XCTAssertEqual(harness.coordinator.transferDecoderLease(decoderLease.identity, to: decoderOwner), .transferred)
        XCTAssertEqual(harness.coordinator.transferCompressedLease(compressedLease.identity, to: compressedOwner), .transferred)
        XCTAssertTrue(harness.coordinator.sealAudioServiceBranches(for: harness.admitted))

        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                decoderLease.identity,
                expectedOwner: .decoder(decoderOwner)
            ),
            .released
        )
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 0)
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                compressedLease.identity,
                expectedOwner: .compressedAccessUnit(compressedOwner)
            ),
            .released
        )
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 1)
        XCTAssertTrue(harness.coordinator.retireAdmittedProof(harness.admitted))
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 1)

        let cleanupHarness = try AudioServiceLeaseTestHarness(codec: .ac3)
        XCTAssertTrue(cleanupHarness.coordinator.openDecoderGate(cleanupHarness.decoderAdmission))
        XCTAssertTrue(cleanupHarness.coordinator.retireAdmittedProof(cleanupHarness.admitted))
        XCTAssertEqual(cleanupHarness.admitted.ownership.releaseCount, 1)
        let cleanupFence = try XCTUnwrap(
            cleanupHarness.coordinator.closeDecoderGate(cleanupHarness.decoderAdmission)
        )
        XCTAssertEqual(cleanupHarness.admitted.ownership.releaseCount, 1)
        XCTAssertTrue(cleanupHarness.coordinator.retireAudioServiceGate(cleanupFence))
        XCTAssertEqual(cleanupHarness.coordinator.audioServiceRegistryUsage.admittedProofs, 0)
    }

    func testPCMTerminalChainAndDecoderTerminalReleaseInputOwnershipExactlyOnce() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let consumer = harness.pcmAdmission(offset: 0)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        let bundle = try harness.makePCMBundle(consumers: [consumer], unit: 90_000)
        let lease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(
            from: bundle,
            consumerAdmissionIdentity: consumer
        ))
        let pcmOwner = PCMInputOwnerIdentity(rawValue: 90_001)
        XCTAssertEqual(harness.coordinator.transferPCMConsumerLease(lease.identity, to: pcmOwner), .transferred)
        XCTAssertEqual(
            harness.coordinator.releasePCMConsumerLease(lease.identity, expectedOwner: pcmOwner),
            .released
        )
        let pcmFence = try XCTUnwrap(harness.coordinator.closePCMSubscription(consumer))
        XCTAssertTrue(harness.coordinator.retirePCMSubscription(pcmFence))
        XCTAssertTrue(harness.coordinator.retireDecodedPCMUnitBundle(bundle))

        let decoderLease = try harness.prepareDecoderLineage()
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                decoderLease,
                expectedOwner: .decoder(harness.decoderInputOwner)
            ),
            .released
        )
        XCTAssertTrue(harness.coordinator.sealAudioServiceBranches(for: harness.admitted))
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 1)
        XCTAssertTrue(harness.coordinator.retireAdmittedProof(harness.admitted))
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 1)
    }

    func testRetiredProofWithTransferredOwnersProtectsOwnershipFromLateAdmissionCallback() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            harness.decoderAdmission,
            for: harness.admitted
        ))
        let decoderLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(harness.decoderAdmission)
        ))
        let decoderOwner = DecoderInputOwnerIdentity(rawValue: 91_000)
        XCTAssertEqual(harness.coordinator.transferDecoderLease(decoderLease.identity, to: decoderOwner), .transferred)
        let compressedAdmission = harness.directAdmission(branchGeneration: 91_001, fence: 91_002)
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(
            compressedAdmission,
            for: harness.admitted
        ))
        let compressedLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: compressedAdmission
        ))
        let compressedOwner = harness.directBundle(admission: compressedAdmission, bundleNonce: 91_003)
        XCTAssertEqual(harness.coordinator.transferCompressedLease(compressedLease.identity, to: compressedOwner), .transferred)

        XCTAssertTrue(harness.coordinator.retireAdmittedProof(harness.admitted))
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 0)
        _ = try harness.admitNextUnit(rawValue: 91_004)
        XCTAssertEqual(
            harness.coordinator.admit(
                harness.admitted.identity.proofIdentity,
                ownership: harness.admitted.ownership
            ),
            .ignored
        )
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 0)
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                decoderLease.identity,
                expectedOwner: .decoder(decoderOwner)
            ),
            .released
        )
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 0)
        XCTAssertEqual(
            harness.coordinator.releaseAudioServiceBranchLease(
                compressedLease.identity,
                expectedOwner: .compressedAccessUnit(compressedOwner)
            ),
            .released
        )
        XCTAssertEqual(harness.admitted.ownership.releaseCount, 1)
    }

    func testRetiringUnissuedPlanTerminatesParticipationAndReusesAdmittedCapacity() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let admission = harness.directAdmission(branchGeneration: 92_000, fence: 92_001)
        var proof = harness.admitted

        for offset in 0...AudioServiceRegistryCapacity.admittedProofs {
            XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(admission, for: proof))
            XCTAssertTrue(harness.coordinator.retireAdmittedProof(proof))
            XCTAssertEqual(proof.ownership.releaseCount, 1, "offset=\(offset)")
            XCTAssertEqual(harness.coordinator.audioServiceRegistryUsage.admittedProofs, 0, "offset=\(offset)")
            if offset < AudioServiceRegistryCapacity.admittedProofs {
                proof = try harness.admitNextUnit(rawValue: UInt64(92_100 + offset))
            }
        }
    }

    func testRetiredGateAndPCMBundleCannotReissueOldIdentityWhileNewIdentityReusesSlots() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let admission = harness.directAdmission(branchGeneration: 93_000, fence: 93_001)
        XCTAssertTrue(try harness.coordinator.registerEligibleCompressedPlan(admission, for: harness.admitted))
        let branchLease = try XCTUnwrap(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: admission
        ))
        let branchFence = try XCTUnwrap(harness.coordinator.closeCompressedGate(admission))
        XCTAssertEqual(harness.coordinator.branchLeaseState(branchLease.identity), .released)
        XCTAssertTrue(harness.coordinator.retireAudioServiceGate(branchFence))
        XCTAssertFalse(try harness.coordinator.registerEligibleCompressedPlan(admission, for: harness.admitted))
        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: admission
        ))

        let consumer = harness.pcmAdmission(offset: 930)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        let oldBundle = try harness.makePCMBundle(consumers: [consumer], unit: 93_100)
        let oldLease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(
            from: oldBundle,
            consumerAdmissionIdentity: consumer
        ))
        XCTAssertEqual(harness.coordinator.releasePCMConsumerLease(oldLease.identity), .released)
        XCTAssertTrue(harness.coordinator.retireDecodedPCMUnitBundle(oldBundle))
        XCTAssertNil(try harness.coordinator.issuePCMConsumerLease(
            from: oldBundle,
            consumerAdmissionIdentity: consumer
        ))
        XCTAssertTrue(oldBundle.identity.isRetired)
        let newBundle = try harness.makePCMBundle(consumers: [consumer], unit: 93_100)
        XCTAssertFalse(oldBundle.identity === newBundle.identity)
        XCTAssertNotEqual(oldBundle.identity.rawValue, newBundle.identity.rawValue)
        XCTAssertNotNil(try harness.coordinator.issuePCMConsumerLease(
            from: newBundle,
            consumerAdmissionIdentity: consumer
        ))
    }

    func testPCMTransferredLeaseRejectsForgedNonceFromSameUnitSubscriptionAndOwner() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let consumer = harness.pcmAdmission(offset: 940)
        XCTAssertTrue(harness.coordinator.openPCMSubscription(consumer))
        let bundle = try harness.makePCMBundle(consumers: [consumer], unit: 94_000)
        let lease = try XCTUnwrap(try harness.coordinator.issuePCMConsumerLease(
            from: bundle,
            consumerAdmissionIdentity: consumer
        ))
        let owner = PCMInputOwnerIdentity(rawValue: 94_001)
        XCTAssertEqual(harness.coordinator.transferPCMConsumerLease(lease.identity, to: owner), .transferred)
        let forged = PCMConsumerSubscriptionLeaseIdentity(
            decodedPCMUnitIdentity: lease.identity.decodedPCMUnitIdentity,
            pcmConsumerAdmissionIdentity: lease.identity.pcmConsumerAdmissionIdentity,
            leaseNonce: .init(rawValue: lease.identity.leaseNonce.rawValue + 1)
        )

        XCTAssertEqual(
            harness.coordinator.releasePCMConsumerLease(forged, expectedOwner: owner),
            .identityMismatch
        )
        XCTAssertEqual(
            harness.coordinator.releasePCMConsumerLease(lease.identity, expectedOwner: owner),
            .released
        )
    }

    func testClosingOldExactDecoderGateCannotSuppressDifferentCurrentAdmission() throws {
        let harness = try AudioServiceLeaseTestHarness(codec: .ac3)
        let oldAdmission = harness.decoderAdmission
        let newAdmission = SharedDecoderAdmissionIdentity(
            sourceTrackIdentity: oldAdmission.sourceTrackIdentity,
            inputFormatGeneration: oldAdmission.inputFormatGeneration,
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 95_000),
            decoderLifecycleGeneration: oldAdmission.decoderLifecycleGeneration + 1,
            decoderAdmissionFenceRevision: oldAdmission.decoderAdmissionFenceRevision + 1
        )
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            oldAdmission,
            for: harness.admitted
        ))
        let nextProof = try harness.admitNextUnit(rawValue: 95_001)
        XCTAssertTrue(try harness.coordinator.registerEligibleDecoderPlan(
            newAdmission,
            for: nextProof
        ))

        _ = try XCTUnwrap(harness.coordinator.closeDecoderGate(oldAdmission))

        XCTAssertEqual(harness.coordinator.decoderDisposition(of: nextProof), .unclaimed)
        XCTAssertNotNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: nextProof,
            admission: .decoder(newAdmission)
        ))
        XCTAssertNil(try harness.coordinator.issueAudioServiceBranchLease(
            for: harness.admitted,
            admission: .decoder(newAdmission)
        ))
    }
}
