// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class HLSWriterCapacityAndLifetimeTests: XCTestCase {
    // MARK: - Persistent Writer Budget & Continuation Policy

    func testRemuxWriterByteBudgetUsesDeclaredRateAndExactFrozenFrameDuration() throws {
        for (count, rate, duration, charge, expected) in [
            (180, UInt64(25_500_000), ExactMediaTime(value: 1, timescale: 30), 648_828 + 64, 19_349_148),
            (300, UInt64(40_800_000), ExactMediaTime(value: 1, timescale: 50), 552_086 + 64, 30_823_328),
        ] {
            let budget = try WriterRemuxByteBudget(segmentInputCount: count,
                declaredBitsPerSecond: rate, frameDuration: duration)
            XCTAssertEqual(budget.maximumSegmentBytes, expected)
            XCTAssertEqual(try budget.forwardBytes(maximumInputBytes: charge), expected)
            XCTAssertGreaterThan((2 * count + 2) * charge, FMP4WriterLimits.video.writerHardByteCount)
            XCTAssertLessThan(expected, FMP4WriterLimits.video.writerHardByteCount)
        }
        let fractional = try WriterRemuxByteBudget(segmentInputCount: 1,
            declaredBitsPerSecond: 1, frameDuration: .init(value: 1, timescale: 3))
        XCTAssertEqual(fractional.maximumSegmentBytes, 193, "fractional payload bytes round up exactly")
    }

    func testRemuxWriterByteBudgetKeepsSmallHighLevelStreamsOnObservedMaximum() throws {
        let budget = try WriterRemuxByteBudget(segmentInputCount: 300,
            declaredBitsPerSecond: 81_600_000, frameDuration: .init(value: 1, timescale: 50))
        XCTAssertEqual(try budget.forwardBytes(maximumInputBytes: 128), 302 * 128)
        XCTAssertEqual(try budget.forwardBytes(maximumInputBytes: 256,
            currentSegmentBytes: 1_280, currentSegmentInputCount: 10, nextInputBytes: 256), 292 * 256)
        XCTAssertEqual(try budget.forwardBytes(maximumInputBytes: 552_150), budget.maximumSegmentBytes)
    }

    func testRemuxWriterByteBudgetAcceptsExactCeilingAndRejectsOneByteMore() throws {
        let budget = try WriterRemuxByteBudget(segmentInputCount: 1,
            declaredBitsPerSecond: 8, frameDuration: .init(value: 1, timescale: 1))
        XCTAssertEqual(budget.maximumSegmentBytes, 195)
        XCTAssertEqual(try budget.forwardBytes(maximumInputBytes: 195, nextInputBytes: 195), 195)
        XCTAssertEqual(try budget.forwardBytes(maximumInputBytes: 195,
            currentSegmentBytes: 130, currentSegmentInputCount: 1, nextInputBytes: 65), 65)
        for (used, incoming) in [(0, 196), (130, 66), (195, 1)] {
            XCTAssertThrowsError(try budget.forwardBytes(maximumInputBytes: 196,
                currentSegmentBytes: used, currentSegmentInputCount: used == 0 ? 0 : 1,
                nextInputBytes: incoming)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .terminalOwnershipCapacityExceeded)
            }
        }
    }

    func testRemuxWriterByteBudgetRejectsOverflowWithoutWrappingOrRoundingDown() throws {
        for (count, rate, duration) in [
            (Int.max, UInt64(1), ExactMediaTime(value: 1, timescale: 1)),
            (Int.max - 2, UInt64.max, ExactMediaTime(value: Int64.max, timescale: 1)),
            (1, UInt64.max, ExactMediaTime(value: 8, timescale: 1)),
        ] {
            XCTAssertThrowsError(try WriterRemuxByteBudget(segmentInputCount: count,
                declaredBitsPerSecond: rate, frameDuration: duration)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .arithmeticOverflow)
            }
        }
        let budget = try WriterRemuxByteBudget(segmentInputCount: 180,
            declaredBitsPerSecond: 25_500_000, frameDuration: .init(value: 1, timescale: 30))
        XCTAssertEqual(try budget.forwardBytes(maximumInputBytes: Int.max), budget.maximumSegmentBytes)
        XCTAssertThrowsError(try budget.forwardBytes(maximumInputBytes: 1,
            currentSegmentBytes: Int.max, nextInputBytes: 1))
        XCTAssertThrowsError(try WriterRemuxByteBudget(segmentInputCount: 0,
            declaredBitsPerSecond: 1, frameDuration: .init(value: 1, timescale: 1)))
        XCTAssertThrowsError(try WriterRemuxByteBudget(segmentInputCount: 1,
            declaredBitsPerSecond: 0, frameDuration: .init(value: 1, timescale: 1)))
    }

    func testFiveAndSixSecondHeadroomHasExplicitLiveAndEvidenceBounds() throws {
        for seconds in [5, 6] {
            let segment = (48_000 * seconds + 1_023) / 1_024
            let reserve = try WriterBoundaryReserve(samplesPerSecond: 48_000, samplesPerAccessUnit: 1_024,
                maximumBoundarySeconds: seconds, delayedPreviousInputs: segment, pendingPumpInputs: 32,
                interleavedInputs: 2, maximumInputBytes: 512, pendingOutputCallbacks: 3)
            XCTAssertEqual(reserve.segmentInputCount, segment)
            XCTAssertEqual(reserve.inputCount, segment * 2 + 34)
            XCTAssertTrue(reserve.fits(inputCapacity: 640, evidenceCapacity: 320,
                inputByteCapacity: 8 * 1_024 * 1_024, outputCallbackCapacity: 3))
        }
        let unsupported = try WriterBoundaryReserve(samplesPerSecond: 120, samplesPerAccessUnit: 1,
            maximumBoundarySeconds: 5, delayedPreviousInputs: 600, pendingPumpInputs: 0,
            interleavedInputs: 2, maximumInputBytes: 512, pendingOutputCallbacks: 3)
        XCTAssertFalse(unsupported.fits(inputCapacity: 1_024, evidenceCapacity: 512,
            inputByteCapacity: 64 * 1_024 * 1_024, outputCallbackCapacity: 3))
    }

    func testOrdinaryBoundariesPersistButPressureRequiresLegalCut() {
        let capacity = WriterCapacitySnapshot(liveCount: 0, liveBytes: 0, hardCount: 640,
            hardBytes: 8 * 1_024 * 1_024, nextBoundaryReserveCount: 316,
            nextBoundaryReserveBytes: 316 * 512, pendingCallbacks: 0, callbackCapacity: 3)
        for sequence in 1...300 {
            XCTAssertEqual(WriterContinuationPolicy.decide(boundary: .init(isSafeBoundary: true,
                nextNativeSequence: sequence), capacity: capacity, formatChanged: false), .continueCurrent)
        }
        var full = capacity; full.liveCount = 640
        XCTAssertEqual(WriterContinuationPolicy.decide(boundary: .init(isSafeBoundary: true,
            nextNativeSequence: 301), capacity: full, formatChanged: false), .rolloverAtBoundary)
        XCTAssertEqual(WriterContinuationPolicy.decide(boundary: .init(isSafeBoundary: false,
            nextNativeSequence: 301), capacity: full, formatChanged: false), .rejectUnsupported)
        XCTAssertEqual(WriterContinuationPolicy.decide(boundary: .init(isSafeBoundary: true,
            nextNativeSequence: 1_000_001), capacity: capacity, formatChanged: false), .newGeneration)
        XCTAssertFalse(HLSWriterSequencePolicy.supportedRange.contains(0))
        XCTAssertFalse(HLSWriterSequencePolicy.supportedRange.contains(Int(UInt32.max)))
    }

    func testProductionBoundaryTransitionAdmitsEverySampleOfFinalNativeSegmentThenFencesNextCut() throws {
        let capacity = WriterCapacitySnapshot(liveCount: 0, liveBytes: 0, hardCount: 1_024,
            hardBytes: 64 * 1_024 * 1_024, nextBoundaryReserveCount: 122,
            nextBoundaryReserveBytes: 122 * 512, pendingCallbacks: 0, callbackCapacity: 3)
        let enteringFinal = try WriterBoundaryState.beforeAppend(isSafeBoundary: true,
            currentNativeSequence: 999_999, hasCurrentSegment: true)
        XCTAssertEqual(enteringFinal.nextNativeSequence, 1_000_000)
        XCTAssertEqual(WriterContinuationPolicy.decide(boundary: enteringFinal,
            capacity: capacity, formatChanged: false), .continueCurrent)
        for _ in 1..<120 {
            let insideFinal = try WriterBoundaryState.beforeAppend(isSafeBoundary: false,
                currentNativeSequence: enteringFinal.nextNativeSequence, hasCurrentSegment: true)
            XCTAssertEqual(insideFinal.nextNativeSequence, 1_000_000)
            XCTAssertEqual(WriterContinuationPolicy.decide(boundary: insideFinal,
                capacity: capacity, formatChanged: false), .continueCurrent)
        }
        let afterFinal = try WriterBoundaryState.beforeAppend(isSafeBoundary: true,
            currentNativeSequence: 1_000_000, hasCurrentSegment: true)
        XCTAssertEqual(afterFinal.nextNativeSequence, 1_000_001)
        XCTAssertEqual(WriterContinuationPolicy.decide(boundary: afterFinal,
            capacity: capacity, formatChanged: false), .newGeneration)
        let emptySuccessor = try WriterBoundaryState.beforeAppend(isSafeBoundary: true,
            currentNativeSequence: 1_000_000, hasCurrentSegment: false)
        XCTAssertEqual(emptySuccessor.nextNativeSequence, 1_000_000)
        XCTAssertEqual(WriterContinuationPolicy.decide(boundary: emptySuccessor,
            capacity: capacity, formatChanged: false), .continueCurrent)
        for invalid in [0, Int(UInt32.max), Int.max] {
            XCTAssertThrowsError(try WriterBoundaryState.beforeAppend(isSafeBoundary: true,
                currentNativeSequence: invalid, hasCurrentSegment: true))
        }
    }

    func testFullCallbackLaneIsBoundedBackpressureRatherThanUnsupportedProfile() {
        var capacity = WriterCapacitySnapshot(liveCount: 1, liveBytes: 512, hardCount: 1_024,
            hardBytes: 64 * 1_024 * 1_024, nextBoundaryReserveCount: 122,
            nextBoundaryReserveBytes: 122 * 512, pendingCallbacks: 3, callbackCapacity: 3)
        for safe in [false, true] {
            XCTAssertEqual(WriterContinuationPolicy.decide(boundary: .init(isSafeBoundary: safe,
                nextNativeSequence: 4), capacity: capacity, formatChanged: false), .backpressure)
        }
        capacity.pendingCallbacks = 2
        XCTAssertEqual(WriterContinuationPolicy.decide(boundary: .init(isSafeBoundary: true,
            nextNativeSequence: 4), capacity: capacity, formatChanged: false), .continueCurrent)
    }

    func testNearLimitAACProfileRecoversOnlyAfterAcceptedFrozenAndNativePrefixRetire() throws {
        let profile = try AACWriterBoundaryProfile(maximumBoundarySeconds: 6,
            maximumNativePacketBytes: 1_708)
        let workspace = AACCalibrationWorkspace()
        let charge = try AACIncrementalEmission.allocationCharge(payloadBytes: 1, packetCount: 1)
        let poolBytes = profile.packetReservationBytes + charge - 1
        XCTAssertLessThanOrEqual(poolBytes, AACCalibrationWorkspace.aacPacketCapacity - 131_072)
        let pool = try workspace.reserveReusablePackets(bytes: poolBytes)
        XCTAssertEqual(pool.capacity - profile.packetReservationBytes, charge - 1)
        let reservation = try pool.reserveAvailable(preferredBytes: charge, minimumBytes: charge)
        var frozen: AACCalibrationWorkspace.Lease? = try reservation.claim(bytes: charge)
        frozen?.markWriterAccepted()
        reservation.releaseUnclaimed()
        var native: CMBlockBuffer? = try SampleBufferBuilder.makeHLSPrepaidBlockBuffer(
            length: 1, lifetime: WriterInputLifetime { [lease = try XCTUnwrap(frozen)] in
                withExtendedLifetime(lease) {}
            })
        XCTAssertEqual(pool.nextBoundaryCapacity, profile.packetReservationBytes - 1)
        frozen = nil
        XCTAssertNotNil(native)
        XCTAssertEqual(pool.nextBoundaryCapacity, profile.packetReservationBytes - 1,
            "consuming a batch entry must never free a surviving native alias")
        native = nil
        XCTAssertEqual(pool.nextBoundaryCapacity, pool.capacity)
        XCTAssertEqual(pool.availableBytes, pool.capacity)
        let next = try pool.reserveAvailable(preferredBytes: profile.packetReservationBytes,
            minimumBytes: profile.packetReservationBytes)
        next.releaseUnclaimed()
    }

    func testMissingVideoBoundaryFailsAtDeclaredDeadlineAndCanResumeAfterRealCut() throws {
        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero,
            videoMode: .passthrough, maximumPassthroughInterval: CMTime(value: 6, timescale: 1)))
        let rendition = AudioRenditionIdentity(rawValue: 99)
        try boundary.registerAudioRendition(rendition, accessUnit: .aac(sampleRate: 48_000), firstEffectiveStart: .zero)
        _ = try boundary.inspectVideoBoundary(at: .zero, isIDR: true)
        XCTAssertNoThrow(try boundary.inspectAudioBoundary(rendition: rendition,
            at: CMTime(value: 287_744, timescale: 48_000)))
        let before = boundary.inspectionUsage
        XCTAssertThrowsError(try boundary.inspectAudioBoundary(rendition: rendition,
            at: CMTime(value: 6, timescale: 1))) {
            XCTAssertEqual($0 as? SegmentBoundaryFailure, .audioBoundaryExceeded)
        }
        XCTAssertEqual(boundary.inspectionUsage, before)
        _ = try boundary.inspectVideoBoundary(at: CMTime(value: 6, timescale: 1), isIDR: true)
        XCTAssertTrue(try boundary.inspectAudioBoundary(rendition: rendition,
            at: CMTime(value: 6, timescale: 1)).requiresFlushBeforeAppend)
    }

    func testAAC640PlusOneUsesMetadataNotAnotherPayloadCharge() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let inputs = WriterInputAdmission(capacity: 640, maximumBytes: 640 * 8_192, applicationLedger: ledger)
        var held: [WriterInputLifetime] = []
        for _ in 0..<640 { held.append(try inputs.admit(bytes: 8_192)) }
        XCTAssertEqual(ledger.chargedBytes, 640 * WriterInputAdmission.metadataBytes)
        XCTAssertThrowsError(try inputs.admit(bytes: 1))
        held.removeAll()
        XCTAssertEqual(inputs.usage.count, 0)
        XCTAssertEqual(inputs.allocationCount, inputs.releaseCount)
        XCTAssertEqual(ledger.chargedBytes, 0)
        XCTAssertEqual(AudioServiceRegistryCapacity.compressedWriterInputs, 384)
    }

    // MARK: - Capacity Wakeup

    func testReleaseBeforeWaiterInstallationIsNotLostAndRollbackDoesNotWake() async throws {
        let clock = ManualPlaybackClock(0)
        let wakeup = try WriterCapacityWakeup.make(clock: clock)
        let original = wakeup.currentRevision
        var rollback: WriterInputLifetime? = WriterInputLifetime(capacityWakeup: wakeup)
        XCTAssertNotNil(rollback)
        rollback = nil
        XCTAssertEqual(wakeup.currentRevision, original)
        var native: WriterInputLifetime? = WriterInputLifetime(capacityWakeup: wakeup)
        native?.markNativeAdopted(); native = nil
        let ready = try await wakeup.wait(after: original, until: wakeup.makeDeadline())
        XCTAssertTrue(ready)
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
        XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, 1)
    }

    func testMonotonicDeadlineEndsTheOnlyWaitWithoutPolling() async throws {
        let clock = ManualPlaybackClock(0)
        let wakeup = try WriterCapacityWakeup.make(clock: clock)
        let revision = wakeup.currentRevision
        let deadline = try wakeup.makeDeadline()
        let task = Task { try await wakeup.wait(after: revision, until: deadline) }
        let limit = Date().addingTimeInterval(1)
        while !clock.hasScheduledDeadlineTimer && Date() < limit { await Task.yield() }
        XCTAssertTrue(clock.hasScheduledDeadlineTimer)
        clock.set(deadline)
        let result = try await task.value
        XCTAssertFalse(result)
        XCTAssertEqual(clock.deadlineTimerDeliveryCount, 1)
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
    }

    func testCancellationWakesTheExactPendingWaiter() async throws {
        let clock = ManualPlaybackClock(0)
        let wakeup = try WriterCapacityWakeup.make(clock: clock)
        let revision = wakeup.currentRevision
        let deadline = try wakeup.makeDeadline()
        let task = Task { try await wakeup.wait(after: revision, until: deadline) }
        let limit = Date().addingTimeInterval(1)
        while !clock.hasScheduledDeadlineTimer && Date() < limit { await Task.yield() }
        wakeup.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
    }

    // MARK: - Input Lifetime & Residence

    func testMultiSampleMetadataStillUsesOnePhysicalInputSlot() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let admission = WriterInputAdmission(capacity: 1, maximumBytes: 128, applicationLedger: ledger)
        let lifetime = try admission.admit(bytes: 128, sampleCount: 64)
        defer { lifetime.releaseBacking() }
        XCTAssertEqual(admission.usage.count, 1)
        XCTAssertEqual(admission.usage.bytes, 128)
        XCTAssertEqual(ledger.chargedBytes, WriterInputAdmission.metadataBytes
            + 63 * WriterInputAdmission.additionalSampleMetadataBytes)
        XCTAssertThrowsError(try admission.admit(bytes: 1))
        lifetime.releaseBacking()
        XCTAssertEqual(admission.usage.count, 0)
        XCTAssertEqual(admission.usage.bytes, 0)
        XCTAssertEqual(admission.releaseCount, 1)
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testLastNativeAliasReleasesInputBudgetExactlyOnce() throws {
        for bytes in [4, 4_033, 8_192, 262_144] {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let clock = WriterInputObservationClock()
            let probe = HLSWriterAcceptanceProbe(now: { clock.now })
            let inputs = WriterInputAdmission(capacity: 1, maximumBytes: bytes + 64,
                applicationLedger: ledger, observation: try observation(probe, rendition: 1, maximumBytes: bytes + 64))
            let blocks = HLSOwnedBlockAdmission(maximumPayloadBytes: bytes, applicationLedger: ledger)
            var original: CMBlockBuffer? = try SampleBufferBuilder.makeHLSOwnedBlockBuffer(
                copying: Data(repeating: 0x5a, count: bytes), admission: blocks)
            let charge = ledger.chargedBytes
            var source: CMSampleBuffer? = try sample(block: XCTUnwrap(original), bytes: bytes)
            var wrapped: CMSampleBuffer? = try SampleBufferBuilder.makeWriterInputSample(
                XCTUnwrap(source), lifetime: inputs.admit(bytes: bytes + 64))
            var alias: CMBlockBuffer?
            XCTAssertEqual(CMBlockBufferCreateWithBufferReference(allocator: kCFAllocatorDefault,
                referenceBuffer: try XCTUnwrap(CMSampleBufferGetDataBuffer(try XCTUnwrap(wrapped))), offsetToData: 0,
                dataLength: bytes, flags: 0, blockBufferOut: &alias), noErr)
            XCTAssertEqual(ledger.chargedBytes, charge + WriterInputAdmission.metadataBytes)
            XCTAssertThrowsError(try inputs.admit(bytes: 1))
            original = nil; source = nil; wrapped = nil
            XCTAssertEqual(inputs.usage.count, 1)
            XCTAssertEqual(blocks.usage.count, 1)
            clock.advance(by: .milliseconds(1_250))
            XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, 0)
            XCTAssertEqual(probe.snapshot.maximumReleasedInputResidenceSeconds, 0)
            XCTAssertNotNil(alias)
            alias = nil
            XCTAssertEqual(inputs.usage.count, 0)
            XCTAssertEqual(blocks.usage.count, 0)
            XCTAssertEqual(inputs.allocationCount, 1)
            XCTAssertEqual(inputs.releaseCount, 1)
            XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, inputs.releaseCount)
            XCTAssertEqual(probe.snapshot.maximumReleasedInputResidenceSeconds, 1.25, accuracy: 0.000_001)
            XCTAssertEqual(clock.readCount, 2, "Only successful admission and actual release read the diagnostic clock")
            XCTAssertEqual(ledger.chargedBytes, 0)
            XCTAssertThrowsError(try inputs.admit(bytes: bytes + 65))
        }
    }

    func testSegmentCallbackDoesNotReleaseLiveBacking() throws {
        let admission = WriterInputAdmission(capacity: 1, maximumBytes: 8)
        var block: CMBlockBuffer? = try SampleBufferBuilder.makeHLSPrepaidBlockBuffer(
            copying: Data([1, 2, 3, 4]), lifetime: admission.admit(bytes: 4))
        let evidence = WriterSegmentEvidence(sampleCapacity: 1)
        let identity = SegmentBoundarySampleIdentity.aac(sample: ObjectIdentifier(try XCTUnwrap(block)),
            presentationStart: try ExactMediaTime(.zero), format: ObjectIdentifier(try XCTUnwrap(block)), digest: Data([1]))
        try evidence.record(sequence: 0, sample: identity, pts: ExactMediaTime(.zero), dts: nil,
            duration: ExactMediaTime(CMTime(value: 1, timescale: 50)), projectedBytes: 4)
        try evidence.retireVerified(sequence: 0)
        XCTAssertEqual(evidence.sampleCount, 0)
        XCTAssertEqual(admission.usage.count, 1)
        block = nil
        XCTAssertEqual(admission.releaseCount, 1)
    }

    func testRejectedAppendAndConstructionFailureReleaseExactlyOnce() throws {
        for mode in HLSOwnedBlockAdmission.ConstructionMode.allCases where mode != .normal {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let inputs = WriterInputAdmission(capacity: 1, maximumBytes: 8_256, applicationLedger: ledger)
            let blocks = HLSOwnedBlockAdmission(maximumPayloadBytes: 8_192,
                applicationLedger: ledger, constructionMode: mode)
            let lifetime = try inputs.admit(bytes: 8_256)
            XCTAssertThrowsError(try SampleBufferBuilder.makeHLSOwnedBlockBuffer(
                copying: Data(repeating: 0x5a, count: 8_192), admission: blocks, inputLifetime: lifetime))
            lifetime.releaseBacking()
            XCTAssertEqual(inputs.releaseCount, 1)
            XCTAssertEqual(inputs.usage.count, 0)
            XCTAssertEqual(blocks.usage.count, 0)
            XCTAssertEqual(ledger.chargedBytes, 0)
        }
    }

    func testPrepaidConstructionFailureReturnsInputBudgetExactlyOnce() throws {
        for mode in HLSOwnedBlockAdmission.ConstructionMode.allCases where mode != .normal {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let clock = WriterInputObservationClock()
            let probe = HLSWriterAcceptanceProbe(now: { clock.now })
            let admission = WriterInputAdmission(capacity: 1, maximumBytes: 8_256,
                applicationLedger: ledger, observation: try observation(probe, rendition: 1, maximumBytes: 8_256))
            let lifetime = try admission.admit(bytes: 8_256)
            clock.advance(by: .milliseconds(375))
            XCTAssertThrowsError(try SampleBufferBuilder.makeHLSPrepaidBlockBuffer(length: 8_192,
                lifetime: lifetime, constructionMode: mode))
            XCTAssertEqual(admission.usage.count, 0)
            XCTAssertEqual(admission.releaseCount, 1)
            XCTAssertEqual(ledger.chargedBytes, 0)
            XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, 1)
            XCTAssertEqual(probe.snapshot.maximumReleasedInputResidenceSeconds, 0.375, accuracy: 0.000_001)
            clock.advance(by: .seconds(10))
            lifetime.releaseBacking()
            XCTAssertEqual(admission.releaseCount, 1)
            XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, 1)
            XCTAssertEqual(probe.snapshot.maximumReleasedInputResidenceSeconds, 0.375, accuracy: 0.000_001)
            XCTAssertEqual(clock.readCount, 2, "Repeated release cannot add a residence observation")
        }
    }

    func testResidenceIncludesLateOldAliasAndSeparatesRenditions() throws {
        let clock = WriterInputObservationClock()
        let probe = HLSWriterAcceptanceProbe(now: { clock.now })
        let oldInputs = WriterInputAdmission(capacity: 1, maximumBytes: 8,
            observation: try observation(probe, rendition: 1, writer: 1))
        var old: CMBlockBuffer? = try SampleBufferBuilder.makeHLSPrepaidBlockBuffer(
            copying: Data([1, 2, 3, 4]), lifetime: oldInputs.admit(bytes: 4))
        clock.advance(by: .seconds(10))
        let successorInputs = WriterInputAdmission(capacity: 1, maximumBytes: 8,
            observation: try observation(probe, rendition: 1, writer: 2))
        var successor: CMBlockBuffer? = try SampleBufferBuilder.makeHLSPrepaidBlockBuffer(
            copying: Data([1, 2, 3, 4]), lifetime: successorInputs.admit(bytes: 4))
        let otherInputs = WriterInputAdmission(capacity: 1, maximumBytes: 8,
            observation: try observation(probe, rendition: 2))
        var other: CMBlockBuffer? = try SampleBufferBuilder.makeHLSPrepaidBlockBuffer(
            copying: Data([1, 2, 3, 4]), lifetime: otherInputs.admit(bytes: 4))
        XCTAssertNotNil(old); XCTAssertNotNil(successor); XCTAssertNotNil(other)
        clock.advance(by: .seconds(2))
        successor = nil
        clock.advance(by: .seconds(1))
        other = nil
        let beforeLastRelease = probe.snapshot
        XCTAssertEqual(beforeLastRelease.liveInputCount, 1)
        XCTAssertEqual(beforeLastRelease.releasedInputResidenceCount, 2)
        XCTAssertEqual(beforeLastRelease.maximumReleasedInputResidenceSeconds, 3)
        oldInputs.cancel()
        XCTAssertEqual(probe.snapshot, beforeLastRelease, "Cancellation is not a backing release")
        clock.advance(by: .seconds(300))
        old = nil
        let final = probe.snapshot
        XCTAssertEqual(final.liveInputCount, 0)
        XCTAssertEqual(final.acceptedInputCount, 3)
        XCTAssertEqual(final.releasedInputResidenceCount, 3)
        XCTAssertEqual(final.releasedInputResidenceCount, final.releasedInputCount)
        XCTAssertEqual(final.maximumReleasedInputResidenceSeconds, 313)
        let renditions = probe.renditions.sorted { $0.renditionIdentity.rawValue < $1.renditionIdentity.rawValue }
        XCTAssertEqual(renditions.count, 2)
        XCTAssertEqual(renditions[0].latestWriterIdentity.rawValue, 2)
        XCTAssertEqual(renditions[0].usage.releasedInputResidenceCount, 2)
        XCTAssertEqual(renditions[0].usage.maximumReleasedInputResidenceSeconds, 313)
        XCTAssertEqual(renditions[1].usage.releasedInputResidenceCount, 1)
        XCTAssertEqual(renditions[1].usage.maximumReleasedInputResidenceSeconds, 3)
        XCTAssertEqual(clock.readCount, 6)
    }

    func testResidenceStopsAtReleaseBodyEntryBeforeDownstreamReleaseWork() throws {
        let clock = WriterInputObservationClock()
        let probe = HLSWriterAcceptanceProbe(now: { clock.now })
        let admission = WriterInputAdmission(capacity: 1, maximumBytes: 8,
            observation: try observation(probe, rendition: 1))
        let lifetime = try admission.admit(bytes: 4, release: { clock.advance(by: .seconds(10)) })
        clock.advance(by: .milliseconds(250))
        lifetime.releaseBacking()
        XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, 1)
        XCTAssertEqual(probe.snapshot.maximumReleasedInputResidenceSeconds, 0.25)
        XCTAssertEqual(clock.readCount, 2)
    }

    func testUnadoptedLifetimeDeinitObservesRollbackAndFitsMetadataEnvelope() throws {
        let clock = WriterInputObservationClock()
        let probe = HLSWriterAcceptanceProbe(now: { clock.now })
        let admission = WriterInputAdmission(capacity: 1, maximumBytes: 8,
            observation: try observation(probe, rendition: 1))
        var lifetime: WriterInputLifetime? = try admission.admit(bytes: 4)
        XCTAssertNotNil(lifetime)
        clock.advance(by: .milliseconds(500))
        lifetime = nil
        XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, 1)
        XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, admission.releaseCount)
        XCTAssertEqual(probe.snapshot.maximumReleasedInputResidenceSeconds, 0.5)
        XCTAssertEqual(clock.readCount, 2)
        XCTAssertLessThanOrEqual(MemoryLayout<ContinuousClock.Instant?>.stride, 32)
        XCTAssertEqual(WriterInputAdmission.metadataBytes, 8_192)
    }

    func testFreeCallbackCannotRetainWriter() throws {
        let clock = WriterInputObservationClock()
        let probe = HLSWriterAcceptanceProbe(now: { clock.now })
        var owner: WriterInputTestOwner? = WriterInputTestOwner(observation: try observation(probe, rendition: 1))
        let weakOwner = TestWeakReference(owner)
        let admission = try XCTUnwrap(owner).admission
        var block: CMBlockBuffer? = try SampleBufferBuilder.makeHLSPrepaidBlockBuffer(
            copying: Data([1, 2, 3, 4]), lifetime: admission.admit(bytes: 4))
        owner = nil
        XCTAssertNil(weakOwner.value)
        XCTAssertEqual(admission.usage.count, 1)
        XCTAssertNotNil(block)
        clock.advance(by: .seconds(2))
        block = nil
        XCTAssertEqual(admission.usage.count, 0)
        XCTAssertEqual(admission.releaseCount, 1)
        XCTAssertEqual(probe.snapshot.releasedInputResidenceCount, 1)
        XCTAssertEqual(probe.snapshot.maximumReleasedInputResidenceSeconds, 2)
    }

    func testEvidence320PlusOneAndPrepaidRollback() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let evidence = WriterSegmentEvidence(sampleCapacity: 320, applicationLedger: ledger)
        let object = NSObject()
        let identity = SegmentBoundarySampleIdentity.aac(sample: ObjectIdentifier(object),
            presentationStart: try ExactMediaTime(.zero), format: ObjectIdentifier(object), digest: Data([1]))
        for _ in 0..<320 {
            try evidence.record(sequence: 0, sample: identity, pts: ExactMediaTime(.zero), dts: nil,
                duration: ExactMediaTime(CMTime(value: 1, timescale: 50)), projectedBytes: 4)
        }
        XCTAssertEqual(ledger.chargedBytes, 320 * 1_024)
        XCTAssertThrowsError(try evidence.record(sequence: 0, sample: identity, pts: ExactMediaTime(.zero),
            dts: nil, duration: ExactMediaTime(CMTime(value: 1, timescale: 50)), projectedBytes: 4))
        try evidence.retireVerified(sequence: 0)
        var pending: WriterSegmentEvidence.Reservation? = try evidence.reserve(sequence: 1,
            sample: identity, pts: ExactMediaTime(.zero), dts: nil,
            duration: ExactMediaTime(CMTime(value: 1, timescale: 50)), projectedBytes: 4)
        XCTAssertNotNil(pending)
        XCTAssertEqual(evidence.sampleCount, 0)
        XCTAssertEqual(ledger.chargedBytes, 1_024)
        pending = nil
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    // MARK: - Helpers

    private func sample(block: CMBlockBuffer, bytes: Int) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 50),
            presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = bytes
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: nil, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    private func observation(_ probe: HLSWriterAcceptanceProbe, rendition: UInt64,
                             writer: UInt64 = 1, maximumBytes: Int = 8) throws -> HLSWriterAcceptanceProbe.Rendition {
        let session = PlaybackSessionIdentity(sessionID: 1, requestID: UUID())
        let binding = FMP4WriterBinding(outputLifecycleEpoch: .init(backendIdentity:
            .init(sessionIdentity: session, backendGeneration: 1), outputNonce: 1),
            itemGeneration: .init(rawValue: 1), mediaEpoch: .init(rawValue: 1),
            publicationParticipantID: .init(rawValue: 1), renditionIdentity: .init(rawValue: rendition),
            writerIdentity: .init(rawValue: writer))
        return try XCTUnwrap(probe.register(binding: binding, hardInputCount: 1,
            hardInputBytes: maximumBytes, hardEvidenceCount: 1, hardCallbackCount: 1))
    }
}

private final class WriterInputObservationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    private var reads = 0
    var now: ContinuousClock.Instant { lock.withLock { reads += 1; return instant } }
    var readCount: Int { lock.withLock { reads } }
    func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}

private final class WriterInputTestOwner {
    let admission: WriterInputAdmission
    init(observation: HLSWriterAcceptanceProbe.Rendition) {
        admission = WriterInputAdmission(capacity: 1, maximumBytes: 8, observation: observation)
    }
}
