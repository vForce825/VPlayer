// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore

final class ChannelLogoDiskCacheTests: XCTestCase {
    private let maximumByteCount = 8 * 1_024 * 1_024

    func testOversizedEntryIsRejectedAndDeletedBeforeRead() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let oversized = directory.appendingPathComponent("oversized")
        try Data(repeating: 0x41, count: maximumByteCount + 1).write(to: oversized)
        let cache = try ChannelLogoDiskCache(
            directory: directory,
            capacity: maximumByteCount * 2
        )

        let data = await cache.data(
            forKey: "oversized",
            maximumByteCount: maximumByteCount
        )

        XCTAssertNil(data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oversized.path))
    }

    func testExactLimitEntryRoundTrips() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(
            directory: directory,
            capacity: maximumByteCount * 2
        )
        let expected = Data(repeating: 0x42, count: maximumByteCount)

        await cache.store(
            expected,
            forKey: "exact",
            maximumByteCount: maximumByteCount
        )
        let actual = await cache.data(
            forKey: "exact",
            maximumByteCount: maximumByteCount
        )

        XCTAssertEqual(actual, expected)
    }

    @MainActor
    func testCancelledStoreDoesNotWriteDiskEntry() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(directory: directory, capacity: 100)
        let store = Task {
            await cache.store(Data("cancelled".utf8), forKey: "cancelled", maximumByteCount: 100)
        }
        // Cancel before this MainActor task yields and the store enters its actor.
        store.cancel()
        await store.value

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testStoreRejectsEntryOverPerEntryLimitAndNegativeLimits() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(directory: directory, capacity: 100)

        await cache.store(
            Data(repeating: 0x43, count: 5),
            forKey: "too-large",
            maximumByteCount: 4
        )
        await cache.store(
            Data("ok".utf8),
            forKey: "negative-limit",
            maximumByteCount: -1
        )
        let negativeCapacityCache = try ChannelLogoDiskCache(directory: directory, capacity: -10)
        await negativeCapacityCache.store(
            Data("ok".utf8),
            forKey: "negative-cap",
            maximumByteCount: 100
        )

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        let readNegative = await cache.data(forKey: "too-large", maximumByteCount: -1)
        XCTAssertNil(readNegative)
    }

    func testDirectoryAtKeyPathIsTreatedAsInvalidAndCleanedUpOnRead() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(directory: directory, capacity: 100)
        let subdirectory = directory.appendingPathComponent("not-a-file", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)

        let data = await cache.data(forKey: "not-a-file", maximumByteCount: 100)

        XCTAssertNil(data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: subdirectory.path))
    }

    func testCapacityPruningRemovesLeastRecentlyUsedEntry() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(directory: directory, capacity: 6)
        await cache.store(Data("old!".utf8), forKey: "old", maximumByteCount: 6)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)],
            ofItemAtPath: directory.appendingPathComponent("old").path
        )

        await cache.store(Data("new!".utf8), forKey: "new", maximumByteCount: 6)

        let old = await cache.data(forKey: "old", maximumByteCount: 6)
        let new = await cache.data(forKey: "new", maximumByteCount: 6)
        XCTAssertNil(old)
        XCTAssertEqual(new, Data("new!".utf8))
    }

    func testStoresWithinCapacityAvoidPerStoreScanUntilPeriodicReconciliationAt32Stores() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scanCounter = DirectoryScanCounter()
        let cache = try ChannelLogoDiskCache(
            directory: directory,
            capacity: 10_000,
            fileManager: DirectoryScanCountingFileManager(counter: scanCounter)
        )

        for index in 0..<3 {
            await cache.store(
                Data("logo".utf8), forKey: "logo-\(index)", maximumByteCount: 10
            )
        }
        XCTAssertEqual(scanCounter.count, 1, "Only the initial store scans to establish total size")

        // 32 additional stores after the initial scan trigger the periodic reconciliation scan.
        for index in 3..<35 {
            await cache.store(
                Data("logo".utf8), forKey: "logo-\(index)", maximumByteCount: 10
            )
        }
        XCTAssertEqual(scanCounter.count, 2, "Periodic reconciliation scan must run after 32 stores")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).count,
            35
        )
    }

    func testReplacingEntryUpdatesCapacityAccountingBeforeEviction() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(directory: directory, capacity: 6)
        await cache.store(Data("aaaa".utf8), forKey: "a", maximumByteCount: 6)
        await cache.store(Data("bb".utf8), forKey: "b", maximumByteCount: 6)
        await cache.store(Data("a".utf8), forKey: "a", maximumByteCount: 6)
        await cache.store(Data("ccc".utf8), forKey: "c", maximumByteCount: 6)

        let a = await cache.data(forKey: "a", maximumByteCount: 6)
        let b = await cache.data(forKey: "b", maximumByteCount: 6)
        let c = await cache.data(forKey: "c", maximumByteCount: 6)
        XCTAssertEqual(a, Data("a".utf8))
        XCTAssertEqual(b, Data("bb".utf8))
        XCTAssertEqual(c, Data("ccc".utf8))
    }

    func testExternallyDeletedEntryIsReconciledBeforeEvictingSurvivors() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(directory: directory, capacity: 6)
        await cache.store(Data("old!".utf8), forKey: "old", maximumByteCount: 6)
        try FileManager.default.removeItem(
            at: directory.appendingPathComponent("old")
        )

        await cache.store(Data("new!".utf8), forKey: "new", maximumByteCount: 6)
        await cache.store(Data("ok".utf8), forKey: "last", maximumByteCount: 6)

        let new = await cache.data(forKey: "new", maximumByteCount: 6)
        let last = await cache.data(forKey: "last", maximumByteCount: 6)
        XCTAssertEqual(new, Data("new!".utf8))
        XCTAssertEqual(last, Data("ok".utf8))
    }

    func testDiskCacheMissDoesNotAttemptFileRemoval() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let counter = FileOperationCounter()
        let cache = try ChannelLogoDiskCache(
            directory: directory,
            capacity: 1024,
            fileManager: OperationCountingFileManager(counter: counter)
        )

        let data = await cache.data(forKey: "missing-key", maximumByteCount: 1024)
        XCTAssertNil(data)
        XCTAssertEqual(counter.removeCount, 0, "Cache miss must not invoke removeItem")
    }

    func testRemoveDataUpdatesAccountingAndToleratesMissingEntries() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ChannelLogoDiskCache(directory: directory, capacity: 6)
        await cache.store(Data("aaaa".utf8), forKey: "a", maximumByteCount: 6)
        await cache.removeData(forKey: "a")
        await cache.removeData(forKey: "does-not-exist")
        await cache.store(Data("bbbb".utf8), forKey: "b", maximumByteCount: 6)
        await cache.store(Data("cc".utf8), forKey: "c", maximumByteCount: 6)

        let a = await cache.data(forKey: "a", maximumByteCount: 6)
        let b = await cache.data(forKey: "b", maximumByteCount: 6)
        let c = await cache.data(forKey: "c", maximumByteCount: 6)
        XCTAssertNil(a)
        XCTAssertEqual(b, Data("bbbb".utf8))
        XCTAssertEqual(c, Data("cc".utf8))
    }

    func testDiskCacheThrottlesModificationDateUpdatesWithinOneHour() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = LogoDiskCacheClock(Date(timeIntervalSince1970: 2_000_000_000))
        let counter = FileOperationCounter()
        let cache = try ChannelLogoDiskCache(
            directory: directory,
            capacity: 1024,
            fileManager: OperationCountingFileManager(counter: counter),
            modificationDateRefreshInterval: 3_600,
            now: { clock.date }
        )
        await cache.store(Data("logo".utf8), forKey: "hit", maximumByteCount: 1024)
        try FileManager.default.setAttributes(
            [.modificationDate: clock.date],
            ofItemAtPath: directory.appendingPathComponent("hit").path
        )

        clock.advance(60)
        _ = await cache.data(forKey: "hit", maximumByteCount: 1024)
        XCTAssertEqual(counter.setAttributesCount, 0, "Hit within 1 hour must not rewrite mtime")

        clock.advance(3_600)
        _ = await cache.data(forKey: "hit", maximumByteCount: 1024)
        XCTAssertEqual(counter.setAttributesCount, 1, "Hit after 1 hour must refresh mtime")
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "ChannelLogoDiskCacheTests-\(UUID().uuidString)",
            isDirectory: true
        )
    }
}

private final class DirectoryScanCounter: @unchecked Sendable {
    private let countLock = NSLock()
    private var storage = 0

    var count: Int {
        countLock.withLock { storage }
    }

    func record() {
        countLock.withLock { storage += 1 }
    }
}

private final class DirectoryScanCountingFileManager: FileManager {
    private let counter: DirectoryScanCounter

    init(counter: DirectoryScanCounter) {
        self.counter = counter
        super.init()
    }

    override func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions
    ) throws -> [URL] {
        counter.record()
        return try super.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys, options: mask
        )
    }
}

private final class FileOperationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var removes = 0
    private var setAttributesCalls = 0

    var removeCount: Int { lock.withLock { removes } }
    var setAttributesCount: Int { lock.withLock { setAttributesCalls } }

    func recordRemove() { lock.withLock { removes += 1 } }
    func recordSetAttributes() { lock.withLock { setAttributesCalls += 1 } }
}

private final class OperationCountingFileManager: FileManager {
    private let counter: FileOperationCounter

    init(counter: FileOperationCounter) {
        self.counter = counter
        super.init()
    }

    override func removeItem(at URL: URL) throws {
        counter.recordRemove()
        try super.removeItem(at: URL)
    }

    override func setAttributes(
        _ attributes: [FileAttributeKey: Any],
        ofItemAtPath path: String
    ) throws {
        counter.recordSetAttributes()
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}

private final class LogoDiskCacheClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) { self.current = initial }
    var date: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}
