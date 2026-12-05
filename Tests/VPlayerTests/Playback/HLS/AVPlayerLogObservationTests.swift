// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
@testable import VPlayerPlayback

@MainActor
final class AVPlayerLogObservationTests: XCTestCase {
    // MARK: - Async Log Reader

    func testDelayedCoalescedReadPreservesConflictBeforeMatchingTail() async throws {
        let reader = DelayedAVPlayerLogReader(
            first: ["http://127.0.0.1/conflict", "http://127.0.0.1/matching"],
            subsequent: ["http://127.0.0.1/conflict", "http://127.0.0.1/matching"])
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), logReader: reader)
        let item = makeReaderItem(1)
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-delayed-log.m3u8"), identity: item)
        var classifications: [AccessLogURIClassification] = []
        try driver.installAccessLogURIObservation(item: item,
            classify: { $0.path == "/conflict" ? .conflicting : .matching },
            handler: { classification, _ in classifications.append(classification) })
        let started = await reader.waitForReadCount(1)
        XCTAssertTrue(started, "Initial read must start without a notification")
        for _ in 0..<10_000 {
            NotificationCenter.default.post(name: AVPlayerItem.newAccessLogEntryNotification,
                object: driver.player.currentItem)
        }
        XCTAssertEqual(reader.accessReadCount, 1)
        reader.releaseFirstRead()
        let followedUp = await reader.waitForReadCount(2)
        XCTAssertTrue(followedUp)
        let physical = try XCTUnwrap(driver.player.currentItem)
        let published = await waitUntil {
            classifications.contains(.conflicting) && driver.logSnapshotCache.snapshot(item: item,
                objectIdentity: ObjectIdentifier(physical)).accessEventCount == 2
        }
        XCTAssertTrue(published)
        XCTAssertTrue(classifications.contains(.conflicting),
            "The matching last entry must not erase an earlier conflict in the fetched batch")
        XCTAssertFalse(classifications.contains(.matching))
        XCTAssertEqual(reader.maximumConcurrentReads, 1)
        XCTAssertEqual(driver.logSnapshotCache.snapshot(item: item,
            objectIdentity: ObjectIdentifier(physical)).accessEventCount, 2)
        driver.replaceCurrentItemWithNil(item: item)
        await drainMainQueue()
    }

    func testDelayedOldItemAndLifecycleBatchCannotPublishConflictIntoSuccessor() async throws {
        let reader = DelayedAVPlayerLogReader(
            first: ["http://127.0.0.1/conflict", "http://127.0.0.1/matching"],
            subsequent: ["http://127.0.0.1/matching"])
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), logReader: reader)
        let old = makeReaderItem(2), successor = makeReaderItem(3)
        var classifications: [AccessLogURIClassification] = []
        try install(driver, item: old) { classifications.append($0) }
        let started = await reader.waitForReadCount(1)
        XCTAssertTrue(started)
        driver.replaceCurrentItemWithNil(item: old)
        try install(driver, item: successor) { classifications.append($0) }
        XCTAssertEqual(reader.accessReadCount, 1,
            "Replacement cannot admit a second fetch beside an obsolete physical read")
        reader.releaseFirstRead()
        let followedUp = await reader.waitForReadCount(2)
        XCTAssertTrue(followedUp)
        let physical = try XCTUnwrap(driver.player.currentItem)
        let published = await waitUntil {
            classifications.contains(.matching) && driver.logSnapshotCache.snapshot(item: successor,
                objectIdentity: ObjectIdentifier(physical)).accessEventCount == 1
        }
        XCTAssertTrue(published)
        XCTAssertTrue(classifications.contains(.matching))
        XCTAssertFalse(classifications.contains(.conflicting))
        XCTAssertEqual(reader.maximumConcurrentReads, 1)
        XCTAssertEqual(driver.logSnapshotCache.snapshot(item: successor,
            objectIdentity: ObjectIdentifier(physical)).accessEventCount, 1)
        driver.replaceCurrentItemWithNil(item: successor)
        await drainMainQueue()
    }

    func testRetiredDelayedBatchCannotPublishOrRestoreMetrics() async throws {
        let reader = DelayedAVPlayerLogReader(
            first: ["http://127.0.0.1/conflict", "http://127.0.0.1/matching"], subsequent: [])
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), logReader: reader)
        let item = makeReaderItem(4)
        var classifications: [AccessLogURIClassification] = []
        try install(driver, item: item) { classifications.append($0) }
        let physical = try XCTUnwrap(driver.player.currentItem)
        let started = await reader.waitForReadCount(1)
        XCTAssertTrue(started)
        driver.replaceCurrentItemWithNil(item: item)
        reader.releaseFirstRead()
        await drainMainQueue()
        XCTAssertTrue(classifications.isEmpty)
        XCTAssertEqual(driver.logSnapshotCache.snapshot(item: item,
            objectIdentity: ObjectIdentifier(physical)), .empty)
        XCTAssertEqual(reader.accessReadCount, 1)
    }

    func testDelayedBatchPreservesCurrentInvalidResourceAgainstConflictAndBenignTail() async throws {
        let reader = DelayedAVPlayerLogReader(first: [
            "http://127.0.0.1/invalid", "http://127.0.0.1/conflict",
            "http://127.0.0.1/invalid", "http://127.0.0.1/matching",
            "http://127.0.0.1/unrelated"
        ], subsequent: [])
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), logReader: reader)
        let item = makeReaderItem(5)
        var classifications: [AccessLogURIClassification] = []
        try install(driver, item: item) { classifications.append($0) }
        defer { driver.replaceCurrentItemWithNil(item: item) }
        let started = await reader.waitForReadCount(1)
        XCTAssertTrue(started)
        reader.releaseFirstRead()
        let physical = try XCTUnwrap(driver.player.currentItem)
        let published = await waitUntil {
            !classifications.isEmpty && driver.logSnapshotCache.snapshot(item: item,
                objectIdentity: ObjectIdentifier(physical)).accessEventCount == 5
        }
        XCTAssertTrue(published)
        XCTAssertEqual(classifications, [.invalidLocalResource],
            "One bounded reduction must preserve transport failure over conflict and benign entries")
        XCTAssertEqual(reader.maximumConcurrentReads, 1)
        driver.replaceCurrentItemWithNil(item: item)
        await drainMainQueue()
    }

    func testCurrentFaultDeliversOnceWhileSubsequentErrorLogReadIsHeld() async throws {
        let reader = DelayedAVPlayerLogReader(first: [
            "http://127.0.0.1/invalid", "http://127.0.0.1/matching"
        ], subsequent: [], holdFirstErrorRead: true)
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), logReader: reader)
        let item = makeReaderItem(9)
        var classifications: [AccessLogURIClassification] = []
        defer {
            reader.releaseFirstRead()
            reader.releaseFirstErrorRead()
            driver.replaceCurrentItemWithNil(item: item)
        }
        try install(driver, item: item) { classifications.append($0) }
        let started = await reader.waitForReadCount(1)
        XCTAssertTrue(started)
        reader.releaseFirstRead()
        let deliveredWhileErrorReadIsHeld = await waitUntil {
            reader.errorReadCount == 1 && !classifications.isEmpty
        }
        XCTAssertTrue(deliveredWhileErrorReadIsHeld,
                      "A known fault must not wait for the following SDK error-log retrieval")
        XCTAssertEqual(classifications, [.invalidLocalResource])
        XCTAssertFalse(reader.firstErrorReadReleased)
        let physical = try XCTUnwrap(driver.player.currentItem)
        XCTAssertEqual(driver.logSnapshotCache.snapshot(item: item,
            objectIdentity: ObjectIdentifier(physical)), .empty)
        reader.releaseFirstErrorRead()
        let completed = await waitUntil {
            driver.logSnapshotCache.snapshot(item: item,
                objectIdentity: ObjectIdentifier(physical)).accessEventCount == 2
        }
        XCTAssertTrue(completed)
        await drainMainQueue()
        XCTAssertEqual(classifications, [.invalidLocalResource],
                       "Returning from the same SDK batch must not deliver its fault twice")
        XCTAssertEqual(reader.maximumConcurrentReads, 1)
        driver.replaceCurrentItemWithNil(item: item)
        await drainMainQueue()
    }

    func testHubCoalescingPreservesInvalidResourceInBothConflictOrders() async throws {
        let reader = DelayedAVPlayerLogReader(first: [], subsequent: [])
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), logReader: reader)
        let item = makeReaderItem(6)
        var classifications: [AccessLogURIClassification] = []
        try install(driver, item: item) { classifications.append($0) }
        defer { driver.replaceCurrentItemWithNil(item: item) }
        reader.releaseFirstRead()
        await drainMainQueue()
        for events: [AccessLogURIClassification] in [
            [.invalidLocalResource, .matching, .conflicting, .unrelated],
            [.conflicting, .invalidLocalResource, .matching, .unrelated]
        ] {
            classifications.removeAll()
            for event in events { driver.eventHub.receive(event, item: item) }
            await drainMainQueue()
            XCTAssertEqual(classifications, [.invalidLocalResource],
                "A pending transport fault cannot be overwritten before its single queued delivery")
        }
        driver.replaceCurrentItemWithNil(item: item)
        await drainMainQueue()
    }

    func testDelayedOldInvalidResourceBatchCannotFaultCurrentItem() async throws {
        let reader = DelayedAVPlayerLogReader(first: ["http://127.0.0.1/invalid"],
                                              subsequent: ["http://127.0.0.1/matching"])
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer(), logReader: reader)
        let old = makeReaderItem(7), successor = makeReaderItem(8)
        var classifications: [AccessLogURIClassification] = []
        try install(driver, item: old) { classifications.append($0) }
        let started = await reader.waitForReadCount(1)
        XCTAssertTrue(started)
        driver.replaceCurrentItemWithNil(item: old)
        try install(driver, item: successor) { classifications.append($0) }
        defer { driver.replaceCurrentItemWithNil(item: successor) }
        reader.releaseFirstRead()
        let followedUp = await reader.waitForReadCount(2)
        XCTAssertTrue(followedUp)
        let published = await waitUntil { classifications.contains(.matching) }
        XCTAssertTrue(published)
        XCTAssertFalse(classifications.contains(.invalidLocalResource))
        XCTAssertEqual(reader.maximumConcurrentReads, 1)
        driver.replaceCurrentItemWithNil(item: successor)
        await drainMainQueue()
    }

    // MARK: - Log Snapshot Cache

    func testInstallationRequestsInitialReadWithoutNotification() throws {
        let cache = AVPlayerLogSnapshotCache()
        let object = NSObject()
        let item = makeCacheItem(1)
        cache.activate(item: item, objectIdentity: ObjectIdentifier(object))
        let ticket = try XCTUnwrap(cache.beginRefresh())
        XCTAssertTrue(cache.isCurrent(ticket))
        XCTAssertEqual(cache.snapshot(item: item, objectIdentity: ObjectIdentifier(object)), .empty)
    }

    func testNotificationBurstCoalescesToOneInFlightAndOneFollowup() throws {
        let cache = AVPlayerLogSnapshotCache()
        let object = NSObject()
        let item = makeCacheItem(2)
        cache.activate(item: item, objectIdentity: ObjectIdentifier(object))
        let first = try XCTUnwrap(cache.beginRefresh())
        for _ in 0..<10_000 {
            cache.requestRefresh(item: item, objectIdentity: ObjectIdentifier(object))
            XCTAssertNil(cache.beginRefresh())
        }
        XCTAssertTrue(cache.complete(first, snapshot: .init(accessEventCount: 4, errorEventCount: 1)))
        let followup = try XCTUnwrap(cache.beginRefresh())
        XCTAssertTrue(cache.complete(followup, snapshot: .init(accessEventCount: 5, errorEventCount: 2)))
        XCTAssertNil(cache.beginRefresh())
        XCTAssertEqual(cache.snapshot(item: item, objectIdentity: ObjectIdentifier(object)),
            .init(accessEventCount: 5, errorEventCount: 2))
    }

    func testItemSwapSuppressesLateReadAndKeepsPhysicalReaderBounded() throws {
        let cache = AVPlayerLogSnapshotCache()
        let oldObject = NSObject(), newObject = NSObject()
        let oldItem = makeCacheItem(3), newItem = makeCacheItem(4)
        cache.activate(item: oldItem, objectIdentity: ObjectIdentifier(oldObject))
        let oldRead = try XCTUnwrap(cache.beginRefresh())
        cache.activate(item: newItem, objectIdentity: ObjectIdentifier(newObject))
        XCTAssertNil(cache.beginRefresh(), "The old physical fetch still occupies the only reader")
        XCTAssertFalse(cache.isCurrent(oldRead))
        XCTAssertFalse(cache.complete(oldRead, snapshot: .init(accessEventCount: 99, errorEventCount: 99)))
        XCTAssertEqual(cache.snapshot(item: newItem, objectIdentity: ObjectIdentifier(newObject)), .empty)
        let newRead = try XCTUnwrap(cache.beginRefresh())
        XCTAssertTrue(cache.complete(newRead, snapshot: .init(accessEventCount: 1, errorEventCount: 0)))
        XCTAssertEqual(cache.snapshot(item: oldItem, objectIdentity: ObjectIdentifier(oldObject)), .empty)
    }

    func testPhysicalItemIdentityAndLifecycleBothFenceCache() throws {
        let cache = AVPlayerLogSnapshotCache()
        let object = NSObject(), alias = NSObject()
        let item = makeCacheItem(5)
        cache.activate(item: item, objectIdentity: ObjectIdentifier(object))
        let read = try XCTUnwrap(cache.beginRefresh())
        XCTAssertTrue(cache.complete(read, snapshot: .init(accessEventCount: 7, errorEventCount: 3)))
        XCTAssertEqual(cache.snapshot(item: item, objectIdentity: ObjectIdentifier(alias)), .empty)
        XCTAssertEqual(cache.snapshot(item: makeCacheItem(6), objectIdentity: ObjectIdentifier(object)), .empty)
    }

    func testRetiredReadCannotResurrectEvenSameIdentityAndObject() throws {
        let cache = AVPlayerLogSnapshotCache()
        let object = NSObject()
        let item = makeCacheItem(7)
        cache.activate(item: item, objectIdentity: ObjectIdentifier(object))
        let oldRead = try XCTUnwrap(cache.beginRefresh())
        cache.invalidate()
        cache.activate(item: item, objectIdentity: ObjectIdentifier(object))
        XCTAssertNil(cache.beginRefresh())
        XCTAssertFalse(cache.complete(oldRead, snapshot: .init(accessEventCount: 99, errorEventCount: 99)))
        XCTAssertEqual(cache.snapshot(item: item, objectIdentity: ObjectIdentifier(object)), .empty)
        XCTAssertNotNil(cache.beginRefresh())
    }

    func testNilLogResultClearsOldCountersWithoutRetainingRawLogs() throws {
        let cache = AVPlayerLogSnapshotCache()
        let object = NSObject()
        let item = makeCacheItem(8)
        cache.activate(item: item, objectIdentity: ObjectIdentifier(object))
        let first = try XCTUnwrap(cache.beginRefresh())
        XCTAssertTrue(cache.complete(first, snapshot: .init(accessEventCount: 7, errorEventCount: 3)))
        cache.requestRefresh(item: item, objectIdentity: ObjectIdentifier(object))
        let nilRead = try XCTUnwrap(cache.beginRefresh())
        XCTAssertTrue(cache.complete(nilRead, snapshot: .empty))
        XCTAssertEqual(cache.snapshot(item: item, objectIdentity: ObjectIdentifier(object)), .empty)
        XCTAssertLessThanOrEqual(MemoryLayout<AVPlayerLogScalarSnapshot>.stride, 2 * MemoryLayout<Int>.stride)
        cache.invalidate()
        XCTAssertFalse(cache.complete(nilRead, snapshot: .init(accessEventCount: 99, errorEventCount: 99)))
        XCTAssertNil(cache.beginRefresh())
    }

    // MARK: - Helpers

    private func install(_ driver: SystemAVPlayerDriver, item: AVPlayerItemInstanceIdentity,
                         handler: @escaping @MainActor @Sendable (AccessLogURIClassification) -> Void) throws {
        try driver.install(url: URL(fileURLWithPath: "/tmp/VPlayer-delayed-log.m3u8"), identity: item)
        try driver.installAccessLogURIObservation(item: item,
            classify: {
                switch $0.path {
                case "/invalid": .invalidLocalResource
                case "/conflict": .conflicting
                case "/unrelated": .unrelated
                default: .matching
                }
            }, handler: { classification, _ in handler(classification) })
    }

    private func makeReaderItem(_ nonce: UInt64) -> AVPlayerItemInstanceIdentity {
        .init(outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_200 + nonce),
            itemGeneration: nonce)
    }

    private func makeCacheItem(_ nonce: UInt64) -> AVPlayerItemInstanceIdentity {
        .init(outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 27_000 + nonce),
            itemGeneration: nonce)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        return condition()
    }

    private func drainMainQueue() async {
        for _ in 0..<3 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

/// Only the SDK retrieval boundary is controlled. The production driver performs
/// ticket fencing, URI classification/reduction, coalescing, and publication.
@MainActor
private final class DelayedAVPlayerLogReader: AVPlayerLogReading {
    let first: [String]
    let subsequent: [String]
    private var gate: CheckedContinuation<Void, Never>?
    private var firstReadReleased = false
    private let holdFirstErrorRead: Bool
    private var errorGate: CheckedContinuation<Void, Never>?
    private(set) var firstErrorReadReleased = false
    private(set) var errorReadCount = 0
    private var activeReads = 0
    private(set) var accessReadCount = 0
    private(set) var maximumConcurrentReads = 0

    init(first: [String], subsequent: [String], holdFirstErrorRead: Bool = false) {
        self.first = first
        self.subsequent = subsequent
        self.holdFirstErrorRead = holdFirstErrorRead
    }

    func readAccessLog(item: AVPlayerItem, visitURI: @MainActor (String) -> Void) async -> Int {
        accessReadCount += 1
        activeReads += 1
        maximumConcurrentReads = max(maximumConcurrentReads, activeReads)
        defer { activeReads -= 1 }
        let values = accessReadCount == 1 ? first : subsequent
        if accessReadCount == 1, !firstReadReleased {
            await withCheckedContinuation { gate = $0 }
        }
        for value in values { visitURI(value) }
        return values.count
    }

    func readErrorLogCount(item: AVPlayerItem) async -> Int {
        errorReadCount += 1
        if holdFirstErrorRead, errorReadCount == 1, !firstErrorReadReleased {
            await withCheckedContinuation { errorGate = $0 }
        }
        return 0
    }

    func releaseFirstErrorRead() {
        firstErrorReadReleased = true
        let continuation = errorGate
        errorGate = nil
        continuation?.resume()
    }

    func releaseFirstRead() {
        firstReadReleased = true
        let continuation = gate
        gate = nil
        continuation?.resume()
    }

    func waitForReadCount(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while accessReadCount < count, ContinuousClock.now < deadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        return accessReadCount >= count
    }
}
