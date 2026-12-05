// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import Foundation
import UniformTypeIdentifiers
import CoreVideo
import XCTest
import VPlayerCore
import zlib
@testable import VPlayerPlayback

final class HLSPublisherTests: XCTestCase {
    func testFailedWriterIsolationAndDecoderConfigurationEpochTable() async throws {
        let cases: [(String, () async throws -> Void)] = [
            ("失败 successor 不得接管旧 relay", Task19Review4Checks.failedSuccessorLeavesActiveRelayUntouched),
            ("不同 writer 的音视频 configuration 可合法换代", Task19Review4Checks.decoderConfigurationsMayChangeAcrossEpoch),
            ("同 epoch 的 init 与 media configuration 必须一致", Task19Review4Checks.sameEpochConfigurationMismatchIsRejected),
            ("跨 epoch 的 video codec 变化拒绝", { try await Task19Review4Checks.selectionChangeIsRejected(.videoCodec) }),
            ("跨 epoch 的 audio channels 变化拒绝", { try await Task19Review4Checks.selectionChangeIsRejected(.audioChannels) }),
            ("跨 epoch 的 item generation 变化拒绝", { try await Task19Review4Checks.selectionChangeIsRejected(.itemGeneration) }),
            ("跨 epoch 的 rendition 变化拒绝", { try await Task19Review4Checks.selectionChangeIsRejected(.rendition) }),
            ("跨 epoch 的 lifecycle 变化拒绝", { try await Task19Review4Checks.selectionChangeIsRejected(.lifecycle) }),
            ("跨 epoch 的冻结 declaration 变化拒绝", Task19Review4Checks.declarationChangeIsRejected),
            ("HEVC Main10 8 位到 10 位跨代拒绝", {
                try await Task19Review4Checks.videoBitDepthChangeIsRejected(from: .hevcMain10EightBit,
                                                                      to: .hevcMain10TenBit)
            }),
            ("HEVC Main10 10 位到 8 位跨代拒绝", {
                try await Task19Review4Checks.videoBitDepthChangeIsRejected(from: .hevcMain10TenBit,
                                                                      to: .hevcMain10EightBit)
            }),
        ]
        for (name, operation) in cases {
            do { try await operation() }
            catch { XCTFail("\(name)：\(error)") }
        }
    }

    func testSuccessorWriterIdentityAtomicAdmissionRetirementAndBoundedDrainTable() async throws {
        for audioOnly in [false, true] {
            for capacity in [false, true] {
                try await Task19Harness(audioOnly: audioOnly, audioCount: 2)
                    .checkWriterSuccessorTable(capacity: capacity)
            }
        }
    }

    func testPrivateDelegateCapsuleRejectsProxyReplacementAndReplay() async throws {
        for mutation in Task19CallbackProxyFactory.Mutation.allCases {
            let probe = try await Task19WriterProbe.run(factory: Task19CallbackProxyFactory(mutation: mutation),
                count: mutation == .replay ? 48 : 24)
            if mutation == .unchanged {
                XCTAssertNil(probe.failure)
                XCTAssertEqual(probe.media.count, 1)
                XCTAssertTrue(try XCTUnwrap(probe.media.first?.publicationEvidence).matches(probe.media[0]))
            } else if mutation == .replay {
                XCTAssertNotNil(probe.failure)
                XCTAssertEqual(probe.media.count, 1, "第二个准确 pending 不得消费第一段的来源资格")
                XCTAssertEqual(probe.relay.usage.unpublishedLogicalSegmentCount, probe.media.count)
            } else {
                XCTAssertNotNil(probe.failure, "真实 adapter 不能授权 proxy 替换：\(mutation)")
                XCTAssertTrue(probe.media.isEmpty, "被替换 callback 不得签发 media publication：\(mutation)")
                XCTAssertEqual(probe.relay.usage.unpublishedLogicalSegmentCount, 0)
            }
            probe.release()
        }
    }

    func testEOFDrainsTwoAndEightBacklogBeforeUniqueEndList() async throws {
        for backlog in [2, 8] {
            let h = try await Task19Harness(terminalLogicalSequence: UInt64(5 + backlog))
            try await h.initial()
            let initialPublication = h.publisher.visible?.publicationSequence
            XCTAssertThrowsError(try h.publisher.publish(ticket: h.publisher.ticket,
                now: Task19.second, naturalEnd: true)) { error in
                XCTAssertEqual(error as? HLSPublicationFailure, .identityMismatch)
            }
            XCTAssertEqual(h.publisher.visible?.publicationSequence, initialPublication,
                "An unfinished writer cannot authorize a terminal publication")
            try await h.offerBoth(count: backlog)
            let endpoint = try XCTUnwrap(h.tracks[2]?.endpointAuthority)
            XCTAssertEqual(endpoint.receipt.terminalLogicalSequence, UInt64(5 + backlog))
            XCTAssertEqual(endpoint.media.count, 6 + backlog,
                "The terminal authority must cover every real callback, including the pending prefix")
            if backlog == 8 {
                XCTAssertGreaterThan(endpoint.receipt.inputEvidenceCount,
                    SegmentedFMP4WriterOwnershipLimits.audio.hardCapacity,
                    "The full endpoint proof covers historical inputs beyond the live-input cap")
                let usage = try XCTUnwrap(h.tracks[2]).sink.formalWriterProbe.snapshot
                XCTAssertEqual(usage.nativeWriterCount, 1)
                XCTAssertLessThanOrEqual(usage.liveInputCount, usage.hardInputCount)
                XCTAssertLessThanOrEqual(usage.liveInputBytes, usage.hardInputBytes)
                XCTAssertTrue(usage.isComplete)
            }
            for index in 1...backlog {
                let ticket = h.publisher.ticket
                XCTAssertEqual(try h.publisher.publish(ticket: ticket, now: Int64(index) * Task19.second,
                    naturalEnd: index == 1), .published)
                XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, UInt64(5 + index))
                XCTAssertEqual(h.publisher.visible!.media.values.allSatisfy { $0.text.contains("#EXT-X-ENDLIST") }, index == backlog)
                XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, backlog - index)
            }
            XCTAssertThrowsError(try h.publisher.publish(ticket: h.publisher.ticket,
                now: Int64(backlog + 1) * Task19.second, naturalEnd: true))
        }
        let unequal = try await Task19Harness()
        try await unequal.initial()
        try await unequal.offer(participant: 1, count: 2)
        try await unequal.offer(participant: 2, count: 1)
        XCTAssertThrowsError(try unequal.publisher.publish(ticket: unequal.publisher.ticket, now: Task19.second, naturalEnd: true))
        XCTAssertFalse(unequal.publisher.visible!.media.values.contains { $0.text.contains("ENDLIST") })
    }

    func testNaturalEndOwnedDrainWaitsForEachRealGateAndPublishesAllEightTails() async throws {
        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let h = try await Task19Harness(terminalLogicalSequence: 13, publicationClock: timing)
        try await h.initial()
        try await h.offerBoth(count: 8)
        let finished = Task19Counter()
        let task = Task { let result = try await h.publisher.drainNaturalEnd(); finished.add(); return result }
        defer { task.cancel(); h.publisher.close() }
        await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
        clock.set(100 + UInt64(Task19.second) - 1)
        clock.fireDeadlineTimerEarly()
        await Task.yield()
        XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, 5)
        XCTAssertEqual(finished.value, 0)
        for offset in 1...8 {
            clock.set(100 + UInt64(offset) * UInt64(Task19.second))
            await assertNaturalEndEventually {
                h.publisher.visible?.media[1]?.logicalSequences.last == UInt64(5 + offset)
            }
            XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 8 - offset)
            XCTAssertEqual(h.publisher.visible!.media.values.allSatisfy {
                $0.text.contains("#EXT-X-ENDLIST")
            }, offset == 8)
            if offset < 8 {
                XCTAssertEqual(finished.value, 0)
                await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
            }
        }
        let result = try await task.value
        XCTAssertEqual(result, .endListPublished)
        XCTAssertEqual(finished.value, 1)
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 9)
        XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, 1)
        XCTAssertEqual(h.store.capacityWaiterCount, 0)
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
    }

    func testNaturalEndEntryUsesElapsedTimeSinceCommitAndNeverRenewsExpiredBudget() async throws {
        for elapsed in [UInt64(999_999_999), UInt64(3_000_000_001)] {
            let clock = ManualPlaybackClock(100)
            let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
            let h = try await Task19Harness(terminalLogicalSequence: 6, publicationClock: timing)
            try await h.initial()
            try await h.offerBoth(count: 1)
            clock.set(100 + elapsed)
            let task = Task { try await h.publisher.drainNaturalEnd() }
            defer { task.cancel(); h.publisher.close() }
            if elapsed < UInt64(Task19.second) {
                await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
                XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
                clock.set(100 + UInt64(Task19.second))
                let result = try await task.value
                XCTAssertEqual(result, .endListPublished)
                XCTAssertEqual(h.publisher.visible?.publicationSequence, 2)
            } else {
                do { _ = try await task.value; XCTFail("EOF entry must not renew an expired publication ticket") }
                catch { XCTAssertEqual(error as? HLSPublicationFailure, .deadlineExceeded) }
                XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
            }
        }
    }

    func testNaturalEndCancellationCloseAndParticipantFenceCannotPublishLateTail() async throws {
        for terminal in 0..<3 {
            let clock = ManualPlaybackClock(100)
            let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
            let h = try await Task19Harness(audioOnly: true, audioCount: 2,
                terminalLogicalSequence: 6, publicationClock: timing)
            try await h.initial()
            try await h.offerBoth(count: 1)
            let task = Task { try await h.publisher.drainNaturalEnd() }
            defer { task.cancel(); h.publisher.close() }
            await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
            let ticket = h.publisher.ticket
            if terminal == 0 { task.cancel() }
            else if terminal == 1 { h.publisher.close() }
            else { _ = try h.publisher.reconfigure(retiring: [3], ticket: ticket) }
            do { _ = try await task.value; XCTFail("Retired EOF wait must fail") }
            catch {
                if terminal == 0 { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? HLSPublicationFailure, terminal == 1 ? .closed : .staleTicket) }
            }
            clock.set(100 + UInt64(Task19.second))
            XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
            XCTAssertFalse(h.publisher.visible!.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
            XCTAssertEqual(h.store.capacityWaiterCount, 0)
            XCTAssertFalse(clock.hasScheduledDeadlineTimer)
        }
    }

    func testNaturalEndFailureWakeKeepsOriginalDiagnosticAndDoesNotPublish() async throws {
        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let h = try await Task19Harness(terminalLogicalSequence: 6, publicationClock: timing)
        try await h.initial()
        try await h.offerBoth(count: 1)
        let scope = Task19NaturalEndScope()
        let original = ErrorDiagnosticSnapshot(NSError(domain: "HLS.EOF.Original", code: -91))
        let task = Task { try await h.publisher.drainNaturalEnd(scope: scope) }
        defer { task.cancel(); h.publisher.close() }
        await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
        scope.fail(original)
        timing.signal()
        do { _ = try await task.value; XCTFail("The original graph failure must interrupt its EOF wait") }
        catch { XCTAssertEqual(error as? ErrorDiagnosticSnapshot, original) }
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
        XCTAssertFalse(h.publisher.visible!.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
    }

    func testNaturalEndFailureScopeRejectsTheDuePublicationBeforeItsCAS() async throws {
        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let h = try await Task19Harness(terminalLogicalSequence: 6, publicationClock: timing)
        try await h.initial()
        try await h.offerBoth(count: 1)
        clock.set(100 + UInt64(Task19.second))
        let failure = ErrorDiagnosticSnapshot(NSError(domain: "HLS.EOF.BeforeCAS", code: -92))
        let scope = Task19NaturalEndScope()
        scope.fail(failure)
        do {
            _ = try await h.publisher.drainNaturalEnd(scope: scope)
            XCTFail("A failure holding the graph publication scope must win before a due CAS")
        } catch { XCTAssertEqual(error as? ErrorDiagnosticSnapshot, failure) }
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
        XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 1)
        XCTAssertFalse(h.publisher.visible!.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
        XCTAssertEqual(h.store.capacityWaiterCount, 0)
        h.publisher.close()
    }

    func testNaturalEndCommittedSnapshotSurvivesLaterFailureWithoutReportingSuccess() async throws {
        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let h = try await Task19Harness(terminalLogicalSequence: 6, publicationClock: timing)
        try await h.initial()
        try await h.offerBoth(count: 1)
        clock.set(100 + UInt64(Task19.second))
        let failure = ErrorDiagnosticSnapshot(NSError(domain: "HLS.EOF.AfterCAS", code: -93))
        let scope = Task19NaturalEndScope(failAfterOperation: failure)
        let successes = Task19Counter()
        do {
            _ = try await h.publisher.drainNaturalEnd(scope: scope)
            successes.add()
            XCTFail("A later first failure must prevent a successful terminal result")
        } catch { XCTAssertEqual(error as? ErrorDiagnosticSnapshot, failure) }
        XCTAssertEqual(successes.value, 0)
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 2)
        XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, 6)
        XCTAssertTrue(h.publisher.visible!.media.values.allSatisfy { $0.text.contains("#EXT-X-ENDLIST") },
            "The failure cannot retroactively rewrite the already committed immutable snapshot")
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
        h.publisher.close()
    }

    func testLiveProducerBackpressureWaitsForCompleteCommonPrefixNotLeadingTrack() async throws {
        let h = try await Task19Harness()
        defer { h.publisher.close() }
        try await h.initial()
        try await h.offer(participant: 1, count: 4)
        XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 4)
        XCTAssertFalse(h.publisher.shouldBackpressureProducer,
            "Video skew must leave room for the matching audio to reach the publisher")
        XCTAssertEqual(try h.publisher.nextLivePublicationWake(now: 0), 3 * Task19.second,
            "Missing audio waits on the original deadline, not a spinning due gate")
        try await h.offer(participant: 2, count: 3)
        XCTAssertFalse(h.publisher.shouldBackpressureProducer)
        try await h.offer(participant: 2, count: 1)
        XCTAssertTrue(h.publisher.shouldBackpressureProducer)
        XCTAssertEqual(try h.publisher.nextLivePublicationWake(now: 0), Task19.second)
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: Task19.second), .published)
        XCTAssertFalse(h.publisher.shouldBackpressureProducer,
            "Consuming one common pending segment must release the bounded producer wait")
    }

    func testLiveGateFollowsVaryingRealSegmentDurationsAcrossOneBurst() async throws {
        let durations = [4, 4, 4, 4, 4, 4, 4, 2, 1, 3].map { Task19.time(Int64($0)) }
        let clock = ManualPlaybackClock(90 * UInt64(Task19.second))
        let timing = try HLSNaturalEndPublicationClock.make(
            clock: clock, usesAbsoluteMonotonicTime: true)
        let h = try await Task19Harness(publicationDeadlineNanoseconds: 20 * Task19.second,
            initialWindowMinimumSeconds: 3, publicationClock: timing,
            plannedSegmentDurations: durations)
        defer { h.publisher.close(); timing.stopWaiting() }
        let origin = Int64(clock.nowNanoseconds)
        try await h.offerBoth(count: 6, now: origin)
        XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences, Array(0...5))
        let initialTargets = try XCTUnwrap(h.publisher.visible).media.mapValues { playlist in
            playlist.text.split(separator: "\n").first { $0.hasPrefix("#EXT-X-TARGETDURATION:") }
        }
        try await h.offerBoth(count: 4, now: origin)
        XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 4)
        var elapsed: Int64 = 0
        for (offset, seconds) in [4, 2, 1, 3].enumerated() {
            elapsed += Int64(seconds) * Task19.second
            XCTAssertEqual(try h.publisher.nextLivePublicationWake(now: Int64(clock.nowNanoseconds)), origin + elapsed)
            clock.set(UInt64(origin + elapsed - 1))
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket,
                now: timing.now().logical), .waiting)
            XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, UInt64(5 + offset))
            clock.advance(nanoseconds: 1)
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket,
                now: timing.now().logical), .published)
            XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, UInt64(6 + offset))
            let visible = try XCTUnwrap(h.publisher.visible)
            XCTAssertTrue(visible.media.values.allSatisfy { (6...7).contains($0.logicalSequences.count) })
            XCTAssertEqual(visible.media.mapValues { playlist in
                playlist.text.split(separator: "\n").first { $0.hasPrefix("#EXT-X-TARGETDURATION:") }
            }, initialTargets, "A live playlist target is immutable across sliding windows")
            XCTAssertFalse(visible.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
        }
        XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 0)
    }

    func testLiveClockCoalescesCapacitySignalAcrossRearmWithoutInlineReentry() throws {
        let clock = Task19HeldPublicationClock()
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock, usesAbsoluteMonotonicTime: true)
        let calls = Task19Counter()
        timing.installLiveWakeHandler { calls.add() }
        defer { timing.stopWaiting(); clock.timer.releaseHandler() }
        timing.consumeSignal()
        timing.signal() // store capacity changed after graph inspected its state.
        timing.scheduleLiveWake(until: 500)
        XCTAssertEqual(clock.timer.deadline, 100,
            "Installing a later media gate must not discard an already pending capacity wake")
        XCTAssertEqual(calls.value, 0, "Store-lock signals must never synchronously re-enter graph")
        let delivery = try XCTUnwrap(clock.timer.captureHandler())
        delivery()
        XCTAssertEqual(calls.value, 1)
        timing.consumeSignal()
        timing.scheduleLiveWake(until: 500)
        clock.set(499)
        delivery()
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(clock.timer.deadline, 500)
        clock.set(500)
        delivery()
        XCTAssertEqual(calls.value, 2)
        timing.removeLiveWakeHandler()
        clock.set(900)
        delivery()
        XCTAssertEqual(calls.value, 2, "An old physical delivery cannot revive a retired live handler")
        XCTAssertNil(clock.timer.deadline)
    }

    func testLiveClockHandsItsOnlyTimerToNaturalEndAndRejectsLateLiveDelivery() async throws {
        let clock = Task19HeldPublicationClock()
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let liveCalls = Task19Counter()
        timing.installLiveWakeHandler { liveCalls.add() }
        timing.scheduleLiveWake(until: 200)
        let oldDelivery = try XCTUnwrap(clock.timer.captureHandler())
        timing.removeLiveWakeHandler()
        timing.consumeSignal()
        let task = Task { try await timing.wait(until: 300) }
        defer { task.cancel(); timing.stopWaiting(); clock.timer.releaseHandler() }
        await assertNaturalEndEventually { clock.timer.deadline == 300 }
        clock.set(200)
        oldDelivery()
        XCTAssertEqual(liveCalls.value, 0)
        XCTAssertEqual(clock.timer.deadline, 300)
        clock.set(300)
        oldDelivery()
        try await task.value
        XCTAssertEqual(liveCalls.value, 0)
        timing.stopWaiting()
        oldDelivery()
        XCTAssertEqual(liveCalls.value, 0)
        XCTAssertNil(clock.timer.deadline)
    }

    func testLiveCapacityReleaseUsesPublicationClockInsteadOfHTTPStoreUptime() async throws {
        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let h = try await Task19Harness(audioCount: 3, publicationClock: timing)
        defer { h.publisher.close() }
        try await h.initial()
        let pinned = try (1...4).map {
            try XCTUnwrap(h.store.acquireSnapshot(participantID: UInt64($0), now: 0))
        }
        try await h.offerBoth(count: 1)
        clock.set(100 + UInt64(Task19.second))
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: Task19.second), .published)
        try await h.offerBoth(count: 1, now: Task19.second)
        clock.set(100 + 2 * UInt64(Task19.second))
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 2 * Task19.second), .waiting)
        XCTAssertEqual(h.store.capacityWaiterCount, 1)
        // Production HTTP releases use host uptime. A capacity wake must re-read
        // the injected publication clock rather than expire its still-valid ticket
        // against an unrelated store timestamp.
        for lease in pinned {
            h.store.release(lease, completedAt: nil, now: 4_000_000_000_000)
        }
        await assertNaturalEndEventually { h.publisher.visible?.publicationSequence == 3 }
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 3,
            "Ordinary live capacity release must publish a valid pending segment without another callback")
        XCTAssertEqual(h.publisher.ticket.previousPublishInstant, 2 * Task19.second)
        XCTAssertEqual(h.store.capacityWaiterCount, 0)
        XCTAssertFalse(h.publisher.visible!.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
    }

    func testNaturalEndCapacityWakeUsesOneSlotAndCommitAnchorIncludesOrdinaryWake() async throws {
        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let h = try await Task19Harness(audioCount: 3, terminalLogicalSequence: 8, publicationClock: timing)
        try await h.initial()
        let old = try (1...4).map { try XCTUnwrap(h.store.acquireSnapshot(participantID: UInt64($0), now: 0)) }
        try await h.offerBoth(count: 1)
        clock.set(100 + UInt64(Task19.second))
        _ = try h.publisher.publish(ticket: h.publisher.ticket, now: Task19.second)
        try await h.offerBoth(count: 1, now: Task19.second)
        clock.set(100 + 2 * UInt64(Task19.second))
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 2 * Task19.second), .waiting)
        XCTAssertEqual(h.store.capacityWaiterCount, 1)
        for lease in old { h.store.release(lease, completedAt: nil, now: 2 * Task19.second) }
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 3,
            "The ordinary capacity callback must still publish without an external retry")
        let pinned = try (1...4).map { try XCTUnwrap(h.store.acquireSnapshot(participantID: UInt64($0), now: 2 * Task19.second)) }
        try await h.offerBoth(count: 1, now: 2 * Task19.second)
        let task = Task { try await h.publisher.drainNaturalEnd() }
        defer { task.cancel(); h.publisher.close() }
        await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
        clock.set(100 + 3 * UInt64(Task19.second) - 1)
        clock.fireDeadlineTimerEarly()
        await Task.yield()
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 3,
            "The auto-publication at logical 2s must own the new monotonic anchor")
        clock.set(100 + 3 * UInt64(Task19.second))
        let result = try await task.value
        XCTAssertEqual(result, .endListPublished)
        XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, 8)
        for lease in pinned { h.store.release(lease, completedAt: nil, now: 3 * Task19.second) }
    }

    func testNaturalEndCapacityReleaseDeadlineAndCancellationKeepOneOwnedWait() async throws {
        for outcome in 0..<3 {
            let clock = ManualPlaybackClock(100)
            let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
            let h = try await Task19Harness(audioCount: 3, terminalLogicalSequence: 8, publicationClock: timing)
            try await h.initial()
            let old = try (1...4).map { try XCTUnwrap(h.store.acquireSnapshot(participantID: UInt64($0), now: 0)) }
            try await h.offerBoth(count: 1)
            clock.set(100 + UInt64(Task19.second))
            _ = try h.publisher.publish(ticket: h.publisher.ticket, now: Task19.second)
            try await h.offerBoth(count: 2, now: Task19.second)
            let finished = Task19Counter()
            let task = Task { let result = try await h.publisher.drainNaturalEnd(); finished.add(); return result }
            defer { task.cancel(); h.publisher.close() }
            await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
            clock.set(100 + 2 * UInt64(Task19.second))
            await assertNaturalEndEventually { h.store.capacityWaiterCount == 1 }
            XCTAssertEqual(h.publisher.visible?.publicationSequence, 2)
            XCTAssertEqual(h.publisher.ticket.absoluteDeadline, 4 * Task19.second)
            XCTAssertEqual(finished.value, 0)
            if outcome == 1 { clock.set(100 + 4 * UInt64(Task19.second) + 1) }
            if outcome == 2 { task.cancel() }
            if outcome == 0 {
                for lease in old.dropLast() {
                    h.store.release(lease, completedAt: nil, now: 90_000 * Task19.second)
                    XCTAssertEqual(h.publisher.visible?.publicationSequence, 2)
                    XCTAssertEqual(h.store.capacityWaiterCount, 1)
                }
                h.store.release(old.last!, completedAt: nil, now: 90_000 * Task19.second)
                await assertNaturalEndEventually { h.publisher.visible?.publicationSequence == 3 }
                XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, 7)
                XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 1)
                XCTAssertEqual(finished.value, 0)
                await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
                clock.set(100 + 3 * UInt64(Task19.second))
                let result = try await task.value
                XCTAssertEqual(result, .endListPublished)
                XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, 8)
            } else {
                do { _ = try await task.value; XCTFail("Blocked terminal publication must not complete") }
                catch {
                    if outcome == 1 { XCTAssertEqual(error as? HLSPublicationFailure, .deadlineExceeded) }
                    else { XCTAssertTrue(error is CancellationError) }
                }
                for lease in old { h.store.release(lease, completedAt: nil, now: 4 * Task19.second + 1) }
                XCTAssertEqual(h.publisher.visible?.publicationSequence, 2,
                    "A late capacity release must not resurrect the cancelled finish runner")
            }
            XCTAssertEqual(h.store.capacityWaiterCount, 0)
            XCTAssertFalse(clock.hasScheduledDeadlineTimer)
        }
    }

    func testNaturalEndShortPrefixIsExplicitlyIncompleteAndEndListOnlyUsesTheGate() async throws {
        let shortClock = ManualPlaybackClock(100)
        let shortTiming = try HLSNaturalEndPublicationClock.make(clock: shortClock)
        let short = try await Task19Harness(terminalLogicalSequence: 1, publicationClock: shortTiming)
        try await short.offerBoth(count: 2)
        let shortResult = try await short.publisher.drainNaturalEnd()
        XCTAssertEqual(shortResult, .insufficientInitialCoverage)
        XCTAssertNil(short.publisher.visible,
            "Real writer EOF below initial coverage cannot claim a playable prefix or ENDLIST")
        XCTAssertFalse(shortClock.hasScheduledDeadlineTimer)
        short.publisher.close()

        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let h = try await Task19Harness(terminalLogicalSequence: 5, publicationClock: timing)
        try await h.initial()
        let task = Task { try await h.publisher.drainNaturalEnd() }
        defer { task.cancel(); h.publisher.close() }
        await assertNaturalEndEventually { clock.hasScheduledDeadlineTimer }
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
        XCTAssertFalse(h.publisher.visible!.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
        clock.set(100 + UInt64(Task19.second))
        let result = try await task.value
        XCTAssertEqual(result, .endListPublished)
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 2)
        XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences.last, 5)
        XCTAssertTrue(h.publisher.visible!.media.values.allSatisfy { $0.text.contains("#EXT-X-ENDLIST") })
        XCTAssertThrowsError(try h.publisher.publish(ticket: h.publisher.ticket, now: 2 * Task19.second, naturalEnd: true))
    }

    func testNaturalEndAnchorStartsAtCompletedCommitAndRejectsClockFaultInsideCommit() throws {
        let clock = ManualPlaybackClock(100)
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        let prepared = try timing.prepareCommit(logical: Task19.second)
        clock.set(200)
        timing.didCommit(prepared)
        clock.set(250)
        XCTAssertEqual(try timing.now().logical, Task19.second + 50,
            "Time spent committing must not let the next gate become visible early")
        let next = try timing.prepareCommit(logical: 2 * Task19.second)
        clock.set(249)
        timing.didCommit(next)
        clock.set(300)
        XCTAssertThrowsError(try timing.now()) { error in
            XCTAssertEqual(error as? HLSPublicationFailure, .arithmeticOverflow,
                "Returning past the old timestamp cannot erase a clock fault during commit")
        }
        timing.stopWaiting()
    }

    func testNaturalEndClockChargeSurvivesCancelledTimerHandlerUntilPhysicalRelease() throws {
        let application = PlaybackApplicationChargeLedger()
        let ledger = PlaybackResourceContextLedger(applicationLedger: application)
        let clock = Task19HeldPublicationClock()
        var timing: HLSNaturalEndPublicationClock? = try HLSNaturalEndPublicationClock.make(clock: clock, ledger: ledger)
        let weakTiming = Task19WeakPublicationClock(try XCTUnwrap(timing))
        XCTAssertEqual(ledger.chargedBytes, HLSNaturalEndPublicationClock.reservationBytes)
        timing?.stopWaiting()
        timing = nil
        XCTAssertNil(weakTiming.value, "The source handler must not strongly retain its owner")
        XCTAssertTrue(clock.timer.cancelled)
        XCTAssertEqual(ledger.chargedBytes, HLSNaturalEndPublicationClock.reservationBytes,
            "Cancellation does not retire the physically held callback capture")
        clock.timer.releaseHandler()
        XCTAssertEqual(ledger.chargedBytes, 0)
        XCTAssertEqual(application.chargedBytes, 0)
    }

    func testNaturalEndClockAccountsRealObjectsAndReleasesOnlyItsOwnedReservation() async throws {
        let application = PlaybackApplicationChargeLedger()
        let ledger = PlaybackResourceContextLedger(applicationLedger: application)
        let other = try ledger.reserve(allocationIdentity: .stable(UUID()), bytes: 17)
        var timing: HLSNaturalEndPublicationClock? = try HLSNaturalEndPublicationClock.make(ledger: ledger)
        let weakTiming = Task19WeakPublicationClock(try XCTUnwrap(timing))
        let measured = try XCTUnwrap(timing).knownAllocationUpperBoundBytes
        print("HLS_EOF_CLOCK_ALLOCATION measuredObjectsPlusFixedABI=\(measured) reserved=\(HLSNaturalEndPublicationClock.reservationBytes) nativeSourceAllowance=128")
        XCTAssertGreaterThan(measured, 0)
        XCTAssertLessThanOrEqual(measured, HLSNaturalEndPublicationClock.reservationBytes)
        XCTAssertEqual(ledger.chargedBytes, HLSNaturalEndPublicationClock.reservationBytes + 17)
        XCTAssertEqual(application.chargedBytes, ledger.chargedBytes)
        timing?.stopWaiting()
        timing = nil
        await assertNaturalEndEventually { weakTiming.value == nil && ledger.chargedBytes == 17 }
        XCTAssertEqual(application.chargedBytes, 17)
        ledger.release(other)
        XCTAssertEqual(application.chargedBytes, 0)
    }

    func testNaturalEndWaitKeepsSignalBeforeInstallAndRejectsOldTimerAfterRearm() async throws {
        let clock = Task19HeldPublicationClock()
        let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
        timing.consumeSignal()
        timing.signal() // capacity changes after state read, before continuation installation.
        try await timing.wait(until: 200)
        XCTAssertNil(clock.timer.deadline)

        let first = Task { try await timing.wait(until: 200) }
        await assertNaturalEndEventually { clock.timer.deadline == 200 }
        let oldDelivery = try XCTUnwrap(clock.timer.captureHandler())
        timing.signal()
        try await first.value
        timing.consumeSignal()
        let completions = Task19Counter()
        let second = Task { try await timing.wait(until: 300); completions.add() }
        await assertNaturalEndEventually { clock.timer.deadline == 300 }
        clock.set(200)
        oldDelivery()
        XCTAssertEqual(completions.value, 0)
        XCTAssertEqual(clock.timer.deadline, 300,
            "A callback from the previous schedule must preserve the current later deadline")
        clock.set(300)
        oldDelivery()
        try await second.value
        XCTAssertEqual(completions.value, 1)
        timing.stopWaiting()
        do { try await timing.wait(until: 400); XCTFail("A retired wait owner cannot be reused") }
        catch { XCTAssertEqual(error as? HLSPublicationFailure, .closed) }
        XCTAssertThrowsError(try timing.now()) { error in
            XCTAssertEqual(error as? HLSPublicationFailure, .closed)
        }
        clock.timer.releaseHandler()
    }

    func testNaturalEndClockRejectsBackwardsTimeAndOverflowWithoutPublishing() async throws {
        for backwards in [true, false] {
            let origin: UInt64 = backwards ? 100 : UInt64.max - 10
            let clock = ManualPlaybackClock(origin)
            let timing = try HLSNaturalEndPublicationClock.make(clock: clock)
            let h = try await Task19Harness(terminalLogicalSequence: 6, publicationClock: timing)
            try await h.initial()
            try await h.offerBoth(count: 1)
            if backwards { clock.set(99) }
            do { _ = try await h.publisher.drainNaturalEnd(); XCTFail("An invalid clock must not authorize publication") }
            catch { XCTAssertEqual(error as? HLSPublicationFailure, .arithmeticOverflow) }
            XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
            XCTAssertEqual(h.store.capacityWaiterCount, 0)
            h.publisher.close()
        }
    }

    private func assertNaturalEndEventually(
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while !condition(), DispatchTime.now().uptimeNanoseconds < deadline { await Task.yield() }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testSteadyEarliestDeadlineAndStaleTimerBoundaries() async throws {
        for instant: Int64 in [999_999_999, 1_000_000_000, 2_999_999_999, 3_000_000_000, 3_000_000_001] {
            let h = try await Task19Harness()
            try await h.initial()
            let old = h.publisher.ticket
            try await h.offerBoth(count: 1)
            if instant < 1_000_000_000 {
                XCTAssertEqual(try h.publisher.publish(ticket: old, now: instant), .waiting)
                XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
            } else if instant <= 3_000_000_000 {
                XCTAssertEqual(try h.publisher.publish(ticket: old, now: instant), .published)
                XCTAssertEqual(h.publisher.visible?.publicationSequence, 2)
                XCTAssertThrowsError(try h.publisher.publish(ticket: old, now: instant))
                XCTAssertThrowsError(try h.publisher.deadline(ticket: old, now: 3_000_000_001))
                XCTAssertFalse(h.publisher.isClosed)
            } else {
                XCTAssertThrowsError(try h.publisher.publish(ticket: old, now: instant))
                XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
            }
        }
        for instant: Int64 in [2_999_999_999, 3_000_000_000, 3_000_000_001] {
            let h = try await Task19Harness()
            try await h.initial()
            try await h.offer(participant: 1, count: 1)
            if instant < 3_000_000_000 {
                XCTAssertEqual(try h.publisher.deadline(ticket: h.publisher.ticket, now: instant), .waiting)
            } else {
                XCTAssertThrowsError(try h.publisher.deadline(ticket: h.publisher.ticket, now: instant))
                XCTAssertTrue(h.publisher.isClosed)
            }
        }
        let twoSeconds = try await Task19Harness(audioDuration: Task19.time(2), videoDuration: Task19.time(2))
        try await twoSeconds.initial()
        try await twoSeconds.offerBoth(count: 1)
        XCTAssertEqual(try twoSeconds.publisher.publish(ticket: twoSeconds.publisher.ticket, now: 1_999_999_999), .waiting)
        XCTAssertEqual(try twoSeconds.publisher.publish(ticket: twoSeconds.publisher.ticket, now: 2_000_000_000), .published)
    }

    func testBacklogFourEightAndOneSegmentPerTransaction() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        try await h.offerBoth(count: 3)
        XCTAssertFalse(h.publisher.shouldBackpressure)
        try await h.offerBoth(count: 1)
        XCTAssertTrue(h.publisher.shouldBackpressure)
        try await h.offerBoth(count: 4)
        XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 8)
        await assertTask19ThrowsError(try await h.offer(participant: 1, count: 1))
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 1)
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 1_000_000_000), .published)
        XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 7)
        XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences, Array(1...6))
    }

    func testCASRevalidatesFullVectorAndConcurrentCommitHasOneWinner() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        try await h.offerBoth(count: 1)
        let ticket = h.publisher.ticket
        var stale = ticket
        stale.participantVector[0].expectedPreviousSnapshotVersion = 0
        XCTAssertThrowsError(try h.publisher.publish(ticket: stale, now: 1_000_000_000))
        stale = ticket
        stale.participantVector[1].expectedLogicalSequence = 99
        XCTAssertThrowsError(try h.publisher.publish(ticket: stale, now: 1_000_000_000))
        let wins = Task19Counter()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            if (try? h.publisher.publish(ticket: ticket, now: 1_000_000_000)) == .published { wins.add() }
        }
        XCTAssertEqual(wins.value, 1)
        XCTAssertEqual(h.publisher.visible?.publicationSequence, 2)
    }

    func testParticipantRetirementFencesBeforeStopMigratesSurvivorAndKeepsDeadline() async throws {
        let h = try await Task19Harness(audioOnly: true, audioCount: 2)
        try await h.initial()
        try await h.offer(participant: 2, count: 1)
        let old = h.publisher.ticket
        let late = try await h.tracks[3]!.next()
        let reconfiguration = try h.publisher.reconfigure(retiring: [3], ticket: old)
        XCTAssertEqual(reconfiguration.retiredParticipantIDs, [3])
        XCTAssertTrue(h.publisher.isRetirementFenced(participantID: 3))
        let stopped = Task19Counter()
        h.publisher.confirmRetirement(reconfiguration) {
            XCTAssertTrue(h.publisher.isRetirementFenced(participantID: 3))
            h.tracks[3]!.stopWriter()
            stopped.add()
        }
        XCTAssertEqual(stopped.value, 1)
        XCTAssertEqual(h.publisher.ticket.absoluteDeadline, 3_000_000_000)
        XCTAssertThrowsError(try h.publisher.publish(ticket: old, now: 1_000_000_000))
        let beforeRelease = late.relay.usage.unpublishedLogicalSegmentCount
        XCTAssertEqual(beforeRelease, 2, "同一 relay 还持有 waiting 中准确的前一段")
        XCTAssertEqual(try h.publisher.offer(late.object, receipt: late.receipt, relay: late.relay, ticket: old, now: 1_000_000_000), .releasedOnly)
        XCTAssertEqual(late.relay.usage.unpublishedLogicalSegmentCount, beforeRelease - 1)
        let earlier = try h.takeWaiting(participant: 3)
        XCTAssertEqual(try h.publisher.offer(earlier.object, receipt: earlier.receipt, relay: earlier.relay,
            ticket: old, now: 1_000_000_000), .releasedOnly)
        XCTAssertEqual(earlier.relay.usage.unpublishedLogicalSegmentCount, 0)
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 1_000_000_000), .published)
        XCTAssertEqual(h.publisher.visible?.media.count, 1)
        _ = try h.publisher.reconfigure(retiring: [2], ticket: h.publisher.ticket)
        XCTAssertTrue(h.publisher.isClosed)
    }

    func testDiscontinuityReplacesAllMapsAtomicallyAndKeepsItemDeclaration() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        let oldMaster = h.publisher.visible?.master?.raw
        let oldTicket = h.publisher.ticket
        try await h.beginEpoch(2)
        XCTAssertEqual(h.publisher.ticket.absoluteDeadline, oldTicket.absoluteDeadline)
        XCTAssertThrowsError(try h.publisher.publish(ticket: oldTicket, now: 1_000_000_000))
        try await h.offer(participant: 1, count: 1)
        XCTAssertEqual(h.publisher.visible?.media[1]?.text.components(separatedBy: "#EXT-X-DISCONTINUITY\n").count, 1)
        try await h.offer(participant: 2, count: 1)
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 1_000_000_000), .published)
        for snapshot in h.publisher.visible!.media.values {
            XCTAssertTrue(snapshot.text.contains("#EXT-X-DISCONTINUITY\n#EXT-X-MAP:"))
            XCTAssertTrue(snapshot.text.contains("/2/"))
        }
        XCTAssertEqual(h.publisher.visible?.master?.raw, oldMaster)
    }

    func testNaturalEOFLastSegmentOrUniqueEndOnlyObeysGateAndTeardownDoesNotEnd() async throws {
        for withSegment in [true, false] {
            let h = try await Task19Harness(terminalLogicalSequence: withSegment ? 6 : 5)
            try await h.initial()
            XCTAssertTrue(h.publisher.visible!.media.values.allSatisfy { !$0.isFinal })
            if withSegment { try await h.offerBoth(count: 1) }
            XCTAssertNotNil(h.tracks[2]?.endpointAuthority)
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 999_999_999, naturalEnd: true), .waiting)
            XCTAssertTrue(h.publisher.visible!.media.values.allSatisfy { !$0.isFinal },
                "Knowing EOF before the publication gate does not commit finality")
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 1_000_000_000, naturalEnd: true), .published)
            XCTAssertTrue(h.publisher.visible!.media.values.allSatisfy { $0.isFinal })
            for id in h.tracks.keys {
                let lease = try XCTUnwrap(h.store.acquireSnapshot(participantID: id, now: Task19.second))
                XCTAssertEqual(lease.snapshot?.isFinal, true)
                XCTAssertEqual(lease.snapshot?.effectivePlaybackHorizon,
                               h.publisher.visible?.media[id]?.effectivePlaybackHorizon)
                h.store.release(lease, completedAt: nil, now: Task19.second)
            }
            XCTAssertTrue(h.publisher.visible!.media.values.allSatisfy { $0.text.hasSuffix("#EXT-X-ENDLIST\n") })
            XCTAssertThrowsError(try h.publisher.publish(ticket: h.publisher.ticket, now: 2_000_000_000, naturalEnd: true))
        }
        let h = try await Task19Harness()
        try await h.initial()
        let bytes = h.publisher.visible!.media[1]!.raw
        h.publisher.close()
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("ENDLIST"))
    }

    func testStaleFinalPublicationDoesNotPromoteCommittedPrefix() async throws {
        let h = try await Task19Harness(terminalLogicalSequence: 7)
        try await h.initial()
        let prefix = try XCTUnwrap(h.publisher.visible)
        let stale = h.publisher.ticket
        try await h.offerBoth(count: 1)
        XCTAssertEqual(try h.publisher.publish(ticket: stale, now: Task19.second), .published)
        try await h.offerBoth(count: 1, now: Task19.second)
        XCTAssertThrowsError(try h.publisher.publish(ticket: stale,
            now: 2 * Task19.second, naturalEnd: true))
        XCTAssertTrue(h.publisher.visible!.media.values.allSatisfy { !$0.isFinal })
        XCTAssertGreaterThan(h.publisher.visible!.publicationSequence, prefix.publicationSequence)
        for track in h.tracks.values {
            XCTAssertNil(h.store.currentFinalPublication(matching: track.binding))
        }
    }

    func testOfflinePublicationBudgetKeepsTicketValidAfterRealtimeDeadline() async throws {
        let h = try await Task19Harness(publicationDeadlineNanoseconds: 120_000_000_000)
        try await h.initial()

        XCTAssertEqual(h.publisher.ticket.absoluteDeadline, 120_000_000_000)
        XCTAssertEqual(
            try h.publisher.publish(
                ticket: h.publisher.ticket,
                now: 90_000_000_000),
            .waiting)
        XCTAssertThrowsError(
            try h.publisher.publish(
                ticket: h.publisher.ticket,
                now: 120_000_000_001)) { error in
            XCTAssertEqual(error as? HLSPublicationFailure, .deadlineExceeded)
        }
    }

    func testAudioProgramDateTimeTracksSuccessiveAcceptedAccessUnitStarts() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        let snapshot = try XCTUnwrap(h.publisher.visible)
        let audio = try XCTUnwrap(snapshot.coverage.participants.first { $0.participantID == 2 })
        XCTAssertEqual(snapshot.coverage.logicalSequences, Array(0...5))
        XCTAssertEqual(Array(audio.ranges.prefix(4).map(\.start)),
            [0, 48_128, 96_256, 144_384].map { Task19.time(Int64($0), 48_000) })
        let mapping = try XCTUnwrap(snapshot.aacTimelineMappings[2])
        XCTAssertEqual(mapping.writtenPhysicalBase, mapping.writtenEffectiveBase,
            "This regression uses the existing zero-prime fixture")

        // RFC 8216 section 4.3.2.6 associates PDT with the first media timestamp.
        // The real audio receipts diverge from the 1/2/3-second video cuts.
        for id: UInt64 in [1, 2] {
            let starts = try Task19ProgramDateTimeChecks.acceptedStarts(snapshot, participantID: id)
            try Task19ProgramDateTimeChecks.assertDates(snapshot, participantID: id, starts: starts)
        }
    }

    func testAudioProgramDateTimeKeepsAcceptedStartsAsTheWindowSlides() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        let initial = try XCTUnwrap(h.publisher.visible)
        var starts = try Task19ProgramDateTimeChecks.acceptedStarts(initial, participantID: 2)
        var previousDates = try Task19ProgramDateTimeChecks.dates(try XCTUnwrap(initial.media[2]))
        for index in 1...8 {
            try await h.offerBoth(count: 1, now: Int64(index - 1) * Task19.second)
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket,
                now: Int64(index) * Task19.second), .published)
            let snapshot = try XCTUnwrap(h.publisher.visible)
            starts.merge(try Task19ProgramDateTimeChecks.acceptedStarts(snapshot, participantID: 2)) {
                original, _ in original
            }
            let dates = try Task19ProgramDateTimeChecks.dates(try XCTUnwrap(snapshot.media[2]))
            for (sequence, previous) in previousDates where dates[sequence] != nil {
                XCTAssertEqual(dates[sequence], previous,
                    "Sliding must not change a retained segment's date: sequence \(sequence)")
            }
            try Task19ProgramDateTimeChecks.assertDates(snapshot, participantID: 2, starts: starts)
            previousDates = dates
        }
        let final = try XCTUnwrap(h.publisher.visible)
        XCTAssertGreaterThan(try XCTUnwrap(final.coverage.publishedWindow.first), 0)
        XCTAssertEqual(final.coverage.publishedWindow.count, 6,
            "This final six-segment tail satisfies the existing duration gate")
    }

    func testAudioProgramDateTimePreservesOldEpochCoordinatesAfterWriterReplacement() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        let initial = try XCTUnwrap(h.publisher.visible)
        let oldMapping = try XCTUnwrap(initial.aacTimelineMappings[2])
        let oldDates = try Task19ProgramDateTimeChecks.dates(try XCTUnwrap(initial.media[2]))
        var starts = try Task19ProgramDateTimeChecks.acceptedStarts(initial, participantID: 2)
        try await h.beginEpoch(2)
        try await h.offerBoth(count: 1)
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: Task19.second), .published)

        let mixed = try XCTUnwrap(h.publisher.visible)
        let audio = try XCTUnwrap(mixed.media[2])
        XCTAssertEqual(Set(audio.resources.map(\.mediaEpoch)), Set([UInt64(1), 2]))
        XCTAssertTrue(audio.text.contains("#EXT-X-DISCONTINUITY\n#EXT-X-MAP:"))
        let newMapping = try XCTUnwrap(mixed.aacTimelineMappings[2])
        XCTAssertNotEqual(newMapping.binding.writerIdentity, oldMapping.binding.writerIdentity)
        XCTAssertNotEqual(newMapping.inputPhysicalBase, oldMapping.inputPhysicalBase)
        XCTAssertEqual(mixed.coverage.anchor, initial.coverage.anchor)
        starts.merge(try Task19ProgramDateTimeChecks.acceptedStarts(mixed, participantID: 2)) {
            original, _ in original
        }
        let dates = try Task19ProgramDateTimeChecks.dates(audio)
        let retainedOldSegments = audio.resources.filter { $0.mediaEpoch == 1 }
        XCTAssertFalse(retainedOldSegments.isEmpty)
        for resource in retainedOldSegments {
            XCTAssertEqual(dates[resource.logicalSequence], try XCTUnwrap(oldDates[resource.logicalSequence]),
                "Replacing the active writer must preserve each old segment's original date")
        }
        try Task19ProgramDateTimeChecks.assertDates(mixed, participantID: 2, starts: starts)
    }

    func testFrozenDeclarationsAndPDTStayStableAcrossSlidingAndNewItemChangesURI() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        let master = h.publisher.visible!.master!
        for index in 1...8 {
            try await h.offerBoth(count: 1, now: Int64(index - 1) * Task19.second)
            _ = try h.publisher.publish(ticket: h.publisher.ticket, now: Int64(index) * Task19.second)
            XCTAssertEqual(h.publisher.visible?.master?.raw, master.raw)
            XCTAssertEqual(h.publisher.visible?.master?.gzip, master.gzip)
        }
        let texts = h.publisher.visible!.media.values.map(\.text)
        XCTAssertTrue(texts.allSatisfy { $0.contains("#EXT-X-PROGRAM-DATE-TIME:2026-09-09T00:00:08.000Z") })
        var item = try Task19.declaration()
        item.itemGeneration = 20
        XCTAssertNotEqual(try HLSPlaylistSerializer.master(item)?.raw, master.raw)
        XCTAssertTrue(try HLSPlaylistSerializer.master(item)!.text.contains("/20/video/index.m3u8"))
    }

    func testNaturalEndAACRequiresExactWriterEndpointAuthorityAndCommonBoundary() async throws {
        let harness = try await Task19Harness(audioOnly: true)
        try await harness.initial()
        XCTAssertEqual(harness.publisher.aacPublicationMembershipSnapshots[2]?.count, 6)
        let prior = try XCTUnwrap(harness.publisher.visible)
        try await harness.offerBoth(count: 1, now: Task19.second)
        XCTAssertEqual(harness.publisher.aacPublicationMembershipSnapshots[2]?.count, 7)
        XCTAssertEqual(harness.publisher.aacPublicationMembershipSnapshots[2]?.pendingCount, 0)

        XCTAssertThrowsError(try harness.publisher.publish(
            ticket: harness.publisher.ticket,
            now: 2 * Task19.second,
            naturalEnd: true
        ), "natural-end AAC 在发布前必须消费 Task17 endpoint authority 并核准共同边界")
        XCTAssertEqual(harness.publisher.visible?.publicationSequence,
                       prior.publicationSequence,
                       "缺少 endpoint authority 时不得推进 ENDLIST publication")
    }
}
