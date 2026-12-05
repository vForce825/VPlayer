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

final class HLSPlaylistSerializerAndCoverageTests: XCTestCase {
    func testCandidateEnvelopeOwnBoundaryIgnoresPublicLargerAndSmaller() async throws {
        for publicEnvelope: UInt64 in [1, 1_000_000] {
            for delta: Int64 in [-1, 0, 1] {
                let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
                let track = try await Task19Track(id: 2, mediaType: .audio, item: 20, boundary: boundary)
                let packet = try await track.next()
                // 真实47个AAC AU共48128/48000秒；独立整数上取整，不调用被测bandwidth实现。
                let exactRate = (UInt64(packet.object.bytes.count) * 8 * 48_000 + 48_127) / 48_128
                var candidateDeclaration = try Task19.declaration(audioOnly: true)
                candidateDeclaration.itemGeneration = 20
                candidateDeclaration.audio[0].peakEnvelope = UInt64(Int64(exactRate) + delta)
                var publicDeclaration = candidateDeclaration
                publicDeclaration.itemGeneration = 19
                publicDeclaration.audio[0].peakEnvelope = publicEnvelope
                let store = SealedMediaStore(token: Task19.token, itemGeneration: 19)
                let candidate = try store.registerAudioCandidate(initialization: track.initialization,
                    proof: track.proof, declaration: candidateDeclaration)
                let publisher = try HLSPublicationCoordinator(store: store,
                    participants: [.init(initialization: track.initialization, proof: track.proof, relay: track.relay,
                        candidateTicket: candidate.ticket, candidate: candidate)], declaration: publicDeclaration,
                    anchor: .init(mediaOrigin: .init(value: 0, timescale: 1), utcMilliseconds: 0))
                let before = store.usage
                if delta < 0 {
                    XCTAssertThrowsError(try publisher.offer(packet.object, receipt: packet.receipt, relay: packet.relay,
                        ticket: publisher.ticket, now: 0))
                    XCTAssertEqual(store.usage.segmentCount, before.segmentCount)
                    XCTAssertTrue(packet.relay.releaseForControl(packet.object))
                } else {
                    XCTAssertNoThrow(try publisher.offer(packet.object, receipt: packet.receipt, relay: packet.relay,
                        ticket: publisher.ticket, now: 0))
                }
                publisher.close()
            }
            let h = try await Task19Harness(audioOnly: true, publicEnvelope: publicEnvelope)
            await assertTask19NoThrow(try await h.initial())
            XCTAssertNotNil(h.publisher.visible?.media[2])
        }
    }

    func testRetiredHighWaterReleasesBothEpochsAndRejectsFutureOrWrongIdentity() async throws {
        for audioOnly in [false, true] {
            let h = try await Task19Harness(audioOnly: audioOnly, audioCount: audioOnly ? 2 : 1)
            try await h.initial()
            let epochOne = h.tracks
            let epochOneTicket = h.publisher.ticket
            try await h.beginEpoch(2)
            let epochTwo = h.tracks
            let ticket = h.publisher.ticket
            let retired = try h.publisher.reconfigure(retiring: [2], ticket: ticket).retiredParticipantIDs
            for (tracks, generationTicket) in [(epochOne, epochOneTicket), (epochTwo, ticket)] {
                for id in tracks.keys.sorted() {
                    let packet = try await tracks[id]!.next()
                    if retired.contains(id) {
                        XCTAssertEqual(try? h.publisher.offer(packet.object, receipt: packet.receipt, relay: packet.relay,
                            ticket: generationTicket, now: 0), .releasedOnly)
                        XCTAssertEqual(packet.relay.usage.unpublishedLogicalSegmentCount, 0)
                        XCTAssertThrowsError(try h.publisher.offer(packet.object, receipt: packet.receipt, relay: packet.relay,
                            ticket: generationTicket, now: 0))
                    } else { XCTAssertTrue(packet.relay.releaseForControl(packet.object)) }
                }
            }
            let original = epochTwo[2]!.binding
            let wrong: [FMP4WriterBinding] = [
                Task19.binding(id: 2, epoch: 3, item: original.itemGeneration.rawValue),
                Task19.binding(id: 2, epoch: 1, writer: 999, item: original.itemGeneration.rawValue),
                Task19.binding(id: 2, epoch: 1, item: 999),
                .init(outputLifecycleEpoch: original.outputLifecycleEpoch, itemGeneration: original.itemGeneration,
                    mediaEpoch: .init(rawValue: 1), publicationParticipantID: original.publicationParticipantID,
                    renditionIdentity: .init(rawValue: 999), writerIdentity: original.writerIdentity),
                .init(outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 999),
                    itemGeneration: original.itemGeneration, mediaEpoch: .init(rawValue: 1),
                    publicationParticipantID: original.publicationParticipantID, renditionIdentity: original.renditionIdentity,
                    writerIdentity: original.writerIdentity)
            ]
            for binding in wrong {
                let track = try await Task19Track(id: 2, mediaType: .audio, bindingOverride: binding)
                let packet = try await track.next()
                XCTAssertThrowsError(try h.publisher.offer(packet.object, receipt: packet.receipt, relay: packet.relay,
                    ticket: ticket, now: 0))
                XCTAssertEqual(packet.relay.usage.unpublishedLogicalSegmentCount, 1)
                XCTAssertTrue(packet.relay.releaseForControl(packet.object))
                XCTAssertTrue(track.relay.releaseForControl(track.initialization))
            }
        }
    }

    func testEveryVideoFrameCadenceIsVerifiedAndFailureDoesNotPoisonNextWriter() async throws {
        for index in [1, 12, 23] {
            for mutation in Task19WriterProbe.CadenceMutation.allCases {
                let probe = try await Task19WriterProbe.run(mutation: (index, mutation))
                XCTAssertNotNil(probe.failure, "整段第\(index)帧\(mutation)必须失败")
                XCTAssertTrue(probe.media.isEmpty, "不能只用第一帧签发固定帧率")
                probe.release()
                let next = try await Task19WriterProbe.run()
                XCTAssertNil(next.failure)
                XCTAssertEqual(next.media.count, 1)
                XCTAssertEqual(next.media.first?.publicationEvidence?.frameDuration, Task19.time(1, 24))
                next.release()
            }
        }
        let fractional = try await Task19WriterProbe.run(frameDuration: CMTime(value: 1_001, timescale: 30_000),
            start: CMTime(value: 1, timescale: 48_000), count: 30)
        XCTAssertNil(fractional.failure)
        XCTAssertEqual(fractional.media.first?.publicationEvidence?.frameDuration, Task19.time(1_001, 30_000))
        XCTAssertEqual(try ExactMediaTime(XCTUnwrap(fractional.media.first?.report.earliestPresentationTimeStamp)), Task19.time(1, 48_000))
        fractional.release()
        let successes = Task19Counter()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<2 {
                group.addTask {
                    do {
                        let probe = try await Task19WriterProbe.run(mutation: index == 0 ? (12, .duration) : nil)
                        if index == 1 && probe.failure == nil && probe.media.count == 1 { successes.add() }
                        if index == 0 { XCTAssertNotNil(probe.failure) }
                        probe.release()
                    } catch { XCTFail("并发 cadence fixture 失败：\(error)") }
                }
            }
        }
        XCTAssertEqual(successes.value, 1)
    }

    func testStoreRejectsSecondOwnerAndStaleVectorWithoutTakingInit() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        let duplicate = try await Task19Harness.detachedParticipants()
        XCTAssertThrowsError(try HLSPublicationCoordinator(store: h.store, participants: duplicate,
            declaration: Task19.declaration(), anchor: .init(mediaOrigin: Task19.time(0), utcMilliseconds: 0)))
        for participant in duplicate { XCTAssertTrue(participant.relay.releaseForControl(participant.initialization)) }
        let before = h.publisher.visible!.publicationSequence
        try await h.offerBoth(count: 1)
        var stale = h.publisher.ticket
        stale.participantVector[0].expectedPreviousSnapshotVersion = 0
        XCTAssertThrowsError(try h.publisher.publish(ticket: stale, now: Task19.second))
        let ticket = h.publisher.ticket
        let wins = Task19Counter()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            if (try? h.publisher.publish(ticket: ticket, now: Task19.second)) == .published { wins.add() }
        }
        XCTAssertEqual(wins.value, 1)
        XCTAssertEqual(h.publisher.visible?.publicationSequence, before + 1)
        h.publisher.close()
        XCTAssertThrowsError(try h.publisher.publish(ticket: ticket, now: 2 * Task19.second))
    }

    func testSlidingWindowKeepsInitialTargetAfterLongestSegmentLeaves() async throws {
        let h = try await Task19Harness(publicationDeadlineNanoseconds: 6 * Task19.second,
            plannedSegmentDurations: (Array(repeating: 4, count: 6) + Array(repeating: 3, count: 7))
                .map { Task19.time(Int64($0)) })
        defer { h.publisher.close() }
        try await h.offerBoth(count: 6)
        let initial = try XCTUnwrap(h.publisher.visible).media.mapValues { playlist in
            playlist.text.split(separator: "\n").first { $0.hasPrefix("#EXT-X-TARGETDURATION:") }
        }
        for index in 1...7 {
            try await h.offerBoth(count: 1, now: Int64((index - 1) * 3) * Task19.second)
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket,
                now: Int64(index * 3) * Task19.second), .published)
            XCTAssertEqual(try XCTUnwrap(h.publisher.visible).media.mapValues { playlist in
                playlist.text.split(separator: "\n").first { $0.hasPrefix("#EXT-X-TARGETDURATION:") }
            }, initial)
        }
    }

    func testLaterOverTargetSegmentCannotChangePreviouslyAdvertisedTarget() async throws {
        let h = try await Task19Harness(publicationDeadlineNanoseconds: 6 * Task19.second,
            plannedSegmentDurations: [2, 2, 2, 2, 2, 2, 3].map { Task19.time(Int64($0)) })
        defer { h.publisher.close() }
        try await h.offerBoth(count: 6)
        let previous = try XCTUnwrap(h.publisher.visible)
        XCTAssertTrue(try XCTUnwrap(previous.media[1]).text.contains("#EXT-X-TARGETDURATION:2\n"))
        try await h.offerBoth(count: 1)
        XCTAssertThrowsError(try h.publisher.publish(ticket: h.publisher.ticket, now: 3 * Task19.second)) {
            XCTAssertEqual($0 as? HLSPublicationFailure, .invalidDuration)
        }
        XCTAssertEqual(h.publisher.visible?.publicationSequence, previous.publicationSequence)
        XCTAssertEqual(h.publisher.visible?.media[1]?.raw, previous.media[1]?.raw)
        XCTAssertLessThanOrEqual(h.publisher.retainedReadinessCount, 14)
    }

    func testRejectsUnboundReportsWholeOffsetAndIllegalFirstShortWindow() async throws {
        for start in [Task19.time(100), Task19.time(-1, 48_000), Task19.time(1, 48_000)] {
            await assertTask19ThrowsError(try await Task19Harness(audioStart: start))
        }
        let unbound = try await Task19Harness.detachedParticipants()
        let store = SealedMediaStore(token: Task19.token, itemGeneration: 19)
        XCTAssertThrowsError(try HLSPublicationCoordinator(store: store, participants: unbound,
            declaration: Task19.declaration(), anchor: .init(mediaOrigin: Task19.time(0), utcMilliseconds: 0)))
        for duration in [Task19.time(599, 600), Task19.time(4, 5)] {
            try await Task19Harness.checkShortEOFAndUnregisteredWriterSplicing(duration: duration)
        }
    }

    func testFormalAUBoundsAndSteadySevenWindowKeepExactReceipts() async throws {
        for kind in [SegmentAudioAccessUnitKind.aac(sampleRate: 48_000), .ac3(sampleRate: 48_000),
                     .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536)] {
            let limit = kind.sampleRateAndCount.count
            for ticks in [-1, 0, 1, limit - 1, limit, limit + 1] {
                try Task19FormalBoundaryChecks.check(kind: kind, offsetTicks: ticks, accepted: ticks >= 0 && ticks < limit)
            }
        }
        let h = try await Task19Harness()
        try await h.initial()
        XCTAssertTrue(h.publisher.visible!.coverage.isSixSegmentWindowEligible)
        for index in 1...2 {
            try await h.offerBoth(count: 1)
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: Int64(index) * Task19.second), .published)
        }
        let coverage = h.publisher.visible!.coverage
        XCTAssertFalse(coverage.isSixSegmentWindowEligible)
        XCTAssertEqual(coverage.publishedWindow, Array(1...7))
        XCTAssertEqual(coverage.logicalSequences, Array(2...7))
        let audio = try XCTUnwrap(coverage.participants.first { $0.participantID == 2 })
        XCTAssertEqual(audio.ranges.first?.start, Task19.time(96_256, 48_000))
        XCTAssertEqual(audio.ranges.last?.end, Task19.time(384_000, 48_000))
        try Task19FormalBoundaryChecks.checkAccumulatingDrift()
        for track in h.tracks.values {
            let usage = track.sink.formalWriterProbe.snapshot
            XCTAssertEqual(usage.nativeWriterCount, 1)
            XCTAssertLessThanOrEqual(usage.liveInputCount, usage.hardInputCount)
            XCTAssertLessThanOrEqual(usage.liveInputBytes, usage.hardInputBytes)
            XCTAssertTrue(usage.isComplete)
        }
    }

    func testAudioCandidatesUseUniqueItemBundlesAndRejectTicketReplay() async throws {
        let h = try await Task19Harness(audioOnly: true, audioCount: 3)
        try await h.initial()
        let vector = h.publisher.ticket.participantVector
        XCTAssertEqual(Set(vector.map { $0.binding.itemGeneration }).count, 3)
        XCTAssertEqual(Set(vector.compactMap(\.candidateTicket)).count, 3)
        XCTAssertNil(h.publisher.visible?.master)
        for entry in vector {
            XCTAssertTrue(h.publisher.visible!.media[entry.participantID]!.text.contains("/\(entry.binding.itemGeneration.rawValue)/"))
        }
        try await Task19CandidateChecks.rejectReusedGenerationWrongTicketAndCrossBundleReceipt()
        try await Task19Harness(audioOnly: true, audioCount: 2).checkCandidatePreparationAndRejection()
    }

    func testVideoReconfigurationRetiresWholeFrozenMasterAndLateEpochIsReleaseOnly() async throws {
        for retiredID: UInt64 in [1, 2] {
            let h = try await Task19Harness()
            try await h.initial()
            let ticket = h.publisher.ticket
            let result = try h.publisher.reconfigure(retiring: [retiredID], ticket: ticket)
            XCTAssertTrue(h.publisher.isClosed, "冻结 master 改集合必须整体退休旧 item")
            XCTAssertEqual(result.retiredParticipantIDs, [1, 2])
            XCTAssertNil(try h.store.acquireMasterSnapshot(now: 0))
            for id: UInt64 in [1, 2] { XCTAssertNil(try h.store.acquireSnapshot(participantID: id, now: 0)) }
        }
        let h = try await Task19Harness()
        try await h.initial()
        let oldTicket = h.publisher.ticket
        let oldTracks = h.tracks
        try await h.beginEpoch(2)
        for id: UInt64 in [1, 2] {
            let late = try await oldTracks[id]!.next()
            XCTAssertEqual(try h.publisher.offer(late.object, receipt: late.receipt, relay: late.relay,
                ticket: oldTicket, now: 0), .releasedOnly)
            XCTAssertEqual(late.relay.usage.unpublishedLogicalSegmentCount, 0)
        }
        try await h.offerBoth(count: 1)
        XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: Task19.second), .published)
        try await Task19Harness(audioOnly: true, audioCount: 2).checkCandidateRollbackAndAtomicCommit()
    }

    func testActualFrozenFormatsAndItemLocalURIsCannotBeMisadvertised() async throws {
        for mutation in 0..<8 {
            await assertTask19ThrowsError(try await Task19Harness(declarationMutation: { declaration in
                switch mutation {
                case 0: declaration.audio[0].channels = 8
                case 1: declaration.audio[0].codec = .ac3
                case 2: declaration.audio[0].codec = .eac3
                case 3: declaration.video!.codec = "avc1.640033"
                case 4: declaration.video!.width += 1
                case 5: declaration.video!.height += 1
                case 6: declaration.video!.videoRange = "PQ"
                default: declaration.video!.frameRateMilli += 1
                }
            }).initial())
        }
        var duplicate = try Task19.declaration(audioCount: 2)
        duplicate.audio[1].renditionID = duplicate.audio[0].renditionID
        XCTAssertThrowsError(try HLSPlaylistSerializer.master(duplicate))
        try await Task19CandidateChecks.rejectOldFormatProofAndCrossBundleReceipt()
    }

    func testVideoSixWaitsForAudioAndPublishesOneAtomicVector() async throws {
        let h = try await Task19Harness()
        try await h.offer(participant: 1, count: 6)
        XCTAssertNil(h.publisher.visible)
        try await h.offer(participant: 2, count: 6)
        let visible = try XCTUnwrap(h.publisher.visible)
        XCTAssertNotNil(visible.master)
        XCTAssertEqual(visible.media.count, 2)
        XCTAssertEqual(visible.participantVector.map(\.participantID), [1, 2])
        XCTAssertEqual(h.publisher.invalidPublicationCount, 0)
        XCTAssertEqual(visible.media.mapValues { $0.logicalSequences }, [1: Array(0...5), 2: Array(0...5)])
        XCTAssertEqual(h.tracks[1]?.relay.usage.unpublishedLogicalSegmentCount, 0)
        XCTAssertEqual(h.tracks[2]?.relay.usage.unpublishedLogicalSegmentCount, 0)
    }

    func testConfiguredThreeOrFourSecondsCannotShortenALiveSixSegmentWindow() async throws {
        for preference in [3, 4] {
            let h = try await Task19Harness(initialWindowMinimumSeconds: preference)
            defer { h.publisher.close() }
            try await h.offerBoth(count: 5)
            XCTAssertNil(h.publisher.visible, "A buffer preference is not finite-source evidence")
            try await h.offer(participant: 1, count: 1)
            XCTAssertNil(h.publisher.visible, "Every participant must supply the common six segments")
            try await h.offer(participant: 2, count: 1)
            let first = try XCTUnwrap(h.publisher.visible)
            XCTAssertEqual(first.media.mapValues(\.logicalSequences), [1: Array(0...5), 2: Array(0...5)])
            XCTAssertTrue(first.coverage.isSixSegmentWindowEligible)
            XCTAssertTrue(first.media.values.allSatisfy { !$0.isFinal && !$0.text.contains("#EXT-X-ENDLIST") })
        }
    }

    func testShortConfiguredPrefixRequiresAuthenticatedEOFAndPublishesOnlyFinalPlaylist() async throws {
        for count in [3, 4, 5] {
            let preference = count == 3 ? 3 : 4
            let h = try await Task19Harness(initialWindowMinimumSeconds: preference,
                terminalLogicalSequence: UInt64(count - 1))
            defer { h.publisher.close() }
            try await h.offerBoth(count: count)
            XCTAssertNil(h.publisher.visible, "Even a terminal writer needs the explicit common EOF transaction")
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: 0, naturalEnd: true), .published)
            let final = try XCTUnwrap(h.publisher.visible)
            XCTAssertEqual(final.media.mapValues(\.logicalSequences),
                [1: Array(0..<UInt64(count)), 2: Array(0..<UInt64(count))])
            XCTAssertTrue(final.media.values.allSatisfy { $0.isFinal && $0.text.contains("#EXT-X-ENDLIST") })
            XCTAssertFalse(final.coverage.isSixSegmentWindowEligible)
        }
        let unfinished = try await Task19Harness(initialWindowMinimumSeconds: 3)
        defer { unfinished.publisher.close() }
        try await unfinished.offerBoth(count: 3)
        XCTAssertThrowsError(try unfinished.publisher.publish(ticket: unfinished.publisher.ticket, now: 0, naturalEnd: true))
        XCTAssertNil(unfinished.publisher.visible, "A caller boolean cannot replace terminal writer authority")
    }

    func testSixSecondGOPRetainsSixSegmentsAndBoundedReadinessAsWindowSlides() async throws {
        let durations = Array(repeating: Task19.time(6), count: 18)
        let h = try await Task19Harness(publicationDeadlineNanoseconds: 12 * Task19.second,
            initialWindowMinimumSeconds: 3, plannedSegmentDurations: durations)
        defer { h.publisher.close() }
        try await h.offerBoth(count: 5)
        XCTAssertNil(h.publisher.visible, "Thirty seconds in five segments does not satisfy the live six-segment contract")
        try await h.offerBoth(count: 1)
        XCTAssertEqual(h.publisher.visible?.coverage.participants.first?.ranges.last?.end, Task19.time(36))
        for index in 1...12 {
            let now = Int64(index * 6) * Task19.second
            try await h.offerBoth(count: 1, now: now - 6 * Task19.second)
            XCTAssertEqual(try h.publisher.publish(ticket: h.publisher.ticket, now: now), .published)
            let visible = try XCTUnwrap(h.publisher.visible)
            XCTAssertEqual(visible.media.mapValues(\.logicalSequences),
                [1: Array(UInt64(index)...UInt64(index + 5)), 2: Array(UInt64(index)...UInt64(index + 5))])
            for playlist in visible.media.values {
                let target = try XCTUnwrap(playlist.text.split(separator: "\n").first { $0.hasPrefix("#EXT-X-TARGETDURATION:") })
                let targetSeconds = try XCTUnwrap(Int(target.split(separator: ":")[1]))
                let total = playlist.text.split(separator: "\n").filter { $0.hasPrefix("#EXTINF:") }
                    .compactMap { Double($0.dropFirst(8).dropLast()) }.reduce(0, +)
                XCTAssertGreaterThanOrEqual(total, Double(3 * targetSeconds))
            }
            h.store.sweep(now: now)
            XCTAssertLessThanOrEqual(h.publisher.retainedReadinessCount, 14)
            XCTAssertLessThanOrEqual(h.store.usage.segmentCount, 96)
            XCTAssertLessThanOrEqual(h.store.usage.residentBytes + h.store.usage.reservedBytes, 688 * 1_048_576)
        }
    }

    func testSeventhSegmentSatisfiesActualAudioTargetDurationWithoutExpandingWindowCap() async throws {
        let h = try await Task19Harness(plannedSegmentDurations: [1, 1, 1, 1, 1, 2, 2].map { Task19.time(Int64($0)) })
        defer { h.publisher.close() }
        try await h.offerBoth(count: 6)
        XCTAssertNil(h.publisher.visible,
            "The physical AAC segment slightly over two seconds advertises target3 and needs nine seconds")
        try await h.offerBoth(count: 1)
        let visible = try XCTUnwrap(h.publisher.visible)
        XCTAssertEqual(visible.media.mapValues(\.logicalSequences), [1: Array(0...6), 2: Array(0...6)])
        XCTAssertTrue(try XCTUnwrap(visible.media[2]).text.contains("#EXT-X-TARGETDURATION:3\n"))
        XCTAssertTrue(visible.media.values.allSatisfy { !$0.isFinal })
        XCTAssertEqual(h.publisher.retainedReadinessCount, 14)
    }

    func testLongGOPTargetFloorFailsBeforeAnyEighthWindowSegmentIsNeeded() async throws {
        let h = try await Task19Harness(publicationDeadlineNanoseconds: 12 * Task19.second,
            plannedSegmentDurations: [1, 1, 1, 1, 1, 6, 1].map { Task19.time(Int64($0)) })
        defer { h.publisher.close() }
        try await h.offerBoth(count: 6)
        XCTAssertNil(h.publisher.visible, "Six records with eleven seconds cannot cover three six-second targets")
        await assertTask19ThrowsError(try await h.offerBoth(count: 1))
        XCTAssertNil(h.publisher.visible)
        XCTAssertLessThanOrEqual(h.publisher.retainedReadinessCount, 14,
            "An incompatible variable-duration window must fail inside the existing seven-record bound")
    }

    func testInitialWindowBoundsTrackSkewInsteadOfAbsoluteVideoSequence() async throws {
        let h = try await Task19Harness()
        try await h.offerBoth(count: 5)

        await assertTask19NoThrow(try await h.offer(participant: 1, count: 4),
            "音频已到第 5 段时，视频先到第 9 段仍是四段的有界轨间偏斜")
        XCTAssertNil(h.publisher.visible)

        try await h.offer(participant: 2, count: 1)
        XCTAssertEqual(h.publisher.visible?.media[1]?.logicalSequences, Array(0...5))
        XCTAssertEqual(h.publisher.visible?.media[2]?.logicalSequences, Array(0...5))
    }

    func testInitialSixSevenAndEighthInvariantUseEachReceiptDuration() async throws {
        let legal = try await Task19Harness()
        try await legal.initial()
        XCTAssertEqual(legal.publisher.visible?.media[1]?.logicalSequences.count, 6)
        // 短 EOF 不首发；禁止把六个独立终态 writer 伪装成同一连续窗口。
        for duration in [Task19.time(599, 600), Task19.time(4, 5)] {
            try await Task19Harness.checkShortEOFAndUnregisteredWriterSplicing(duration: duration)
        }
        let h = try await Task19Harness()
        try await h.offer(participant: 1, count: 7)
        await assertTask19ThrowsError(try await h.offer(participant: 1, count: 1))
        XCTAssertNil(h.publisher.visible)
    }

    func testIdentityReceiptBackingAndOrderingFailuresPreserveOwnership() async throws {
        let h = try await Task19Harness()
        let packet = try await h.tracks[1]!.next()
        let ticket = h.publisher.ticket
        let other = try await Task19Track(id: 3, mediaType: .video).next()
        let copies = [Task19.copy(packet.object), Task19.copy(packet.object, sequence: 1),
            Task19.copy(packet.object, binding: Task19.binding(id: 1, epoch: 2)),
            Task19.copy(packet.object, binding: Task19.binding(id: 2)),
            Task19.copy(packet.object, binding: Task19.binding(id: 1, writer: 99))]
        for copy in copies {
            XCTAssertThrowsError(try h.publisher.offer(copy, receipt: packet.receipt, relay: packet.relay, ticket: ticket, now: 0))
        }
        XCTAssertThrowsError(try h.publisher.offer(packet.object, receipt: other.receipt, relay: packet.relay, ticket: ticket, now: 0))
        XCTAssertEqual(packet.relay.usage.unpublishedLogicalSegmentCount, 1)
        try h.publisher.offer(packet.object, receipt: packet.receipt, relay: packet.relay, ticket: ticket, now: 0)
        XCTAssertThrowsError(try h.publisher.offer(packet.object, receipt: packet.receipt, relay: packet.relay, ticket: ticket, now: 0))
        XCTAssertEqual(packet.relay.usage.unpublishedLogicalSegmentCount, 0)
        XCTAssertEqual(h.publisher.pendingLogicalSequenceCount, 1)
        let video = try await Task19Track(id: 1, mediaType: .video)
        let audio = try await Task19Track(id: 2, mediaType: .audio)
        let store = SealedMediaStore(token: Task19.token, itemGeneration: 19)
        XCTAssertThrowsError(try HLSPublicationCoordinator(store: store, participants: [
            .init(initialization: video.initialization, proof: video.proof, relay: video.relay, candidateTicket: nil),
            .init(initialization: audio.initialization, proof: audio.proof, relay: video.relay, candidateTicket: nil)],
            declaration: Task19.declaration(), anchor: .init(mediaOrigin: Task19.time(0), utcMilliseconds: 0)))
        XCTAssertEqual(store.usage.resourceCount, 0, "第二条失败不得部分接管第一条 init")
        XCTAssertEqual(store.usage.reservedBytes, 0)
        XCTAssertTrue(video.relay.releaseForControl(video.initialization), "失败后 init 的原拥有者仍有准确释放权")
    }

    func testMasterByteFixtureAndActualDeterministicGzip() async throws {
        let declaration = try Task19.declaration()
        let result = try XCTUnwrap(HLSPlaylistSerializer.master(declaration))
        let expected = "#EXTM3U\n#EXT-X-VERSION:10\n#EXT-X-INDEPENDENT-SEGMENTS\n"
            + "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac-2\",NAME=\"aac-2-main\",URI=\"/v1/0123456789abcdef0123456789abcdef/19/audio/aac-2/index.m3u8\",CHANNELS=\"2\",LANGUAGE=\"und\",DEFAULT=YES,AUTOSELECT=YES\n"
            + "#EXT-X-STREAM-INF:BANDWIDTH=81864000,AVERAGE-BANDWIDTH=81864000,RESOLUTION=1920x1080,FRAME-RATE=24.000,VIDEO-RANGE=SDR,CODECS=\"avc1.640028,mp4a.40.2\",AUDIO=\"aac-2\",SCORE=100\n"
            + "/v1/0123456789abcdef0123456789abcdef/19/video/index.m3u8\n"
        XCTAssertEqual(result.raw, Data(expected.utf8))
        XCTAssertEqual(try Task19.inflate(result.gzip), result.raw)
        XCTAssertEqual(try HLSPlaylistSerializer.master(declaration)?.gzip, result.gzip)
        let h = try await Task19Harness()
        try await h.initial()
        for media in h.publisher.visible!.media.values {
            XCTAssertTrue(media.text.hasPrefix("#EXTM3U\n#EXT-X-VERSION:10\n#EXT-X-TARGETDURATION:2\n"))
            XCTAssertFalse(media.text.contains("INDEPENDENT-SEGMENTS"))
            XCTAssertTrue(media.text.contains("#EXT-X-DISCONTINUITY-SEQUENCE:0\n"))
            XCTAssertEqual(try Task19.inflate(media.gzip), media.raw)
        }
    }

    func testAudioOnlyCreatesNoMasterMediaOrStreamTags() async throws {
        let h = try await Task19Harness(audioOnly: true)
        try await h.initial()
        XCTAssertNil(h.publisher.visible?.master)
        XCTAssertEqual(h.publisher.masterCreationCount, 0)
        for media in h.publisher.visible!.media.values {
            XCTAssertFalse(media.text.contains("#EXT-X-MEDIA:"))
            XCTAssertFalse(media.text.contains("#EXT-X-STREAM-INF:"))
            XCTAssertFalse(media.text.contains("INDEPENDENT-SEGMENTS"))
        }
    }

    func testAudioGroupSyntaxRequiredAttributesAndPercentEncodingFailClosed() throws {
        for bad in ["", "a\"b", "a\rb", "a\nb", "a\\b", "a\u{0}b", "a%Q0", "a%2f", "a b"] {
            var declaration = try Task19.declaration()
            declaration.audio[0].renditionID = bad
            XCTAssertThrowsError(try HLSPlaylistSerializer.master(declaration), bad)
        }
        var declaration = try Task19.declaration(audioCount: 3)
        let master = try XCTUnwrap(HLSPlaylistSerializer.master(declaration)).text
        XCTAssertTrue(master.contains("GROUP-ID=\"aac-2\""))
        XCTAssertTrue(master.contains("GROUP-ID=\"aac-8\""))
        XCTAssertTrue(master.contains("GROUP-ID=\"ec3-8\""))
        XCTAssertTrue(master.contains("SCORE=300\n"))
        XCTAssertTrue(master.contains("SCORE=200\n"))
        declaration.audio[1] = declaration.audio[0]
        XCTAssertThrowsError(try HLSPlaylistSerializer.master(declaration))
        declaration = try Task19.declaration()
        declaration.audio[0].language = "\""
        XCTAssertThrowsError(try HLSPlaylistSerializer.master(declaration))
        declaration = try Task19.declaration()
        declaration.audio[0].channels = 0
        XCTAssertThrowsError(try HLSPlaylistSerializer.master(declaration))
        declaration = try Task19.declaration(audioCount: 2)
        declaration.audio[1].score = 100
        XCTAssertThrowsError(try HLSPlaylistSerializer.master(declaration))
        XCTAssertThrowsError(try HLSPlaylistSerializer.validateAudioReferences(["missing"], groups: ["aac-2"]))
    }

    func testBandwidthMeasuresEveryContinuousSetGroupMaximumAndCheckedSafetyEdges() async throws {
        let samples: [HLSBandwidthSample] = [
            .init(bodyBytes: 1, duration: Task19.time(1, 2)),
            .init(bodyBytes: 100, duration: Task19.time(1, 2)),
            .init(bodyBytes: 1, duration: Task19.time(1, 2)),
            .init(bodyBytes: 1, duration: Task19.time(2))]
        XCTAssertEqual(try HLSBandwidth.measure(samples).peak, 808)
        XCTAssertEqual(try HLSBandwidth.measure(samples).average, 236)
        XCTAssertEqual(try HLSBandwidth.variant(video: samples, audioGroup: [samples, [.init(bodyBytes: 200, duration: Task19.time(1))]]).peak, 2408)
        for (measured, allowed) in [(109, true), (110, false), (111, false)] {
            XCTAssertEqual(try HLSBandwidth.withinLiveAverage(measured: UInt64(measured), declared: 100), allowed)
        }
        XCTAssertThrowsError(try HLSBandwidth.withinLiveAverage(measured: .max, declared: .max))
        XCTAssertThrowsError(try HLSBandwidth.measure([.init(bodyBytes: .max, duration: Task19.time(1))]))
        let h = try await Task19Harness()
        try await h.initial()
        let actual = h.publisher.visible!.media[1]!.bandwidth
        XCTAssertEqual(actual.peak, UInt64(h.tracks[1]!.lastMediaByteCount * 8))
    }

    func testCoverageLongPlaybackRemainsBoundedAndContainsRealRecentSixRanges() async throws {
        let h = try await Task19Harness()
        try await h.initial()
        for index in 1...96 {
            try await h.offerBoth(count: 1, now: Int64(index - 1) * Task19.second)
            _ = try h.publisher.publish(ticket: h.publisher.ticket, now: Int64(index) * Task19.second)
            h.store.sweep(now: Int64(index) * Task19.second)
            XCTAssertLessThanOrEqual(h.store.usage.segmentCount, 96)
            XCTAssertLessThanOrEqual(h.store.usage.tombstoneCount, 192)
            XCTAssertLessThanOrEqual(h.store.usage.snapshotCount, 9)
            XCTAssertLessThanOrEqual(h.publisher.retainedReadinessCount, 28)
            for track in h.tracks.values {
                let usage = track.sink.formalWriterProbe.snapshot
                XCTAssertEqual(usage.nativeWriterCount, 1, "long publication uses one actual native writer per rendition")
                XCTAssertEqual(usage.hardInputCount, track.mediaType == .video ? 1_024 : 640)
                XCTAssertLessThanOrEqual(usage.liveInputCount, usage.hardInputCount)
                XCTAssertLessThanOrEqual(usage.liveInputBytes, usage.hardInputBytes)
                XCTAssertLessThanOrEqual(usage.evidenceCount, usage.hardEvidenceCount)
                XCTAssertLessThanOrEqual(usage.pendingCallbacks, usage.hardCallbackCount)
                XCTAssertEqual(usage.acceptedInputCount - usage.releasedInputCount, UInt64(usage.liveInputCount))
                XCTAssertTrue(usage.isComplete)
            }
        }
        let coverage = try XCTUnwrap(h.publisher.visible?.coverage)
        XCTAssertEqual(coverage.logicalSequences, Array(96...101))
        XCTAssertEqual(coverage.participants.count, 2)
        for participant in coverage.participants {
            XCTAssertEqual(participant.ranges.count, 6)
            XCTAssertEqual(participant.ranges.first?.start, Task19.time(96))
            XCTAssertEqual(participant.ranges.last?.end,
                participant.participantID == 1 ? Task19.time(102) : Task19.time(4_896_768, 48_000))
        }
        XCTAssertEqual(h.publisher.aacPublicationMembershipSnapshots[2]?.count, 102)
        XCTAssertEqual(h.publisher.aacPublicationMembershipSnapshots[2]?.pendingCount, 0)
        XCTAssertLessThanOrEqual(MemoryLayout<PublicationCoverage>.size, 256)
    }
}
