// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerPlayback

final class HLSCapacityTests: XCTestCase {
    func testGlobalLedgerRejectsHardPlusOneBeforeTokenOrIndexAllocation() throws {
        let ledger = PlaybackApplicationChargeLedger()
        let hard = PlaybackApplicationChargeLedger.documentedApplicationHardBytes

        XCTAssertThrowsError(try ledger.reserve(allocationIdentity: .stable(UUID()), bytes: hard + 1)) { error in
            XCTAssertEqual(error as? LoopbackHTTPReservationError, .hardCapacityExceeded)
        }
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes, "Failure must not leak any charge")

        let available = hard - ledger.fixedBookkeepingChargeBytes
        let filler = try ledger.reserve(allocationIdentity: .stable(UUID()), bytes: available)
        XCTAssertEqual(ledger.chargedBytes, hard)

        XCTAssertThrowsError(try ledger.reserve(allocationIdentity: .stable(UUID()), bytes: 1)) { error in
            XCTAssertEqual(error as? LoopbackHTTPReservationError, .hardCapacityExceeded)
        }
        XCTAssertEqual(ledger.chargedBytes, hard)

        ledger.release(filler)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes)
    }

    func testGlobalLedgerSameIdentityAliasesDeduplicateAndCapPlusOneIsSideEffectFree() throws {
        let ledger = PlaybackApplicationChargeLedger()
        let sharedIdentity = PlaybackApplicationAllocationIdentity.stable(UUID())
        let bytes = 64 * 1_024

        let first = try ledger.reserve(allocationIdentity: sharedIdentity, bytes: bytes)
        let alias1 = try ledger.reserve(allocationIdentity: sharedIdentity, bytes: bytes)
        let alias2 = try ledger.reserve(allocationIdentity: sharedIdentity, bytes: bytes)

        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + bytes, "Aliases must deduplicate bytes")

        ledger.release(alias1)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + bytes, "First alias release must not free bytes")
        ledger.release(first)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + bytes, "Prior release must keep bytes while alias2 is alive")
        ledger.release(alias2)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes, "Last alias release must return charge to baseline")
    }

    func testGlobalLedgerLastOwnerReleaseRetiresLogicalChargeWithoutClaimingBackingFreed() throws {
        let ledger = PlaybackApplicationChargeLedger()
        let identity = PlaybackApplicationAllocationIdentity.stable(UUID())
        let bytes = 128 * 1_024

        let owner = try ledger.reserve(allocationIdentity: identity, bytes: bytes)
        let alias = try ledger.reserve(allocationIdentity: identity, bytes: bytes)

        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + bytes)

        ledger.release(owner)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + bytes, "Alias keeps charge")

        ledger.release(alias)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes, "Logical charge returns to baseline")
    }

    func testGlobalLedgerRebindSplitChecksCapAndRollsBackAtHardPlusOne() throws {
        let ledger = PlaybackApplicationChargeLedger()
        let hard = PlaybackApplicationChargeLedger.documentedApplicationHardBytes

        let sharedIdentity = PlaybackApplicationAllocationIdentity.stable(UUID())
        let targetIdentity = PlaybackApplicationAllocationIdentity.stable(UUID())
        let chunkSize = 50 * 1_024 * 1_024

        let original = try ledger.reserve(allocationIdentity: sharedIdentity, bytes: chunkSize)
        let alias = try ledger.reserve(allocationIdentity: sharedIdentity, bytes: chunkSize)

        let remainingToFill = hard - ledger.chargedBytes - (chunkSize - 1)
        let filler = try ledger.reserve(allocationIdentity: .stable(UUID()), bytes: remainingToFill)

        XCTAssertThrowsError(try ledger.rebind(alias, to: targetIdentity)) { error in
            XCTAssertEqual(error as? LoopbackHTTPReservationError, .hardCapacityExceeded)
        }

        XCTAssertEqual(alias.allocationIdentity, sharedIdentity)
        XCTAssertEqual(ledger.chargedBytes, hard - chunkSize + 1 + ledger.fixedBookkeepingChargeBytes)

        ledger.release(filler)
        ledger.release(original)
        ledger.release(alias)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes)
    }

    func testGlobalLedgerOldGenerationTailAndSuccessorShareIdentityUntilFinalRelease() throws {
        let ledger = PlaybackApplicationChargeLedger()
        let mediaIdentity = PlaybackApplicationAllocationIdentity.stable(UUID())
        let segmentBytes = 2 * 1_024 * 1_024

        let gen1Media = try ledger.reserve(allocationIdentity: mediaIdentity, bytes: segmentBytes)
        let gen1HTTPLease = try ledger.reserve(allocationIdentity: mediaIdentity, bytes: segmentBytes)

        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + segmentBytes)

        let gen2Media = try ledger.reserve(allocationIdentity: mediaIdentity, bytes: segmentBytes)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + segmentBytes, "G2 sharing G1 segment must not double charge")

        ledger.release(gen1Media)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + segmentBytes, "HTTP lease and G2 keep segment charged")

        ledger.release(gen1HTTPLease)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes + segmentBytes, "G2 keeps segment charged")

        ledger.release(gen2Media)
        XCTAssertEqual(ledger.chargedBytes, ledger.fixedBookkeepingChargeBytes, "All references released, returns to baseline")
    }

    func testCapacityEnvelopeMaintainsOrderedSoftAndHardLedgerInvariants() {
        let envelope = PlaybackCapacityEnvelope.current
        XCTAssertEqual(envelope.softCapBytes, PlaybackApplicationChargeLedger.documentedApplicationSoftBytes)
        XCTAssertEqual(envelope.hardCapBytes, PlaybackApplicationChargeLedger.documentedApplicationHardBytes)
        XCTAssertGreaterThan(envelope.fixedBookkeepingBytes, 0)
        XCTAssertLessThan(envelope.softCapBytes, envelope.hardCapBytes)

        let componentPairs: [(Int, Int)] = [
            (envelope.demuxQueueLimit.softBytes, envelope.demuxQueueLimit.hardBytes),
            (envelope.videoAssemblerQueueLimit.softBytes, envelope.videoAssemblerQueueLimit.hardBytes),
            (envelope.pixelSurfacePoolLimit.softBytes, envelope.pixelSurfacePoolLimit.hardBytes),
            (envelope.audioPCMQueueLimit.softBytes, envelope.audioPCMQueueLimit.hardBytes),
            (envelope.audioAUQueueLimit.softBytes, envelope.audioAUQueueLimit.hardBytes),
            (envelope.calibrationWorkspaceLimit.softBytes, envelope.calibrationWorkspaceLimit.hardBytes),
            (envelope.liveAACArtifactLimit.softBytes, envelope.liveAACArtifactLimit.hardBytes),
            (envelope.sealedMediaStoreLimit.softBytes, envelope.sealedMediaStoreLimit.hardBytes),
            (envelope.playlistSnapshotLimit.softBytes, envelope.playlistSnapshotLimit.hardBytes),
            (envelope.httpStagingLimit.softBytes, envelope.httpStagingLimit.hardBytes),
            (envelope.controlLayerLimit.softBytes, envelope.controlLayerLimit.hardBytes),
            (envelope.resourceContextLimit.softBytes, envelope.resourceContextLimit.hardBytes),
        ]
        for (soft, hard) in componentPairs {
            XCTAssertGreaterThan(soft, 0)
            XCTAssertLessThanOrEqual(soft, hard)
        }
    }

    func testGlobalLedgerBackpressureAtSoftCap() throws {
        let ledger = PlaybackApplicationChargeLedger()
        let soft = PlaybackApplicationChargeLedger.documentedApplicationSoftBytes
        let available = soft - ledger.fixedBookkeepingChargeBytes

        let filler = try ledger.reserve(allocationIdentity: .stable(UUID()), bytes: available)
        XCTAssertTrue(ledger.shouldBackpressure)

        XCTAssertThrowsError(try ledger.reserve(allocationIdentity: .stable(UUID()), bytes: 1_024)) { error in
            XCTAssertEqual(error as? LoopbackHTTPReservationError, .backpressure)
        }

        ledger.release(filler)
        XCTAssertFalse(ledger.shouldBackpressure)
    }
}
