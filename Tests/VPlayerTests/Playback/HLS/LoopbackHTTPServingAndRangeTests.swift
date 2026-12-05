// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CryptoKit
import CoreMedia
import Darwin
import Foundation
import Network
import XCTest
@testable import VPlayerPlayback

final class LoopbackHTTPServingAndRangeTests: LoopbackHTTPServerTestCase {
    func testAuthenticatedSixSecondMapsPrepayTheirCadenceBoundAndTraverseOrdinalsBeyond255() async throws {
        for frameRate: Int32 in [50, 60] {
            let h = try await Task19Harness(plannedSegmentDurations: Array(repeating: Task19.time(6), count: 6),
                videoFrameRate: frameRate)
            defer { h.publisher.close() }
            try await h.offerBoth(count: 6)
            let snapshot = try XCTUnwrap(h.publisher.visible)
            for participant: UInt64 in [1, 2] {
                let key = try XCTUnwrap(snapshot.media[participant]?.resources.first)
                let map = try XCTUnwrap(h.store.decodeCoverageMap(for: key))
                let maximum = participant == 1 ? 384 : 320
                XCTAssertEqual(map.maximumSampleCount, maximum)
                XCTAssertThrowsError(try map.claimPrepaidAllocationForStore(),
                    "The store already owns the original map allocation; its prepaid token cannot be replayed")
                XCTAssertGreaterThan(map.samples.count, 256)
                XCTAssertLessThanOrEqual(map.samples.count, maximum)
                if participant == 1 { XCTAssertEqual(map.samples.count, Int(frameRate) * 6) }
                XCTAssertEqual(map.applicationChargeableBytes,
                    try LoopbackStorageLayout.current.decodeMapAllocation(sampleCount: maximum, commonSpanCount: 48,
                        maximumSampleCount: maximum))
                XCTAssertLessThanOrEqual(map.applicationChargeableBytes + 4_096,
                    LoopbackStorageLayout.current.mediaMapReservationBytes)
                print("PAID_MAP_LAYOUT samples=\(map.samples.count) maximum=\(maximum) stride=\(LoopbackStorageLayout.current.decodeSampleStride) sampleCapacity=\(map.samples.capacity) spanCapacity=\(map.commonByteSpans.capacity) map=\(map.applicationChargeableBytes) total=\(map.applicationChargeableBytes + 4_096) envelope=\(LoopbackStorageLayout.current.mediaMapReservationBytes)")
                try withUnsafeTemporaryAllocation(of: UInt16.self, capacity: map.samples.count) { order in
                    try PausedDecodeCoverageOrder.prepare(map: map, ordinals: order)
                    XCTAssertEqual(Set(order), Set((0..<map.samples.count).map(UInt16.init)))
                    XCTAssertTrue(order.contains(256))
                }
                var eligibility = PausedDecodeCoverageEligibility()
                eligibility.insert(maximum - 1)
                XCTAssertTrue(eligibility.contains(maximum - 1))
                XCTAssertFalse(eligibility.contains(maximum - 2))
            }
            let owner = try PausedWindowCoverageLease.reserve()
            let audioKey = try XCTUnwrap(snapshot.media[2]?.resources.first)
            _ = try owner.retainMetadata(in: h.store, key: audioKey)
            let workspace = try h.store.reservePausedCoverageWorkspace(owner: owner)
            XCTAssertGreaterThan(workspace.sampleCount, 256)
            let actual = try XCTUnwrap(workspace.actualAllocationBytes)
            XCTAssertLessThanOrEqual(actual.total, workspace.reservationBytes)
            XCTAssertGreaterThanOrEqual(actual.ordinals, workspace.sampleCount * MemoryLayout<UInt16>.stride)
        }
    }

    func testSealedMapAndIndependentCollectionAliasesStayChargedAfterCloseAndEviction() async throws {
        for closeImmediately in [false, true] {
            let baseline = HLSDeliveryApplicationChargeLedger.shared.chargedBytes
            var harness: Task19Harness? = try await Task19Harness()
            try await harness!.initial()
            let store = harness!.store
            let key = try XCTUnwrap(harness!.publisher.visible?.media[1]?.resources.first)
            var retainedMap = store.decodeCoverageMap(for: key)
            let paid = try XCTUnwrap(retainedMap?.applicationChargeableBytes)
            XCTAssertEqual(paid, try LoopbackStorageLayout.current.decodeMapAllocation(
                sampleCount: 1, commonSpanCount: 48),
                "The ordinary sealed fixture prepays its full bounded map, including the inline owner")
            XCTAssertThrowsError(try XCTUnwrap(retainedMap).claimPrepaidAllocationForStore()) {
                XCTAssertEqual($0 as? CompletedMediaEvidenceError, .identityMismatch)
            }
            var samples = retainedMap?.samples
            var spans = retainedMap?.commonByteSpans
            if closeImmediately { store.close() }
            else {
                store.retireParticipants([1, 2])
                store.sweep(now: 60 * Task19.second)
            }
            XCTAssertEqual(store.usage.resourceCount, 0,
                "Store bookkeeping retires while independent metadata aliases still exist")
            harness!.publisher.close()
            harness = nil
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while HLSDeliveryApplicationChargeLedger.shared.chargedBytes != baseline + paid,
                  ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, baseline + paid)
            XCTAssertThrowsError(try XCTUnwrap(retainedMap).claimPrepaidAllocationForStore()) {
                XCTAssertEqual($0 as? CompletedMediaEvidenceError, .identityMismatch)
            }
            XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, baseline + paid,
                "Store retirement must not reset the claim or release a retained owner's charge")
            XCTAssertFalse(try XCTUnwrap(retainedMap?.samples.isEmpty))
            retainedMap = nil
            XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, baseline + paid,
                "Escaped sample/span collections must carry the original storage lease")
            XCTAssertFalse(try XCTUnwrap(samples?.isEmpty))
            samples = nil
            XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, baseline + paid)
            XCTAssertFalse(try XCTUnwrap(spans?.isEmpty))
            spans = nil
            XCTAssertEqual(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, baseline,
                "The final original backing alias releases the one allocation charge")
        }
    }

    func testUnsealedMapStillRejects257AndPaidLayoutsRejectTheirExactNextRecord() throws {
        let samples = try (0..<257).map { index in
            SealedDecodeSampleEntry(decodeOrdinal: UInt16(index),
                presentationRange: try .init(start: Task19.time(Int64(index), 50), duration: Task19.time(1, 50)),
                byteSpan: 8..<16, nearestRandomAccessOrdinal: 0, isRandomAccess: index == 0,
                containsInBandConfiguration: false)
        }
        XCTAssertThrowsError(try SealedDecodeCoverageMap(mediaType: .video, sealedBodyLength: 16,
            commonByteSpans: [0..<8], samples: samples))
        XCTAssertThrowsError(try LoopbackStorageLayout.current.decodeMapAllocation(sampleCount: 321,
            commonSpanCount: 0, maximumSampleCount: 320))
        XCTAssertThrowsError(try LoopbackStorageLayout.current.decodeMapAllocation(sampleCount: 300,
            commonSpanCount: 0, maximumSampleCount: 720))
        XCTAssertThrowsError(try LoopbackStorageLayout.current.decodeMapAllocation(sampleCount: 385,
            commonSpanCount: 0, maximumSampleCount: 384))
        XCTAssertThrowsError(try PausedCoverageWorkspace.allocationLimits(mapCount: 1, sampleCount: 385))
        XCTAssertThrowsError(try PausedCoverageWorkspace.allocationLimits(mapCount: 128, sampleCount: 49_153))
    }

    func testDecodeCoverageMapRejectsEntryAndAllocationBoundariesBeforeVisibility() throws {
        let layout = LoopbackStorageLayout.current
        XCTAssertEqual(LoopbackRequestParser.fixedStorageBytes, 16 * 1_024)
        XCTAssertEqual(layout.parserAllocationBytes, 16 * 1_024)
        XCTAssertLessThanOrEqual(layout.coverageAccumulatorDependencyCapacity, 16)
        XCTAssertLessThanOrEqual(layout.coverageAccumulatorRangeCapacity, 64)
        XCTAssertEqual(layout.decodeSampleStride, MemoryLayout<SealedDecodeSampleEntry>.stride)
        XCTAssertLessThanOrEqual(try layout.decodeMapAllocation(sampleCount: 256,
                                                                commonSpanCount: 48),
                                 32 * 1_024)
        XCTAssertThrowsError(try layout.decodeMapAllocation(sampleCount: 256,
                                                            commonSpanCount: 49)) {
            XCTAssertEqual($0 as? CompletedMediaEvidenceError, .capacityExceeded)
        }
        XCTAssertThrowsError(try layout.decodeMapAllocation(sampleCount: 257,
                                                            commonSpanCount: 0)) {
            XCTAssertEqual($0 as? CompletedMediaEvidenceError, .capacityExceeded)
        }
    }

    func testServersShareProcessApplicationLedgerAndRealResponsesDeduplicateBacking() async throws {
        try await LoopbackHTTPTestingCapability.withCapability { capability in
            let configuration = LoopbackHTTPTestingConfiguration(capability: capability,
                pauseBeforeBodySend: true)
            let first = try await Task20HTTPFixture.start(testing: configuration)
            let second = try await Task20HTTPFixture.start()
            defer { first.shutdown(); second.shutdown() }
            XCTAssertEqual(first.server.usage.applicationLedgerIdentity,
                           second.server.usage.applicationLedgerIdentity,
                           "全部 session/generation 必须共用唯一进程账本")

            let key = try XCTUnwrap(first.task19.publisher.visible?.media[1]?.resources.first)
            let path = try first.server.path(for: key)
            var clients: [ConnectedSocket] = []
            for _ in 0..<8 {
                let client = try ConnectedSocket(port: first.server.port)
                try client.sendOnly("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(first.server.port)\r\nConnection: close\r\n\r\n")
                clients.append(client)
            }
            XCTAssertTrue(waitUntil { first.server.usage.maximumActiveResponses >= 6 })
            let usage = first.server.usage
            XCTAssertEqual(usage.maximumActiveResponses, 6,
                           "soft 六响应必须真实可达，后继在副作用前背压")
            XCTAssertEqual(usage.maximumDistinctBackingCount, 1,
                           "同一 sealed backing 的并发 GET 必须按 identity 去重")
            XCTAssertLessThanOrEqual(usage.maximumDistinctBackingBytes,
                                     128 * 1_048_576)
            XCTAssertLessThanOrEqual(usage.maximumParserAndStagingBytes,
                                     LoopbackStorageLayout.current.httpHardTemporaryBytes)
            XCTAssertGreaterThan(usage.applicationChargedBytes, 0)
            first.server.resumePausedBodySends(testing: capability)
            clients.forEach { $0.reset() }
            clients.removeAll()
            XCTAssertTrue(waitUntil { first.server.usage.activeResponses == 0 })
        }
    }

    func testStoreCompletionAuthorityAndCoverageReceiptOnlyAdvanceAfterRealSocketTerminal() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        defer { fixture.shutdown() }
        let playlist = try XCTUnwrap(fixture.publication.publisher.visible?.media[2])
        let mediaKey = try XCTUnwrap(playlist.resources.dropLast().last)
        let initKey = try XCTUnwrap(playlist.initializationResources.first)
        let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: mediaKey))
        let requested = try XCTUnwrap(map.samples.first).presentationRange
        let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)

        XCTAssertEqual(fixture.server.completedEvidence(for: mediaKey)?.evidence,
                       CompletedBodyEvidence.none)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, method: "HEAD",
            target: fixture.server.path(for: initKey)).status, 200)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, method: "HEAD",
            target: fixture.server.path(for: mediaKey)).status, 200)

        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: mediaKey)).status, 200)
        XCTAssertEqual(fixture.server.completedEvidence(for: mediaKey)?.uniqueResponseCount, 1)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: initKey)).status, 200)
        let timeline = try makeRealTimelineEvidence(
            fixture: fixture, snapshot: snapshot, lifecycle: lifecycle)
        let context = Self.makeCoverageContext(rendition: 2, nonce: 101,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        let receipt = try XCTUnwrap(fixture.server.coverageReceipt(for: context, adding: requested))
        let dependency = try XCTUnwrap(receipt.dependencies.first)
        XCTAssertEqual(receipt.dependencies.count, 1)
        XCTAssertEqual(dependency.epochProofIdentity, map.epochProofIdentity)
        XCTAssertEqual(dependency.segmentReceiptIdentity, map.segmentReceiptIdentity)
        XCTAssertEqual(dependency.mediaBackingIdentity,
                       fixture.server.completedEvidence(for: mediaKey)?.resourceIdentity)
        XCTAssertEqual(dependency.initializationBackingIdentity,
                       fixture.server.completedEvidence(for: initKey)?.resourceIdentity)

        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: mediaKey)).status, 200)
        XCTAssertEqual(fixture.server.completedEvidence(for: mediaKey)?.uniqueResponseCount, 1,
                       "重复完整 GET 必须消费不同 lease，但合并为同一个数学 response identity")
        XCTAssertEqual(try fixture.server.coverageReceipt(for: context, adding: requested), receipt)
    }

    func testDirectLeaseCannotCompleteAndControlledNthChunkFailureReleasesAuthority() async throws {
        try await LoopbackHTTPTestingCapability.withCapability { capability in
            let configuration = LoopbackHTTPTestingConfiguration(capability: capability,
                bodyChunkBytes: 16, failAfterSuccessfulBodyChunks: 1)
            let fixture = try await Task20HTTPFixture.start(testing: configuration)
            defer { fixture.shutdown() }
            let mediaKey = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)

            let direct = try XCTUnwrap(fixture.task19.store.acquireResponse(mediaKey,
                token: fixture.token, now: 0))
            XCTAssertGreaterThan(direct.withUnsafeBytes { $0.count }, 16)
            fixture.task19.store.release(direct, now: 0)
            XCTAssertEqual(fixture.server.completedEvidence(for: mediaKey)?.evidence,
                           CompletedBodyEvidence.none,
                           "直接 acquire/release 不得产生 send-terminal capability")

            let reply = try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: mediaKey))
            XCTAssertEqual(reply.status, 200)
            XCTAssertLessThan(reply.body.count, direct.residentByteCount)
            XCTAssertTrue(waitUntil {
                fixture.task19.store.usage.responseBackingBytes == 0
                    && fixture.server.usage.activeResponses == 0
            })
            XCTAssertEqual(fixture.server.completedEvidence(for: mediaKey)?.evidence,
                           CompletedBodyEvidence.none,
                           "第 N 块真实 send 失败不能签发完成终态")
        }
    }

    func testRequestedCoverageRejectsTailAndCanonicalizesDecompositionNestingAndOrder() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        defer { fixture.shutdown() }
        let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)
        let timeline = try makeRealTimelineEvidence(
            fixture: fixture, snapshot: snapshot, lifecycle: lifecycle)
        let playlist = try XCTUnwrap(snapshot.media[2])
        let mediaKey = try XCTUnwrap(playlist.resources.first)
        let initKey = try XCTUnwrap(playlist.initializationResources.first)
        let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: mediaKey))
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: initKey)).status, 200)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: mediaKey)).status, 200)

        let first = try XCTUnwrap(map.samples.first).presentationRange
        let last = try XCTUnwrap(map.samples.last).presentationRange
        let whole = try FMP4PresentationRange(start: first.start,
            duration: last.end.subtracting(first.start))
        let outsideEnd = try last.end.adding(.init(value: 1, timescale: last.end.timescale))
        let outside = try FMP4PresentationRange(start: first.start,
            duration: outsideEnd.subtracting(first.start))
        XCTAssertNil(try fixture.server.coverageReceipt(
            for: Self.makeCoverageContext(rendition: 2, nonce: 102,
                timeline: timeline.authority, selectionCapability: timeline.selection),
            adding: outside))

        let middle = map.samples[map.samples.count / 2].presentationRange.start
        let leading = try FMP4PresentationRange(start: first.start,
            duration: middle.subtracting(first.start))
        let trailing = try FMP4PresentationRange(start: middle,
            duration: last.end.subtracting(middle))
        let fullContext = Self.makeCoverageContext(rendition: 2, nonce: 103,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        let splitContext = Self.makeCoverageContext(rendition: 2, nonce: 104,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        let reverseContext = Self.makeCoverageContext(rendition: 2, nonce: 105,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        let fullReceipt = try XCTUnwrap(fixture.server.coverageReceipt(for: fullContext, adding: whole))
        _ = try fixture.server.coverageReceipt(for: splitContext, adding: leading)
        let splitReceipt = try XCTUnwrap(fixture.server.coverageReceipt(for: splitContext, adding: trailing))
        _ = try fixture.server.coverageReceipt(for: reverseContext, adding: trailing)
        let reverseReceipt = try XCTUnwrap(fixture.server.coverageReceipt(for: reverseContext, adding: leading))
        XCTAssertEqual(fullReceipt.canonicalCoverageDigest, splitReceipt.canonicalCoverageDigest)
        XCTAssertEqual(fullReceipt.canonicalCoverageDigest, reverseReceipt.canonicalCoverageDigest)
        XCTAssertEqual(fullReceipt.presentationRange, whole)

        let nestedContext = Self.makeCoverageContext(rendition: 2, nonce: 106,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        var nestedReceipt: ServedRenditionCoverageReceipt?
        for ticks in 1...129 {
            let range = try FMP4PresentationRange(start: first.start,
                duration: .init(value: Int64(ticks), timescale: first.duration.timescale))
            nestedReceipt = try fixture.server.coverageReceipt(for: nestedContext, adding: range)
        }
        XCTAssertNotNil(nestedReceipt, "嵌套请求必须先做数学 union，不能耗尽固定 dependency vector")
    }

    func testCoverageRejectsMissingMiddleSegmentUntilRealSocketCompletesGap() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        defer { fixture.shutdown() }
        let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)
        let timeline = try makeRealTimelineEvidence(
            fixture: fixture, snapshot: snapshot, lifecycle: lifecycle)
        let playlist = try XCTUnwrap(snapshot.media[2])
        XCTAssertGreaterThanOrEqual(playlist.resources.count, 3)
        let initKey = try XCTUnwrap(playlist.initializationResources.first)
        let firstKey = playlist.resources[0]
        let middleKey = playlist.resources[1]
        let lastKey = playlist.resources[2]
        let firstMap = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: firstKey))
        let lastMap = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: lastKey))
        let start = try XCTUnwrap(firstMap.samples.first).presentationRange.start
        let end = try XCTUnwrap(lastMap.samples.last).presentationRange.end
        let requested = try FMP4PresentationRange(start: start, duration: end.subtracting(start))
        let context = Self.makeCoverageContext(rendition: 2, nonce: 107,
            timeline: timeline.authority, selectionCapability: timeline.selection)

        for key in [initKey, firstKey, lastKey] {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        XCTAssertNil(try fixture.server.coverageReceipt(for: context, adding: requested))
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: middleKey)).status, 200)
        XCTAssertEqual(try XCTUnwrap(fixture.server.coverageReceipt(for: context, adding: requested))
            .presentationRange, requested)
    }

    func testVideoCoverageHoldsDecodedFrameAcrossBoundedTimestampGap()
        async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let key = try XCTUnwrap(
            fixture.task19.publisher.visible?.media[1]?.resources.first
        )
        XCTAssertEqual(try rawRequest(
            port: fixture.server.port,
            target: fixture.server.path(for: key)
        ).status, 200)
        let evidence = try XCTUnwrap(fixture.server.completedEvidence(for: key))
        XCTAssertGreaterThanOrEqual(evidence.sealedBodyLength, 40)

        func sample(_ ordinal: UInt16, _ start: Int64, _ span: Range<Int>,
                    randomAccess: Bool = false) throws -> SealedDecodeSampleEntry {
            .init(
                decodeOrdinal: ordinal,
                presentationRange: try FMP4PresentationRange(
                    start: .init(value: start, timescale: 100),
                    duration: .init(value: 2, timescale: 100)
                ),
                byteSpan: span,
                nearestRandomAccessOrdinal: 0,
                isRandomAccess: randomAccess,
                containsInBandConfiguration: false
            )
        }
        let first = try SealedDecodeCoverageMap(
            mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength,
            commonByteSpans: [0..<8],
            samples: [
                sample(0, 0, 8..<16, randomAccess: true),
            ]
        )
        let second = try SealedDecodeCoverageMap(
            mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength,
            commonByteSpans: [0..<8],
            samples: [sample(0, 8, 16..<24, randomAccess: true)]
        )
        let excessiveGap = try SealedDecodeCoverageMap(
            mediaType: .video,
            sealedBodyLength: evidence.sealedBodyLength,
            commonByteSpans: [0..<8],
            samples: [
                sample(0, 0, 24..<32, randomAccess: true),
                sample(1, 9, 32..<40),
            ]
        )
        let requested = try FMP4PresentationRange(
            start: .init(value: 0, timescale: 100),
            duration: .init(value: 10, timescale: 100)
        )

        XCTAssertFalse(try first.isCovered(by: evidence, requested: requested))
        XCTAssertEqual(try first.coveredFragments(by: evidence, intersecting: requested), [
            try FMP4PresentationRange(start: .init(value: 0, timescale: 100),
                                      duration: .init(value: 8, timescale: 100)),
        ])
        XCTAssertEqual(try second.coveredFragments(by: evidence, intersecting: requested), [
            try FMP4PresentationRange(start: .init(value: 8, timescale: 100),
                                      duration: .init(value: 2, timescale: 100)),
        ])
        XCTAssertEqual(try excessiveGap.coveredFragments(by: evidence,
                                                          intersecting: requested), [
            try FMP4PresentationRange(start: .init(value: 0, timescale: 100),
                                      duration: .init(value: 8, timescale: 100)),
            try FMP4PresentationRange(start: .init(value: 9, timescale: 100),
                                      duration: .init(value: 1, timescale: 100)),
        ])
    }

    func testCoverageRequiresRealMdatHeaderCompletionBeforeReceipt() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        defer { fixture.shutdown() }
        let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)
        let timeline = try makeRealTimelineEvidence(
            fixture: fixture, snapshot: snapshot, lifecycle: lifecycle)
        let playlist = try XCTUnwrap(snapshot.media[2])
        let initKey = try XCTUnwrap(playlist.initializationResources.first)
        let mediaKey = try XCTUnwrap(playlist.resources.first)
        let bytes = try fixture.resourceBytes(mediaKey)
        let marker = Data("mdat".utf8)
        let markerRange = try XCTUnwrap(bytes.range(of: marker))
        let header = (markerRange.lowerBound - 4)..<markerRange.upperBound
        XCTAssertGreaterThan(header.lowerBound, 0)
        XCTAssertLessThan(header.upperBound, bytes.count)
        let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: mediaKey))
        let start = try XCTUnwrap(map.samples.first).presentationRange.start
        let end = try XCTUnwrap(map.samples.last).presentationRange.end
        let requested = try FMP4PresentationRange(start: start, duration: end.subtracting(start))
        let context = Self.makeCoverageContext(rendition: 2, nonce: 108,
            timeline: timeline.authority, selectionCapability: timeline.selection)

        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: initKey)).status, 200)
        for range in [0..<header.lowerBound, header.upperBound..<bytes.count] {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: mediaKey),
                headers: ["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"]).status, 206)
        }
        XCTAssertNil(try fixture.server.coverageReceipt(for: context, adding: requested),
                     "完整 samples 之外仍必须覆盖 mdat header")
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: mediaKey),
            headers: ["Range": "bytes=\(header.lowerBound)-\(header.upperBound - 1)"]).status, 206)
        XCTAssertNotNil(try fixture.server.coverageReceipt(for: context, adding: requested))
    }

    func testCoverageReceiptIsOpaqueAndRetiredDependencyCannotJoinSuccessorEpoch() async throws {
        let clock = LockedClock(0)
        let fixture = try await Task20HTTPFixture.start(now: { clock.value })
        defer { fixture.shutdown() }
        let firstSnapshot = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        let oldInit = try XCTUnwrap(firstSnapshot.initializationResources.first)
        let oldMedia = try XCTUnwrap(firstSnapshot.resources.first)
        let oldMap = try XCTUnwrap(fixture.task19.store.decodeCoverageMap(for: oldMedia))
        let oldRange = try XCTUnwrap(oldMap.samples.first).presentationRange
        let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
        let timeline = try makeRealTimelineEvidence(
            fixture: fixture, snapshot: snapshot, authorityParticipantID: 2)
        let preparationOwner = try fixture.beginPreparationHistory().preparationOwner
        let context = Self.makeCoverageContext(rendition: 1, nonce: 301,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        for key in [oldInit, oldMedia] {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        let oldReceipt = try XCTUnwrap(fixture.server.coverageReceipt(
            for: context, adding: oldRange))
        // The immutable value is opaque because construction requires the store's
        // private issuance authority; reference-type shape is not its trust boundary.
        XCTAssertEqual(oldReceipt.preparedPlayheadIdentity, context.preparedPlayheadIdentity)
        XCTAssertEqual(oldReceipt.observedRenditionSetReceiptIdentity,
                       context.observedRenditionSetReceipt.identity)
        XCTAssertEqual(oldReceipt.renditionIdentity, context.renditionIdentity)
        XCTAssertEqual(oldReceipt.itemGeneration, oldMedia.itemGeneration)
        XCTAssertEqual(oldReceipt.presentationRange, oldRange)
        XCTAssertTrue(oldReceipt.preparedPlayheadIdentity.audioSelectionCapability
            === timeline.selection)
        XCTAssertTrue(oldReceipt.preparedPlayheadIdentity.timelineMappingAuthority
            === timeline.authority)
        XCTAssertEqual(oldReceipt.dependencies.count, 1)
        let dependency = try XCTUnwrap(oldReceipt.dependencies.first)
        let mediaEvidence = try XCTUnwrap(fixture.server.completedEvidence(for: oldMedia))
        let initializationEvidence = try XCTUnwrap(fixture.server.completedEvidence(for: oldInit))
        XCTAssertEqual(dependency.mediaEpoch, oldMedia.mediaEpoch)
        XCTAssertEqual(dependency.epochProofIdentity, oldMap.epochProofIdentity)
        XCTAssertEqual(dependency.segmentReceiptIdentity, oldMap.segmentReceiptIdentity)
        XCTAssertEqual(dependency.mediaBackingIdentity, mediaEvidence.resourceIdentity)
        XCTAssertEqual(dependency.initializationBackingIdentity, initializationEvidence.resourceIdentity)
        XCTAssertEqual(dependency.mediaEvidenceIdentity, mediaEvidence.stateIdentity)
        XCTAssertEqual(dependency.initializationEvidenceIdentity, initializationEvidence.stateIdentity)
        let copiedReceipt = oldReceipt
        let originalDigest = oldReceipt.canonicalCoverageDigest
        XCTAssertEqual(try fixture.server.coverageReceipt(for: context, adding: oldRange), oldReceipt,
                       "同一真实 completed-body 集合的重复查询必须保留同一签发事实")

        try await fixture.task19.beginEpoch(2)
        try await fixture.task19.offerBoth(count: 1)
        XCTAssertEqual(try fixture.task19.publisher.publish(ticket: fixture.task19.publisher.ticket,
            now: Task19.second), .published)
        let successor = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        let newMedia = try XCTUnwrap(successor.resources.last)
        let newMap = try XCTUnwrap(fixture.task19.store.decodeCoverageMap(for: newMedia))
        // A rolling playlist advertises an unordered set of init resources from
        // both epochs. Select the one authenticated by this media's decode map.
        let matchingInitializations = successor.initializationResources.filter {
            $0.mediaEpoch == newMedia.mediaEpoch
                && fixture.server.completedEvidence(for: $0)?.resourceIdentity
                    == newMap.initializationBackingIdentity
        }
        XCTAssertEqual(matchingInitializations.count, 1)
        let newInit = try XCTUnwrap(matchingInitializations.first)
        XCTAssertEqual(newInit.mediaEpoch, 2)
        XCTAssertEqual(newMedia.mediaEpoch, 2)
        clock.value = Task19.second * 60
        fixture.task19.store.sweep(now: clock.value)
        XCTAssertTrue(preparationOwner.isHistoryActive)
        XCTAssertEqual(fixture.server.completedEvidence(for: oldMedia), mediaEvidence,
                       "活动 history 仍钉住原 publication，跨过 horizon 本身不能退休旧 media")
        XCTAssertEqual(try fixture.server.coverageReceipt(for: context, adding: oldRange), oldReceipt)
        // Release the live publication history while the original frozen audio
        // timeline and immutable receipt aliases remain held by this test.
        fixture.retirePreparationHistory()
        XCTAssertTrue(preparationOwner.isRetired)
        fixture.task19.store.sweep(now: clock.value)
        XCTAssertNil(fixture.server.completedEvidence(for: oldMedia),
                     "旧 media 跨过 horizon 后必须从 store 信任域退休")
        XCTAssertNil(try fixture.server.coverageReceipt(for: context, adding: oldRange),
                     "保留旧 receipt 别名不能重新签发已经退休的 dependency")
        for key in [newInit, newMedia] {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        XCTAssertEqual(fixture.server.completedEvidence(for: newInit)?.isComplete, true)
        XCTAssertEqual(fixture.server.completedEvidence(for: newMedia)?.isComplete, true)
        XCTAssertEqual(fixture.server.completedEvidence(for: newInit)?.stateIdentity,
                       newMap.initializationStateIdentity)
        XCTAssertEqual(fixture.server.completedEvidence(for: newMedia)?.stateIdentity,
                       newMap.evidenceStateIdentity)
        let newRange = try XCTUnwrap(newMap.samples.first).presentationRange
        let successorReceipt = try fixture.server.coverageReceipt(for: context, adding: newRange)
        XCTAssertNotNil(successorReceipt)
        if let successorReceipt {
            XCTAssertEqual(successorReceipt.preparedPlayheadIdentity, context.preparedPlayheadIdentity)
            XCTAssertEqual(successorReceipt.presentationRange, newRange)
            XCTAssertEqual(successorReceipt.dependencies.count, 1)
            let successorDependency = successorReceipt.dependencies.first
            XCTAssertEqual(successorDependency?.mediaEpoch, newMedia.mediaEpoch)
            XCTAssertEqual(successorDependency?.epochProofIdentity, newMap.epochProofIdentity)
            XCTAssertEqual(successorDependency?.segmentReceiptIdentity, newMap.segmentReceiptIdentity)
            XCTAssertEqual(successorDependency?.mediaBackingIdentity, newMap.resourceIdentity)
            XCTAssertNotEqual(successorDependency?.mediaEpoch, dependency.mediaEpoch)
        }
        let newEnd = try XCTUnwrap(newMap.samples.last).presentationRange.end
        let spanning = try FMP4PresentationRange(start: oldRange.start,
            duration: newEnd.subtracting(oldRange.start))
        XCTAssertNil(try fixture.server.coverageReceipt(for: context, adding: spanning),
                     "每次签发必须在 store 域复验全部既有 dependency，不能携带退休旧代")
        XCTAssertEqual(copiedReceipt, oldReceipt)
        XCTAssertEqual(copiedReceipt.canonicalCoverageDigest, originalDigest)
        XCTAssertEqual(Array(copiedReceipt.dependencies), [dependency],
                       "复制的旧 receipt 必须保留原 proof/backing/evidence，不能被后继 epoch 改写")
    }

    func testLifecycleRequiresMatchingTicketDrainAndLoggerMayReenterWithoutDeadlock() async throws {
        let serverBox = LockedOptionalServer()
        let callbacks = LockedInts()
        let fixture = try await Task20HTTPFixture.start(logger: { _ in
            callbacks.append(1)
            _ = serverBox.value?.lifecyclePhase
        })
        serverBox.value = fixture.server
        let other = try await Task20HTTPFixture.start()
        defer { other.shutdown() }
        let wrongTicket = other.server.closeAdmission()
        XCTAssertThrowsError(try fixture.server.drain(cleanupTicket: wrongTicket))
        XCTAssertThrowsError(try fixture.server.retire(cleanupTicket: wrongTicket))

        let ticket = fixture.server.closeAdmission()
        XCTAssertEqual(fixture.server.lifecyclePhase, .closed)
        try fixture.server.drain(cleanupTicket: ticket)
        XCTAssertEqual(fixture.server.lifecyclePhase, .drained)
        try fixture.server.retire(cleanupTicket: ticket)
        XCTAssertEqual(fixture.server.lifecyclePhase, .retired)
        XCTAssertFalse(callbacks.values.isEmpty)
    }

    func testOwnedDrainRejectsForeignTicketAndWaitsForLateRealConnection() async throws {
        let fixture = try await Task20HTTPFixture.start()
        let other = try await Task20HTTPFixture.start()
        defer { other.shutdown() }
        let foreignTicket = other.server.closeAdmission()
        XCTAssertThrowsError(try fixture.server.drainIfIdle(cleanupTicket: foreignTicket)) {
            XCTAssertEqual($0 as? LoopbackHTTPServerError, .invalidConfiguration)
        }
        let ticket = fixture.server.closeAdmission()
        XCTAssertEqual(fixture.server.usage.connections, 0)
        // Reproduce the original ordering with an actual late socket owner:
        // the caller has observed zero, but .closed still accepts tracked peers.
        let late = try ConnectedSocket(port: fixture.server.port)
        defer { late.reset(); fixture.shutdown() }
        XCTAssertTrue(waitUntil { fixture.server.usage.connections == 1 })
        XCTAssertEqual(fixture.server.lifecyclePhase, .closed)
        XCTAssertThrowsError(try fixture.server.drainIfIdle(cleanupTicket: foreignTicket)) {
            XCTAssertEqual($0 as? LoopbackHTTPServerError, .invalidConfiguration)
        }
        XCTAssertFalse(try fixture.server.drainIfIdle(cleanupTicket: ticket),
                       "An actual accepted socket remains owned until its terminal")
        XCTAssertEqual(fixture.server.lifecyclePhase, .closed)
        XCTAssertThrowsError(try fixture.server.drain(cleanupTicket: ticket),
                             "The strict drain API must retain its busy-owner error")
        late.reset()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(try fixture.server.drainIfIdle(cleanupTicket: ticket)) {
            guard ContinuousClock.now < deadline else {
                XCTFail("The released real socket did not reach its owned terminal")
                throw LoopbackHTTPServerError.invalidConfiguration
            }
            await Task.yield()
        }
        XCTAssertEqual(fixture.server.lifecyclePhase, .drained)
        XCTAssertEqual(fixture.server.usage.connections, 0)
        XCTAssertEqual(fixture.server.usage.activeResponses, 0)
        XCTAssertThrowsError(try fixture.server.drainIfIdle(cleanupTicket: ticket),
                             "A completed drain must not silently accept a second transition")
        XCTAssertThrowsError(try fixture.server.retire(cleanupTicket: foreignTicket))
        try fixture.server.retire(cleanupTicket: ticket)
        XCTAssertEqual(fixture.server.lifecyclePhase, .retired)
        XCTAssertEqual(fixture.server.usage.distinctBackingBytes, 0)
        XCTAssertEqual(fixture.server.usage.parserAndStagingBytes, 0)
        XCTAssertThrowsError(try fixture.server.drainIfIdle(cleanupTicket: ticket))
    }

    func testFinalRetireReleasesCoverageAndEveryServerOwnedLedgerReservation() async throws {
        let shared = HLSDeliveryApplicationChargeLedger.shared
        let baseline = shared.chargedBytes
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                outputNonce: 51_300))
        let store = fixture.publication.store
        do {
            let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)
            let playlist = try XCTUnwrap(snapshot.media[2])
            let declaration = try XCTUnwrap(snapshot.participantVector.first {
                $0.participantID == 2
            }?.declaration)
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: declaration.playlistURI(participantID: 2)).status, 200)
            for key in playlist.initializationResources + playlist.resources {
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: fixture.server.path(for: key)).status, 200)
            }
            let mediaKey = try XCTUnwrap(playlist.resources.first)
            let map = try XCTUnwrap(
                fixture.publication.store.decodeCoverageMap(for: mediaKey))
            let requested = try XCTUnwrap(map.samples.first).presentationRange
            let capability = try XCTUnwrap(fixture.server.completedPublicationCapability(
                itemURL: fixture.itemURL, itemGeneration: 20,
                publicationSequence: snapshot.publicationSequence))
            let publicationEvidence = try XCTUnwrap(
                fixture.server.consumeCompletedPublicationCapability(capability))
            let selection = try XCTUnwrap(publicationEvidence.audioSelectionCapability)
            let item = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                    outputNonce: 51_300),
                itemGeneration: 20)
            let timeline: PlayerItemTimelineMappingAuthority
            switch try fixture.server.makePlayerItemTimelineMappingAuthority(
                endpointAuthority: fixture.publication.endpointAuthority,
                completedPublication: publicationEvidence,
                itemURL: fixture.itemURL,
                item: item,
                publicationSequence: snapshot.publicationSequence,
                expectedSelection: selection) {
            case .ready(let value):
                timeline = value
            case .waitingForSelection, .invalid:
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
            let prepared = PreparedPlayheadIdentity(
                outputLifecycleEpoch: item.outputLifecycleEpoch,
                itemGeneration: 20,
                publicationSequence: snapshot.publicationSequence,
                mediaTime: timeline.effectiveSourceOrigin,
                playerItemTime: try timeline.playerItemTime(
                    for: timeline.effectiveSourceOrigin),
                seekNonce: 51_301,
                renditionSelectionSlotNonce: 51_302,
                audioSelectionCapability: selection,
                timelineMappingAuthority: timeline)
            let observed = ObservedRenditionSetReceipt(
                preparedPlayheadIdentity: prepared,
                selectionFenceRevision: 51_303,
                orderedRenditionIdentities: [.init(rawValue: 2)])
            let context = LoopbackCoverageContext(
                preparedPlayheadIdentity: prepared,
                observedRenditionSetReceipt: observed,
                renditionIdentity: .init(rawValue: 2))
            _ = try fixture.server.coverageReceipt(for: context, adding: requested)
            XCTAssertEqual(fixture.publication.store.coverageContextCount, 1)
            XCTAssertEqual(
                fixture.publication.store.coverageApplicationChargeSnapshot.chargedBytes,
                LoopbackStorageLayout.current.coverageAccumulatorAllocationBytes)

            let ticket = fixture.server.closeAdmission()
            XCTAssertTrue(waitUntil {
                fixture.server.usage.connections == 0
                    && fixture.server.usage.activeResponses == 0
            })
            try fixture.server.drain(cleanupTicket: ticket)
            try fixture.server.retire(cleanupTicket: ticket)

            let usage = fixture.server.usage
            XCTAssertEqual(usage.connections, 0)
            XCTAssertEqual(usage.activeResponses, 0)
            XCTAssertEqual(usage.distinctBackingBytes, 0)
            XCTAssertEqual(usage.parserAndStagingBytes, 0,
                           "retire 必须在 server queue 清掉 coverageContext 的 64 KiB 统计")
            XCTAssertEqual(fixture.publication.store.coverageContextCount, 0)
            XCTAssertEqual(
                fixture.publication.store.coverageApplicationChargeSnapshot.chargedBytes, 0)
            XCTAssertEqual(fixture.publication.store.usage.responseBackingBytes, 0)
            XCTAssertGreaterThan(store.usage.residentBytes, 0,
                                 "已签发的 frozen owner 仍持有原 store metadata 租约")
            fixture.evidenceSource.retirePreparation()
        }
        fixture.releasePreparationEvidence()
        XCTAssertEqual(store.usage.residentBytes, 0)
        XCTAssertEqual(store.usage.reservedBytes, 0)
        XCTAssertEqual(shared.chargedBytes, baseline)
    }

    func testUnexpectedListenerCancellationDrainsLateConnectionsAndRetiresStore() async throws {
        try await LoopbackHTTPTestingCapability.withCapability { capability in
            let configuration = LoopbackHTTPTestingConfiguration(capability: capability,
                holdAcceptedConnectionsUntilRuntimeFailure: true)
            let fixture = try await Task20HTTPFixture.start(testing: configuration)
            var sockets: [ConnectedSocket] = []
            for _ in 0..<4 { sockets.append(try ConnectedSocket(port: fixture.server.port)) }
            XCTAssertTrue(waitUntil { fixture.server.usage.connections >= 4 })
            fixture.server.cancelListenerForTesting(capability)
            sockets.removeAll()
            XCTAssertTrue(waitUntil { fixture.server.lifecyclePhase == .retired })
            XCTAssertTrue(fixture.task19.store.isClosed)
            XCTAssertEqual(fixture.server.usage.connections, 0)
            XCTAssertEqual(fixture.server.usage.activeResponses, 0)
        }
    }

    func testAudioInitAndMediaUseAudioMIMEForGETAndHEAD() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let playlist = try XCTUnwrap(fixture.task19.publisher.visible?.media[2])
        let initPath = try fixture.server.path(for: XCTUnwrap(playlist.initializationResources.first))
        let mediaPath = try fixture.server.path(for: XCTUnwrap(playlist.resources.first))
        for method in ["GET", "HEAD"] {
            XCTAssertEqual(try rawRequest(port: fixture.server.port, method: method,
                target: initPath).headers["content-type"], "audio/mp4")
            XCTAssertEqual(try rawRequest(port: fixture.server.port, method: method,
                target: mediaPath).headers["content-type"], "audio/iso.segment")
        }
    }

    func testMediaBeforeInitIsRetrofittedAtomicallyAndInitCapIncludesEvidenceAllocation() async throws {
        let track = try await Task19Track(id: 1, mediaType: .video)
        let packet = try await track.next()
        let store = SealedMediaStore(token: Task19.token, itemGeneration: 19)
        let mediaReservation = try store.reserveMedia(binding: packet.object.binding,
            kind: .media, bodyBytes: packet.object.bytes.count)
        let mediaKey = try store.admit(packet.object, proof: track.proof,
            receipt: packet.receipt, relay: packet.relay, reservation: mediaReservation)
        XCTAssertNil(store.decodeCoverageMap(for: mediaKey),
                     "init 到达前不能暴露未绑定的 coverage map")
        let initReservation = try store.reserveMedia(binding: track.binding,
            kind: .initialization, bodyBytes: track.initialization.bytes.count)
        let initKey = try store.admit(track.initialization, proof: track.proof,
            receipt: nil, relay: track.relay, reservation: initReservation)
        XCTAssertNotNil(store.decodeCoverageMap(for: mediaKey),
                        "init 接管必须在 store 同域内原子补签早到媒体")
        XCTAssertEqual(store.usage.resourceCount, 2)
        XCTAssertEqual(initKey.kind, .initialization)

        let layout = LoopbackStorageLayout.current
        XCTAssertEqual(layout.decodeSampleStride, MemoryLayout<SealedDecodeSampleEntry>.stride)
        XCTAssertEqual(layout.initMaximumBodyBytes + layout.initEvidenceAllocationBytes, 64 * 1_024)
        XCTAssertEqual(layout.stagingPayloadBytes, 64 * 1_024)
        XCTAssertGreaterThanOrEqual(layout.stagingAllocationBytes, layout.stagingPayloadBytes)
        XCTAssertThrowsError(try store.reserveMedia(binding: track.binding,
            kind: .initialization, bodyBytes: 64 * 1_024)) {
            XCTAssertEqual($0 as? HLSPublicationFailure, .capacityExceeded)
        }
        let legal = try store.reserveMedia(binding: track.binding, kind: .initialization,
            bodyBytes: layout.initMaximumBodyBytes)
        store.cancel(legal)
    }

    func testFormalInitializationBatchRetrofitsEveryPendingMediaInOneTransaction() async throws {
        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(
            epochStart: .zero, videoMode: .passthrough))
        let video = try await Task19Track(id: 1, mediaType: .video, boundary: boundary)
        let audio = try await Task19Track(id: 2, mediaType: .audio, boundary: boundary)
        let store = SealedMediaStore(token: Task19.token, itemGeneration: 19)
        var mediaKeys: [HLSResourceKey] = []
        for track in [video, audio] {
            let packet = try await track.next()
            let reservation = try store.reserveMedia(binding: packet.object.binding,
                kind: .media, bodyBytes: packet.object.bytes.count)
            mediaKeys.append(try store.admit(packet.object, proof: track.proof,
                receipt: packet.receipt, relay: packet.relay, reservation: reservation))
        }
        XCTAssertTrue(mediaKeys.allSatisfy { store.decodeCoverageMap(for: $0) == nil })
        let inputs = [video, audio].map {
            HLSInitialParticipant(initialization: $0.initialization, proof: $0.proof,
                relay: $0.relay, candidateTicket: nil)
        }
        let videoFormat = try XCTUnwrap(video.initialization.publicationEvidence).format
        var declaration = try Task19.declaration()
        declaration.video!.width = videoFormat.width
        declaration.video!.height = videoFormat.height
        declaration.video!.codec = videoFormat.codec
        declaration.video!.frameRateMilli = 24_000
        _ = try HLSPublicationCoordinator(store: store, participants: inputs,
            declaration: declaration,
            anchor: .init(mediaOrigin: Task19.time(0), utcMilliseconds: 0))
        XCTAssertTrue(mediaKeys.allSatisfy { store.decodeCoverageMap(for: $0) != nil },
                      "正式 init batch 必须与单对象入口共用原子 retrofit")
        XCTAssertEqual(store.usage.resourceCount, 4)
        store.close()
    }

    func testSixtyFifthNetworkCompletionPropagatesCapacityFailureToPrepareOwner() async throws {
        let failures = LockedEvidenceFailures()
        let fixture = try await Task20HTTPFixture.start(responseFailure: { key, error in
            failures.append((key, error))
        })
        defer { fixture.shutdown() }
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        let path = try fixture.server.path(for: key)
        let byteCount = try fixture.resourceBytes(key).count
        XCTAssertGreaterThanOrEqual(byteCount, 65)
        for offset in 0..<64 {
            XCTAssertEqual(try rawRequest(port: fixture.server.port, target: path,
                headers: ["Range": "bytes=\(offset)-\(offset)"]).status, 206)
        }
        XCTAssertEqual(fixture.server.completedEvidence(for: key)?.uniqueResponseCount, 64)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: path).status, 200)
        XCTAssertTrue(waitUntil { !failures.values.isEmpty })
        XCTAssertEqual(failures.values.first?.0, key)
        XCTAssertEqual(failures.values.first?.1, .capacityExceeded)
        XCTAssertEqual(fixture.server.completedEvidence(for: key)?.evidence, .capacityExceeded)
        XCTAssertEqual(fixture.task19.store.usage.responseBackingBytes, 0)
    }

    func testRealSocketReservationsNeverCrossHardLimitsAndApplySoftBackpressure() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        var sockets: [ConnectedSocket] = []
        defer { sockets.removeAll() }
        for _ in 0..<20 { if let socket = try? ConnectedSocket(port: fixture.server.port) { sockets.append(socket) } }
        XCTAssertTrue(waitUntil { fixture.server.usage.maximumConnections >= 12 })
        let usage = fixture.server.usage
        XCTAssertLessThanOrEqual(usage.maximumConnections, 16)
        XCTAssertLessThanOrEqual(usage.maximumActiveResponses, 8)
        XCTAssertLessThanOrEqual(usage.maximumDistinctBackingBytes, 128 * 1_048_576)
        XCTAssertLessThanOrEqual(usage.maximumParserAndStagingBytes,
                                 LoopbackStorageLayout.current.httpHardTemporaryBytes)
        XCTAssertGreaterThanOrEqual(usage.softBackpressureCount, 1)
        XCTAssertEqual(fixture.task19.store.usage.responseBackingBytes, 0,
                       "仅建立 socket 不能先取得媒体 lease")

        sockets.removeAll()
        XCTAssertTrue(waitUntil { fixture.server.usage.connections == 0 })
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: key)).status, 200)
        let afterSend = fixture.server.usage
        XCTAssertGreaterThanOrEqual(afterSend.maximumOwnedStagingAllocationBytes,
                                    LoopbackStorageLayout.current.stagingAllocationBytes)
        XCTAssertEqual(afterSend.borrowedAsynchronousSendCount, 0,
                       "异步 send 不得保留跨 withUnsafeBytes 的借用地址")
        XCTAssertLessThanOrEqual(afterSend.maximumReservedApplicationBytes,
                                 LoopbackStorageLayout.current.serverHardApplicationBytes)
    }

    func testRealReservationLedgerDeduplicatesBackingAndRejectsSoftHardBeforeAllocation() throws {
        let ledger = LoopbackHTTPReservationLedger()
        let belowSoft = SealedMediaBacking(copying: try XCTUnwrap(
            NSMutableData(length: 96 * 1_048_576 - 1)))
        let first = try XCTUnwrap(ledger.reserve(backing: belowSoft))
        let shared = try XCTUnwrap(ledger.reserve(backing: belowSoft))
        XCTAssertEqual(ledger.usage.distinctBackingBytes, belowSoft.bytes.count)
        XCTAssertEqual(ledger.usage.distinctBackingCount, 1)
        XCTAssertEqual(ledger.usage.backingReferenceCount, 2)

        let oneByte = SealedMediaBacking(copying: NSData(data: Data([1])))
        XCTAssertNil(try ledger.reserve(backing: oneByte), "达到 96 MiB 必须在取得 backing 副作用前背压")
        XCTAssertEqual(ledger.usage.distinctBackingBytes, belowSoft.bytes.count)
        ledger.release(shared)
        ledger.release(first)
        XCTAssertEqual(ledger.usage.distinctBackingBytes, 0)

        let aboveHard = SealedMediaBacking(copying: try XCTUnwrap(
            NSMutableData(length: 128 * 1_048_576 + 1)))
        XCTAssertThrowsError(try ledger.reserve(backing: aboveHard)) {
            XCTAssertEqual($0 as? LoopbackHTTPReservationError, .hardCapacityExceeded)
        }
        XCTAssertEqual(ledger.usage.distinctBackingBytes, 0)
        XCTAssertEqual(ledger.usage.backingReferenceCount, 0)
    }

    func testResetDuringBodySendDoesNotCommitEvidenceAndReleasesLease() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
        let socket = try ConnectedSocket(port: fixture.server.port)
        try socket.sendAndReset("GET \(fixture.server.path(for: key)) HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.server.port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(waitUntil { fixture.task19.store.usage.responseBackingBytes == 0 })
        XCTAssertEqual(fixture.server.completedEvidence(for: key)?.evidence,
                       CompletedBodyEvidence.none)
    }

    func testCapacityProjectionCoversEverySoftHardBoundaryWithoutOvercommit() {
        let limits = LoopbackHTTPLimits.standard
        let layout = LoopbackStorageLayout.current
        let cases: [(LoopbackHTTPUsage, LoopbackCapacityState)] = [
            (.init(connections: 11, activeResponses: 5, distinctBackingBytes: 96 * 1_048_576 - 1,
                   parserAndStagingBytes: layout.httpSoftTemporaryBytes - 1), .normal),
            (.init(connections: 12, activeResponses: 6, distinctBackingBytes: 96 * 1_048_576,
                   parserAndStagingBytes: layout.httpSoftTemporaryBytes), .backpressure),
            (.init(connections: 16, activeResponses: 8, distinctBackingBytes: 128 * 1_048_576,
                   parserAndStagingBytes: layout.httpHardTemporaryBytes), .backpressure),
            (.init(connections: 17, activeResponses: 8, distinctBackingBytes: 128 * 1_048_576,
                   parserAndStagingBytes: layout.httpHardTemporaryBytes), .hardExceeded),
            (.init(connections: 16, activeResponses: 9, distinctBackingBytes: 128 * 1_048_576,
                   parserAndStagingBytes: layout.httpHardTemporaryBytes), .hardExceeded),
            (.init(connections: 16, activeResponses: 8, distinctBackingBytes: 128 * 1_048_576 + 1,
                   parserAndStagingBytes: layout.httpHardTemporaryBytes), .hardExceeded),
            (.init(connections: 16, activeResponses: 8, distinctBackingBytes: 128 * 1_048_576,
                   parserAndStagingBytes: layout.httpHardTemporaryBytes + 1), .hardExceeded),
        ]
        for (usage, expected) in cases { XCTAssertEqual(limits.classify(usage), expected) }
    }

    func testRealLoopbackSocketServesTask19LeasesAndClosesAuthorizationRangeAndEvidenceContracts() async throws {
        let logs = LockedStrings()
        let fixture = try await Task20HTTPFixture.start(logger: { logs.append($0) })
        let task19 = fixture.task19
        let visible = try XCTUnwrap(task19.publisher.visible)
        let server = fixture.server
        defer { fixture.shutdown() }
        XCTAssertEqual(server.localHost, "127.0.0.1")
        XCTAssertGreaterThan(server.port, 0)
        XCTAssertEqual(server.baseURL.host, "127.0.0.1")
        XCTAssertEqual(server.baseURL.port, Int(server.port))

        let master = try rawRequest(port: server.port, target: server.masterPath,
            headers: ["Accept-Encoding": "gzip"])
        XCTAssertEqual(master.status, 200)
        XCTAssertEqual(master.headers["content-type"], "application/vnd.apple.mpegurl")
        XCTAssertEqual(master.headers["cache-control"], "no-store")
        XCTAssertEqual(master.headers["vary"], "Accept-Encoding")
        XCTAssertEqual(master.headers["content-encoding"], "gzip")
        XCTAssertNotNil(master.headers["date"])
        XCTAssertEqual(try Task19.inflate(master.body), visible.master?.raw)

        let mediaSnapshot = try XCTUnwrap(visible.media[1])
        let key = try XCTUnwrap(mediaSnapshot.resources.first)
        let resourcePath = try server.path(for: key)
        let range = try rawRequest(port: server.port, target: resourcePath, headers: ["Range": "bytes=0-3"])
        XCTAssertEqual(range.status, 206)
        XCTAssertEqual(range.body.count, 4)
        XCTAssertEqual(range.headers["accept-ranges"], "bytes")
        XCTAssertTrue(range.headers["content-range"]?.hasPrefix("bytes 0-3/") == true)
        XCTAssertFalse(server.completedEvidence(for: key)?.isComplete == true)

        let head = try rawRequest(port: server.port, method: "HEAD", target: resourcePath,
            headers: ["Range": "bytes=0-0"])
        XCTAssertEqual(head.status, 200)
        XCTAssertTrue(head.body.isEmpty)
        XCTAssertNil(head.headers["content-range"])
        XCTAssertFalse(server.completedEvidence(for: key)?.isComplete == true)

        let full = try rawRequest(port: server.port, target: resourcePath)
        XCTAssertEqual(full.status, 200)
        XCTAssertEqual(Int(full.headers["content-length"] ?? "-1"), full.body.count)
        XCTAssertNotNil(full.headers["etag"])
        XCTAssertTrue(server.completedEvidence(for: key)?.isComplete == true)
        XCTAssertEqual(task19.store.usage.responseBackingBytes, 0)

        let multiple = try rawRequest(port: server.port, target: resourcePath,
            headers: ["Range": "bytes=0-0,999999-"])
        XCTAssertEqual(multiple.status, 200)
        let unsatisfied = try rawRequest(port: server.port, target: resourcePath,
            headers: ["Range": "bytes=999999-"])
        XCTAssertEqual(unsatisfied.status, 416)
        XCTAssertTrue(unsatisfied.headers["content-range"]?.hasPrefix("bytes */") == true)
        XCTAssertEqual(try rawRequest(port: server.port, target: resourcePath,
            headers: ["Range": "bytes=3-2"]).status, 400)

        let persistent = try PersistentHTTPClient(port: server.port)
        XCTAssertEqual(try persistent.request(target: server.masterPath).status, 200)
        XCTAssertEqual(try persistent.request(target: resourcePath).status, 200)

        let wrongToken = resourcePath.replacingOccurrences(of: fixture.token,
            with: "ffffffffffffffffffffffffffffffff")
        XCTAssertEqual(try rawRequest(port: server.port, target: wrongToken).status, 404)
        XCTAssertEqual(try rawRequest(port: server.port,
            target: "/v1/\(fixture.token)/19/999/video/999.m4s?p=1&a=00").status, 404)
        XCTAssertEqual(try rawRequest(port: server.port, method: "POST", target: server.masterPath).status, 405)
        XCTAssertEqual(try rawRequest(port: server.port, target: "http://127.0.0.1:\(server.port)\(server.masterPath)").status, 400)
        XCTAssertEqual(try rawRequest(port: server.port, target: server.masterPath,
            headers: ["Host": "localhost:\(server.port)"]).status, 400)
        for target in [server.masterPath + "?x=1", server.masterPath.replacingOccurrences(of: "/master", with: "/../master"),
                       server.masterPath.replacingOccurrences(of: "master", with: "%6daster")] {
            XCTAssertEqual(try rawRequest(port: server.port, target: target).status, 400)
        }
        for smuggling in ["Transfer-Encoding: chunked", "Content-Length: 1",
                           "Content-Length: 0\r\nContent-Length: 0", "X-A: one\r\n two"] {
            XCTAssertEqual(try rawRequest(port: server.port, target: server.masterPath,
                rawAdditionalHeaders: smuggling).status, 400)
        }

        let raceResults = LockedInts()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                if let status = try? Self.rawRequest(port: server.port, target: resourcePath).status {
                    raceResults.append(status)
                }
            }
            group.addTask { _ = server.closeAdmission() }
        }
        let afterClose = try rawRequest(port: server.port, target: resourcePath)
        XCTAssertEqual(afterClose.status, 410)
        XCTAssertTrue(raceResults.values.allSatisfy { $0 == 200 || $0 == 410 })
        XCTAssertEqual(task19.store.usage.responseBackingBytes, 0)
        XCTAssertFalse(logs.values.contains { $0.contains(fixture.token) || $0.contains(resourcePath) })
    }

    func testBatchRetrofitRechecksEveryObjectAndStoreHardDeltaAtomically() async throws {
        let layout = LoopbackStorageLayout.current
        let evidenceBytes = SealedMediaStoreCapacityProjection.mediaEvidenceBytes
        let maximumMapBytes = layout.mediaMapReservationBytes - evidenceBytes
        XCTAssertNoThrow(try SealedMediaStoreCapacityProjection.project(
            currentChargeableBytes: 688 * 1_048_576 - maximumMapBytes,
            reservedChargeableBytes: 0,
            retrofits: [.init(existingMapBytes: 0,
                              replacementMapBytes: maximumMapBytes)]))
        XCTAssertThrowsError(try SealedMediaStoreCapacityProjection.project(
            currentChargeableBytes: 0,
            reservedChargeableBytes: 0,
            retrofits: [.init(existingMapBytes: 0,
                              replacementMapBytes: maximumMapBytes + 1)])) {
            XCTAssertEqual($0 as? HLSPublicationFailure, .capacityExceeded)
        }
        XCTAssertThrowsError(try SealedMediaStoreCapacityProjection.project(
            currentChargeableBytes: 688 * 1_048_576 - maximumMapBytes + 1,
            reservedChargeableBytes: 0,
            retrofits: [.init(existingMapBytes: 0,
                              replacementMapBytes: maximumMapBytes)])) {
            XCTAssertEqual($0 as? HLSPublicationFailure, .capacityExceeded)
        }

        func measuredRealMapDelta() async throws -> Int {
            let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(
                epochStart: .zero, videoMode: .passthrough))
            let tracks = [
                try await Task19Track(id: 1, mediaType: .video, boundary: boundary),
                try await Task19Track(id: 2, mediaType: .audio, boundary: boundary),
            ]
            var packets: [Task19Packet] = []
            for track in tracks { packets.append(try await track.next()) }
            let store = SealedMediaStore(token: Task19.token, itemGeneration: 19)
            var mediaKeys: [HLSResourceKey] = []
            for (track, packet) in zip(tracks, packets) {
                let reservation = try store.reserveMedia(binding: packet.object.binding,
                    kind: .media, bodyBytes: packet.object.bytes.count)
                mediaKeys.append(try store.admit(packet.object, proof: track.proof,
                    receipt: packet.receipt, relay: packet.relay, reservation: reservation))
            }
            var declaration = try Task19.declaration()
            let videoFormat = try XCTUnwrap(tracks[0].initialization.publicationEvidence).format
            declaration.video!.width = videoFormat.width
            declaration.video!.height = videoFormat.height
            declaration.video!.codec = videoFormat.codec
            declaration.video!.frameRateMilli = 24_000
            _ = try HLSPublicationCoordinator(store: store,
                participants: tracks.map {
                    HLSInitialParticipant(initialization: $0.initialization, proof: $0.proof,
                        relay: $0.relay, candidateTicket: nil)
                }, declaration: declaration,
                anchor: .init(mediaOrigin: Task19.time(0), utcMilliseconds: 0))
            let result = try mediaKeys.reduce(0) { partial, key in
                try HLSChecked.add(partial,
                    try XCTUnwrap(store.decodeCoverageMap(for: key)).applicationChargeableBytes)
            }
            store.close()
            return result
        }
        let realMapDelta = try await measuredRealMapDelta()

        func runBatch(remainingAfterRetrofit: Int, shouldSucceed: Bool) async throws {
            let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(
                epochStart: .zero, videoMode: .passthrough))
            let video = try await Task19Track(id: 1, mediaType: .video, boundary: boundary)
            let audio = try await Task19Track(id: 2, mediaType: .audio, boundary: boundary)
            let tracks = [video, audio]
            var packets: [Task19Packet] = []
            for track in tracks { packets.append(try await track.next()) }
            let preRetrofitCharge = zip(tracks, packets).reduce(0) {
                $0 + $1.1.object.bytes.count + evidenceBytes
                    + $1.0.initialization.bytes.count
                    + layout.initEvidenceAllocationBytes
            }
            let hardLimit = preRetrofitCharge + realMapDelta + remainingAfterRetrofit
            let store = SealedMediaStore(token: Task19.token, itemGeneration: 19,
                capacityLimits: .init(hardApplicationBytes: hardLimit))
            var mediaKeys: [HLSResourceKey] = []
            for (track, packet) in zip(tracks, packets) {
                let reservation = try store.reserveMedia(binding: packet.object.binding,
                    kind: .media, bodyBytes: packet.object.bytes.count)
                mediaKeys.append(try store.admit(packet.object, proof: track.proof,
                    receipt: packet.receipt, relay: packet.relay, reservation: reservation))
            }
            let reservedBefore = store.usage.reservedBytes
            let ownershipBefore = tracks.map(\.relay.usage)
            let inputs = tracks.map {
                HLSInitialParticipant(initialization: $0.initialization, proof: $0.proof,
                    relay: $0.relay, candidateTicket: nil)
            }
            let videoFormat = try XCTUnwrap(video.initialization.publicationEvidence).format
            var declaration = try Task19.declaration()
            declaration.video!.width = videoFormat.width
            declaration.video!.height = videoFormat.height
            declaration.video!.codec = videoFormat.codec
            declaration.video!.frameRateMilli = 24_000

            if shouldSucceed {
                _ = try HLSPublicationCoordinator(store: store, participants: inputs,
                    declaration: declaration,
                    anchor: .init(mediaOrigin: Task19.time(0), utcMilliseconds: 0))
                XCTAssertTrue(mediaKeys.allSatisfy { store.decodeCoverageMap(for: $0) != nil })
                XCTAssertEqual(store.usage.reservedBytes, 0)
            } else {
                XCTAssertThrowsError(try HLSPublicationCoordinator(store: store,
                    participants: inputs, declaration: declaration,
                    anchor: .init(mediaOrigin: Task19.time(0), utcMilliseconds: 0))) {
                    XCTAssertEqual($0 as? HLSPublicationFailure, .capacityExceeded)
                }
                XCTAssertTrue(mediaKeys.allSatisfy { store.decodeCoverageMap(for: $0) == nil })
                XCTAssertEqual(store.usage.resourceCount, mediaKeys.count)
                XCTAssertEqual(store.usage.reservedBytes, reservedBefore)
                XCTAssertEqual(tracks.map(\.relay.usage), ownershipBefore,
                               "失败 batch 不得转移 init、media 或 reservation ownership")
            }
            store.close()
        }

        try await runBatch(remainingAfterRetrofit: -1, shouldSucceed: false)
        try await runBatch(remainingAfterRetrofit: 0, shouldSucceed: true)
    }

    func testStoreHardLimitIsNeverRaisedAbove688MiB() throws {
        let standard = 688 * 1_048_576
        let widened = SealedMediaStoreCapacityLimits(hardApplicationBytes: .max)
        XCTAssertEqual(widened.hardApplicationBytes, standard,
                       "任何生产可达配置都不能把 store hard cap 放大到 688 MiB 以上")
        XCTAssertThrowsError(try SealedMediaStoreCapacityProjection.project(
            currentChargeableBytes: standard + 1,
            reservedChargeableBytes: 0,
            retrofits: [], hardApplicationBytes: .max)) {
            XCTAssertEqual($0 as? HLSPublicationFailure, .capacityExceeded)
        }

        let widenedStore = SealedMediaStore(token: Task19.token, itemGeneration: 19,
                                            capacityLimits: widened)
        defer { widenedStore.close() }
        XCTAssertThrowsError(try widenedStore.reserveMedia(binding: Task19.binding(),
            kind: .media, bodyBytes: standard - LoopbackStorageLayout.current.mediaMapReservationBytes + 1)) {
            XCTAssertEqual($0 as? HLSPublicationFailure, .capacityExceeded)
        }

        let narrowedBytes = 64 * 1_024
        let narrowed = SealedMediaStoreCapacityLimits(hardApplicationBytes: narrowedBytes)
        XCTAssertEqual(narrowed.hardApplicationBytes, narrowedBytes)
        let narrowedStore = SealedMediaStore(token: Task19.token, itemGeneration: 19,
                                             capacityLimits: narrowed)
        defer { narrowedStore.close() }
        let exact = try narrowedStore.reserveMedia(binding: Task19.binding(), kind: .media,
                                                    bodyBytes: narrowedBytes - LoopbackStorageLayout.current.mediaMapReservationBytes)
        narrowedStore.cancel(exact)
        XCTAssertThrowsError(try narrowedStore.reserveMedia(binding: Task19.binding(),
            kind: .media, bodyBytes: narrowedBytes - LoopbackStorageLayout.current.mediaMapReservationBytes + 1)) {
            XCTAssertEqual($0 as? HLSPublicationFailure, .capacityExceeded)
        }
    }

    func testDeliverySoftBoundarySnapshotRetainsExactChargeAcrossOriginalOwnerRelease() throws {
        let soft = HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes
        let parserBytes = LoopbackStorageLayout.current.parserAllocationBytes
        let stagingBytes = LoopbackStorageLayout.current.stagingAllocationBytes
        for retainSnapshot in [false, true] {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let originalIdentity = UUID()
            let original = try ledger.reserve(allocationIdentity: originalIdentity, bytes: 64)
            defer { ledger.release(original) }
            let boundary = try (retainSnapshot ? ledger.retainCurrentAllocationsForTesting() : nil)
            defer { boundary?.reservations.forEach(ledger.release) }
            if let boundary {
                XCTAssertEqual(boundary.chargedBytes, 64)
                XCTAssertEqual(boundary.distinctAllocationCount, 1)
                XCTAssertEqual(boundary.reservations.count, 1)
                XCTAssertEqual(boundary.reservations.first?.allocationIdentity,
                               original.allocationIdentity)
                XCTAssertEqual(ledger.snapshot(ownedBy: boundary.reservations),
                    HLSDeliveryOwnedChargeSnapshot(reservationCount: 1,
                        registeredReservationCount: 1, distinctAllocationCount: 1, chargedBytes: 64))
            }
            // Both cases use exactly the same filler. The original owner then
            // retires at the formerly uncontrolled point before parser admission.
            let filler = try ledger.reserve(allocationIdentity: UUID(),
                                             bytes: soft - 64 - parserBytes)
            defer { ledger.release(filler) }
            XCTAssertEqual(ledger.chargedBytes, soft - parserBytes)
            ledger.release(original)
            let parser = try ledger.reserve(allocationIdentity: UUID(), bytes: parserBytes)
            defer { ledger.release(parser) }
            XCTAssertEqual(ledger.chargedBytes, retainSnapshot ? soft : soft - 64)
            if let boundary {
                XCTAssertThrowsError(try ledger.reserve(allocationIdentity: UUID(), bytes: stagingBytes)) {
                    XCTAssertEqual($0 as? LoopbackHTTPReservationError, .backpressure)
                }
                XCTAssertEqual(ledger.chargedBytes, soft)
                boundary.reservations.forEach(ledger.release)
                XCTAssertEqual(ledger.snapshot(ownedBy: boundary.reservations),
                    HLSDeliveryOwnedChargeSnapshot(reservationCount: 1,
                        registeredReservationCount: 0, distinctAllocationCount: 0, chargedBytes: 0))
                XCTAssertEqual(ledger.chargedBytes, soft - 64)
            }
            let staging = try ledger.reserve(allocationIdentity: UUID(), bytes: stagingBytes)
            XCTAssertEqual(ledger.chargedBytes, soft - 64 + stagingBytes,
                           "Below-soft admission must still allow its documented crossing allocation")
            ledger.release(staging)
            ledger.release(parser)
            ledger.release(filler)
            XCTAssertEqual(ledger.chargedBytes, 0)
        }
    }

    func testDeliverySoftAdmissionAggregatesAcrossStoresAndServers() async throws {
        let soft = HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes
        let directLedger = HLSDeliveryApplicationChargeLedger()
        let directIdentity = UUID()
        let direct = try directLedger.reserve(allocationIdentity: directIdentity, bytes: soft)
        let alias = try directLedger.reserve(allocationIdentity: directIdentity, bytes: soft)
        XCTAssertThrowsError(try directLedger.reserve(allocationIdentity: UUID(), bytes: 1)) {
            XCTAssertEqual(String(describing: $0), "backpressure",
                           "soft 达到后新 distinct allocation 必须返回明确背压 disposition")
        }
        directLedger.release(alias)
        directLedger.release(direct)
        let reopened = try directLedger.reserve(allocationIdentity: UUID(), bytes: 1)
        directLedger.release(reopened)

        let shared = HLSDeliveryApplicationChargeLedger.shared
        let firstTrack = try await Task19Track(id: 1, mediaType: .audio)
        let secondTrack = try await Task19Track(id: 1, mediaType: .audio)
        let firstPacket = try await firstTrack.next()
        let secondPacket = try await secondTrack.next()
        let firstCharge = firstPacket.object.bytes.count
            + SealedMediaStoreCapacityProjection.mediaEvidenceBytes
        let storeBaseline = shared.chargedBytes
        XCTAssertLessThan(storeBaseline + firstCharge, soft)
        let storeFiller = try shared.reserve(allocationIdentity: UUID(),
                                             bytes: soft - storeBaseline - firstCharge)
        let firstStore = SealedMediaStore(token: Task19.token, itemGeneration: 19)
        let secondStore = SealedMediaStore(token: Task19.token, itemGeneration: 19)
        defer {
            firstStore.close()
            secondStore.close()
            shared.release(storeFiller)
        }
        let firstReservation = try firstStore.reserveMedia(binding: firstPacket.object.binding,
            kind: .media, bodyBytes: firstPacket.object.bytes.count)
        _ = try firstStore.admit(firstPacket.object, proof: firstTrack.proof,
            receipt: firstPacket.receipt, relay: firstPacket.relay,
            reservation: firstReservation)
        XCTAssertTrue(firstStore.usage.shouldBackpressure)
        let backingAlias = try shared.reserve(
            allocationIdentity: firstPacket.object.backing.identity.rawValue,
            bytes: firstPacket.object.bytes.count)
        shared.release(backingAlias)

        let secondReservation = try secondStore.reserveMedia(binding: secondPacket.object.binding,
            kind: .media, bodyBytes: secondPacket.object.bytes.count)
        let secondOwnership = secondPacket.relay.usage
        do {
            _ = try secondStore.admit(secondPacket.object, proof: secondTrack.proof,
                receipt: secondPacket.receipt, relay: secondPacket.relay,
                reservation: secondReservation)
            XCTFail("两个 store 聚合达到 delivery soft 后不得接纳新 distinct allocation")
            return
        } catch {
            XCTAssertEqual(error as? HLSPublicationFailure, .capacityExceeded)
        }
        XCTAssertEqual(secondStore.usage.resourceCount, 0)
        XCTAssertEqual(secondStore.usage.reservedSegmentCount, 1)
        XCTAssertEqual(secondPacket.relay.usage, secondOwnership)
        firstStore.close()
        _ = try secondStore.admit(secondPacket.object, proof: secondTrack.proof,
            receipt: secondPacket.receipt, relay: secondPacket.relay,
            reservation: secondReservation)
        secondStore.close()
        shared.release(storeFiller)
        XCTAssertEqual(shared.chargedBytes, storeBaseline)

        let firstFixture = try await Task20HTTPFixture.start()
        let secondFixture = try await Task20HTTPFixture.start()
        defer {
            firstFixture.shutdown()
            secondFixture.shutdown()
        }
        XCTAssertTrue(waitUntil {
            firstFixture.server.usage.connections == 0
                && secondFixture.server.usage.connections == 0
        })
        let held = try ConnectedSocket(port: firstFixture.server.port)
        defer { held.reset() }
        XCTAssertTrue(waitUntil { firstFixture.server.usage.connections == 1 })
        let boundary = try shared.retainCurrentAllocationsForTesting()
        defer {
            boundary.reservations.forEach(shared.release)
            XCTAssertEqual(shared.snapshot(ownedBy: boundary.reservations).registeredReservationCount, 0)
        }
        let retainedBoundary = shared.snapshot(ownedBy: boundary.reservations)
        XCTAssertTrue(retainedBoundary.allReservationsRegistered)
        XCTAssertEqual(retainedBoundary.reservationCount, boundary.distinctAllocationCount)
        XCTAssertEqual(retainedBoundary.distinctAllocationCount, boundary.distinctAllocationCount)
        XCTAssertEqual(retainedBoundary.chargedBytes + shared.fixedBookkeepingChargeBytes,
                       boundary.chargedBytes)
        let serverBaseline = boundary.chargedBytes
        XCTAssertEqual(shared.chargedBytes, serverBaseline,
                       "The captured aliases must retain exactly the sampled global charge")
        let parserBytes = LoopbackStorageLayout.current.parserAllocationBytes
        XCTAssertLessThan(serverBaseline + parserBytes, soft)
        let serverFiller = try shared.reserve(allocationIdentity: UUID(),
            bytes: soft - serverBaseline - parserBytes)
        defer { shared.release(serverFiller) }
        XCTAssertEqual(shared.chargedBytes, soft - parserBytes,
                       "Leave exactly one parser allocation before the real staging admission")
        let blocked = try rawRequest(port: secondFixture.server.port,
                                     target: secondFixture.server.masterPath)
        XCTAssertEqual(blocked.status, 503,
                       "第二个 server 的新 staging allocation 必须传播为正常 HTTP 背压")
        XCTAssertTrue(waitUntil { secondFixture.server.usage.softBackpressureCount >= 1 })
        XCTAssertEqual(shared.snapshot(ownedBy: boundary.reservations), retainedBoundary,
                       "A late original-owner release must not lower the retained boundary")
        shared.release(serverFiller)
        XCTAssertEqual(try rawRequest(port: secondFixture.server.port,
                                      target: secondFixture.server.masterPath).status, 200)
    }

    func testResourceContextLedgerSharesGlobalIdentityKeepsOldTailAndRollsBackFailures() throws {
        let global = HLSDeliveryApplicationChargeLedger()
        let context = PlaybackResourceContextLedger(applicationLedger: global)
        XCTAssertEqual(PlaybackResourceContextLedger.softBytes, 96 * 1_024)
        XCTAssertEqual(PlaybackResourceContextLedger.hardBytes, 128 * 1_024)
        XCTAssertEqual(HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes,
                       981_184_512)
        XCTAssertEqual(HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
                       1_266_647_040)
        XCTAssertEqual(HLSDeliveryApplicationChargeLedger.sharedBookkeepingBytes, 2 * 1_024)
        XCTAssertEqual(PlaybackResourceContextLedger.maximumAllocationCount, 30)
        XCTAssertEqual(PlaybackResourceContextLedger.maximumReservationCount, 64)
        XCTAssertLessThanOrEqual(PlaybackResourceContextLedger.shared.bootstrapActualBytes,
                                 PlaybackResourceContextLedger.bootstrapBytes,
                                 "resource ledger/锁/固定allocation表/bootstrap token必须落在先取的2KiB escrow")

        let sharedIdentity = PlaybackApplicationAllocationIdentity.stable(UUID())
        let first = try context.reserve(allocationIdentity: sharedIdentity, bytes: 16 * 1_024)
        let alias = try context.reserve(allocationIdentity: sharedIdentity, bytes: 16 * 1_024)
        XCTAssertEqual(context.chargedBytes, 16 * 1_024)
        XCTAssertEqual(global.chargedBytes, 16 * 1_024)
        context.release(first)
        XCTAssertEqual(context.chargedBytes, 16 * 1_024,
                       "旧callback/owner仍持alias时不得提前归还局部或全局费用")
        context.release(alias)
        XCTAssertEqual(context.chargedBytes, 0)
        XCTAssertEqual(global.chargedBytes, 0)

        let boundedIdentity = PlaybackApplicationAllocationIdentity.stable(UUID())
        var boundedAliases: [PlaybackResourceContextReservation] = []
        for _ in 0..<64 {
            boundedAliases.append(try context.reserve(
                allocationIdentity: boundedIdentity, bytes: 1))
        }
        XCTAssertThrowsError(try context.reserve(allocationIdentity: boundedIdentity, bytes: 1)) {
            XCTAssertEqual($0 as? LoopbackHTTPReservationError, .hardCapacityExceeded,
                           "第65个alias必须在新增token或Dictionary entry前失败")
        }
        context.release(boundedAliases.removeLast())
        let reusedAlias = try context.reserve(allocationIdentity: boundedIdentity, bytes: 1)
        boundedAliases.forEach(context.release)
        context.release(reusedAlias)
        XCTAssertEqual(context.chargedBytes, 0, "释放的固定token槽必须可复用且不残留费用")

        let softIdentity = PlaybackApplicationAllocationIdentity.stable(UUID())
        let atSoft = try context.reserve(
            allocationIdentity: softIdentity, bytes: PlaybackResourceContextLedger.softBytes)
        let cleanupAlias = try context.reserve(
            allocationIdentity: softIdentity, bytes: PlaybackResourceContextLedger.softBytes)
        XCTAssertEqual(context.chargedBytes, PlaybackResourceContextLedger.softBytes,
                       "soft后的同identity cleanup alias不增长底层bytes，仍须可取得固定token")
        context.release(atSoft)
        XCTAssertEqual(context.chargedBytes, PlaybackResourceContextLedger.softBytes)
        context.release(cleanupAlias)
        XCTAssertEqual(context.chargedBytes, 0)

        let atHard = try context.reserve(
            allocationIdentity: .stable(UUID()), bytes: PlaybackResourceContextLedger.hardBytes)
        XCTAssertThrowsError(try context.reserve(allocationIdentity: .stable(UUID()), bytes: 1)) {
            XCTAssertEqual($0 as? LoopbackHTTPReservationError, .hardCapacityExceeded)
        }
        XCTAssertEqual(context.chargedBytes, PlaybackResourceContextLedger.hardBytes,
                       "局部hard失败必须原子rollback")
        context.release(atHard)

        let globalFiller = try global.reserve(allocationIdentity: .stable(UUID()),
            bytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes)
        XCTAssertThrowsError(try context.reserve(allocationIdentity: .stable(UUID()), bytes: 1)) {
            XCTAssertEqual($0 as? LoopbackHTTPReservationError, .hardCapacityExceeded)
        }
        XCTAssertEqual(context.chargedBytes, 0,
                       "全局hard失败不得在resource ledger留下局部reservation")
        global.release(globalFiller)
    }
}
