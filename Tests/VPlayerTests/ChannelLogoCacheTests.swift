// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CryptoKit
import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore

@MainActor
final class ChannelLogoCacheTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    func testChannelLogoCacheUsesWritableCachesDirectory() throws {
        let fileManager = FileManager.default
        let cachesRoot = try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = try ChannelLogoCache.defaultCacheDirectory(fileManager: fileManager)
        _ = ChannelLogoCache(fileManager: fileManager, cacheDirectory: directory)

        XCTAssertEqual(directory.deletingLastPathComponent().lastPathComponent, "VPlayer")
        XCTAssertEqual(directory.lastPathComponent, "ChannelLogos")
        XCTAssertTrue(directory.path.hasPrefix(cachesRoot.path + "/"))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testChannelLogoCachePersistsDownloadedImageAndAvoidsSecondRequest() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        let downloadsDirectory = temporaryLogoDownloadsDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        defer { try? FileManager.default.removeItem(at: downloadsDirectory) }
        let dataLoader = logoDataLoader(downloadsDirectory: downloadsDirectory)
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/oriental-4k.png"))
        StubURLProtocol.enqueue(.init(
            response: .http(statusCode: 200, headers: ["Content-Type": "image/png"]),
            chunks: [Self.onePixelPNG]
        ))

        let firstCache = ChannelLogoCache(
            dataLoader: dataLoader,
            cacheDirectory: cacheDirectory
        )
        let downloadedImage = await firstCache.image(for: logoURL)
        let memoryCachedImage = await firstCache.image(for: logoURL)
        XCTAssertNotNil(downloadedImage)
        XCTAssertNotNil(memoryCachedImage)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)

        let relaunchedCache = ChannelLogoCache(
            dataLoader: dataLoader,
            cacheDirectory: cacheDirectory
        )
        let diskCachedImage = await relaunchedCache.image(for: logoURL)
        XCTAssertNotNil(diskCachedImage)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path).count,
            1
        )
    }

    func testChannelLogoCacheCoalescesConcurrentRequestsForSameURL() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        let downloadsDirectory = temporaryLogoDownloadsDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        defer { try? FileManager.default.removeItem(at: downloadsDirectory) }
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/shared.png"))
        let gate = StubURLProtocol.ChunkDeliveryGate {}
        defer { gate.release() }
        StubURLProtocol.enqueue(.init(
            response: .http(statusCode: 200),
            chunks: [Self.onePixelPNG],
            chunkDeliveryGates: [0: gate]
        ))
        let cache = ChannelLogoCache(
            dataLoader: logoDataLoader(downloadsDirectory: downloadsDirectory),
            cacheDirectory: cacheDirectory
        )

        let first = Task { await cache.image(for: logoURL) }
        let second = Task { await cache.image(for: logoURL) }
        let bothWaiting = await waitForLogoCondition {
            cache.inFlightWaiterCountForTesting(for: logoURL) == 2
        }
        XCTAssertTrue(bothWaiting)
        gate.release()
        let firstImage = await first.value
        let secondImage = await second.value
        XCTAssertNotNil(firstImage)
        XCTAssertNotNil(secondImage)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testAlreadyCancelledLogoConsumerDoesNotStartLoad() async throws {
        let directory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = CountingImmediateChannelLogoDataLoader(data: Self.onePixelPNG)
        let cache = ChannelLogoCache(dataLoader: loader, cacheDirectory: directory)
        let url = URL(string: "https://images.example/pre-cancelled-cache.png")!
        let request = Task { await cache.image(for: url) }
        request.cancel()
        let image = await request.value
        let requestCount = await loader.requestCount
        XCTAssertNil(image)
        XCTAssertEqual(requestCount, 0)
        XCTAssertNil(cache.memoryCachedImage(for: url))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testChannelLogoCacheCancellationReachesLastWaiterBeforeLoaderReturns() async throws {
        let directory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = ControlledChannelLogoDataLoader()
        let cache = ChannelLogoCache(dataLoader: loader, cacheDirectory: directory)
        let url = URL(string: "https://images.example/cancel-cache.png")!
        let request = Task { await cache.image(for: url) }
        let started = await waitForLogoCondition { await loader.requestCount == 1 }
        XCTAssertTrue(started)

        request.cancel()
        let cancelled = await waitForLogoCondition { await loader.cancellationCount == 1 }
        XCTAssertTrue(cancelled, "Cancelling the last cache consumer must reach the loader")
        if !cancelled { await loader.releaseAll(data: Self.onePixelPNG) }
        let image = await request.value
        XCTAssertNil(image)
        XCTAssertNil(cache.memoryCachedImage(for: url))
        await loader.releaseAll(data: Self.onePixelPNG)
    }

    func testChannelLogoCacheCancellationKeepsOtherSameURLConsumerAlive() async throws {
        let directory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = ControlledChannelLogoDataLoader()
        let cache = ChannelLogoCache(dataLoader: loader, cacheDirectory: directory)
        let url = URL(string: "https://images.example/shared-cache-cancel.png")!
        let cancelled = Task { await cache.image(for: url) }
        let started = await waitForLogoCondition { await loader.requestCount == 1 }
        XCTAssertTrue(started)
        let surviving = Task { await cache.image(for: url) }
        let bothAdmitted = await waitForLogoCondition {
            cache.inFlightWaiterCountForTesting(for: url) == 2
        }
        XCTAssertTrue(bothAdmitted)
        cancelled.cancel()
        let oneRemaining = await waitForLogoCondition {
            cache.inFlightWaiterCountForTesting(for: url) == 1
        }
        XCTAssertTrue(oneRemaining)
        if !oneRemaining { await loader.releaseAll(data: Self.onePixelPNG) }
        let cancelledImage = await cancelled.value
        XCTAssertNil(cancelledImage)
        let cancellationCount = await loader.cancellationCount
        XCTAssertEqual(cancellationCount, 0)

        await loader.releaseAll(data: Self.onePixelPNG)
        let survivingImage = await surviving.value
        let requestCount = await loader.requestCount
        XCTAssertNotNil(survivingImage)
        XCTAssertNotNil(cache.memoryCachedImage(for: url))
        XCTAssertEqual(requestCount, 1, "Same-URL consumers share download and decode work")
    }

    func testCancelledLogoGenerationCannotCompleteReplacementOrPopulateCache() async throws {
        let directory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = ControlledChannelLogoDataLoader()
        let cache = ChannelLogoCache(dataLoader: loader, cacheDirectory: directory)
        let url = URL(string: "https://images.example/cache-generation.png")!
        let old = Task { await cache.image(for: url) }
        let started = await waitForLogoCondition { await loader.requestCount == 1 }
        XCTAssertTrue(started)
        let oldLoad = cache.inFlightLoadTaskForTesting(for: url)
        XCTAssertNotNil(oldLoad)
        old.cancel()
        let cancelled = await waitForLogoCondition { await loader.cancellationCount == 1 }
        guard cancelled, let oldLoad else {
            await loader.releaseAll(data: Self.onePixelPNG)
            _ = await old.value
            XCTFail("Cache must cancel and detach its previous generation")
            return
        }
        let oldImage = await old.value
        XCTAssertNil(oldImage)
        let replacement = Task { await cache.image(for: url) }
        let replacementStarted = await waitForLogoCondition { await loader.requestCount == 2 }
        guard replacementStarted else {
            await loader.releaseAll(data: Self.onePixelPNG)
            _ = await replacement.value
            XCTFail("A replacement must not join a cancelled generation")
            return
        }

        await loader.release(index: 0, data: Self.onePixelPNG)
        await oldLoad.value
        XCTAssertNil(cache.memoryCachedImage(for: url))
        XCTAssertEqual(cache.inFlightWaiterCountForTesting(for: url), 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

        let joining = Task { await cache.image(for: url) }
        let joinedReplacement = await waitForLogoCondition {
            cache.inFlightWaiterCountForTesting(for: url) == 2
        }
        XCTAssertTrue(joinedReplacement)
        await loader.releaseAll(data: Self.onePixelPNG)
        let replacementImage = await replacement.value
        let joiningImage = await joining.value
        let requestCount = await loader.requestCount
        XCTAssertNotNil(replacementImage)
        XCTAssertNotNil(joiningImage)
        XCTAssertEqual(requestCount, 2, "Old completion must not remove the replacement entry")
    }

    func testLastCacheConsumerCancellationStartsQueuedURLAndRemovesTemporaryFiles() async throws {
        let directory = temporaryLogoCacheDirectory()
        let downloads = temporaryLogoDownloadsDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { try? FileManager.default.removeItem(at: downloads) }
        let cache = ChannelLogoCache(
            dataLoader: logoDataLoader(downloadsDirectory: downloads), cacheDirectory: directory
        )
        let urls = (0..<5).map { URL(string: "https://images.example/cache-slot-\($0).png")! }
        let gates = (0..<4).map { _ in StubURLProtocol.ChunkDeliveryGate {} }
        defer { gates.forEach { $0.release() } }
        for gate in gates {
            StubURLProtocol.enqueue(.init(
                chunks: [Self.onePixelPNG], chunkDeliveryGates: [0: gate]
            ))
        }
        StubURLProtocol.enqueue(.init(chunks: [Self.onePixelPNG]))
        let active = urls.prefix(4).map { url in Task { await cache.image(for: url) } }
        let fourStarted = await waitForLogoRequestCount(4)
        XCTAssertTrue(fourStarted)
        let queued = Task { await cache.image(for: urls[4]) }
        let queuedAdmitted = await waitForLogoCondition {
            cache.inFlightWaiterCountForTesting(for: urls[4]) == 1
        }
        XCTAssertTrue(queuedAdmitted)
        active[0].cancel()
        let fifthStarted = await waitForLogoRequestCount(5)
        XCTAssertTrue(fifthStarted, "A queued logo must start while the old bodies remain gated")
        if !fifthStarted { gates.forEach { $0.release() } }
        let cancelledImage = await active[0].value
        let queuedImage = await queued.value
        XCTAssertNil(cancelledImage)
        XCTAssertNotNil(queuedImage)
        for task in active.dropFirst() { task.cancel() }
        gates.forEach { $0.release() }
        for task in active.dropFirst() { _ = await task.value }
        let filesRemoved = await waitForLogoDownloadDirectoryToEmpty(downloads)
        XCTAssertTrue(filesRemoved)
        XCTAssertGreaterThanOrEqual(StubURLProtocol.stopLoadingCount, 1)
    }

    func testChannelLogoCacheRejectsDeclaredLengthAndCancelsBeforeRemainingBody() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        let downloadsDirectory = temporaryLogoDownloadsDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        defer { try? FileManager.default.removeItem(at: downloadsDirectory) }
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/declared-too-large.png"))
        let limit = 8 * 1_024 * 1_024
        let plannedChunkCount = 3
        StubURLProtocol.enqueue(.init(
            response: .http(
                statusCode: 200,
                headers: ["Content-Length": "\(limit + 1)"]
            ),
            chunks: Array(
                repeating: Data(repeating: 0x41, count: limit / 2),
                count: plannedChunkCount
            ),
            callbackDelay: 0.02
        ))
        let cache = ChannelLogoCache(
            dataLoader: logoDataLoader(downloadsDirectory: downloadsDirectory),
            cacheDirectory: cacheDirectory
        )

        let image = await cache.image(for: logoURL)
        await waitForLogoProtocolCancellation()

        XCTAssertNil(image)
        XCTAssertEqual(StubURLProtocol.deliveredChunkCount, 1)
        XCTAssertGreaterThanOrEqual(StubURLProtocol.stopLoadingCount, 1)
    }

    func testChannelLogoCacheCancelsChunkedTransferAtFirstOverflowChunk() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        let downloadsDirectory = temporaryLogoDownloadsDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        defer { try? FileManager.default.removeItem(at: downloadsDirectory) }
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/chunked-too-large.png"))
        let limit = 8 * 1_024 * 1_024
        let tailAttempted = expectation(description: "withheld tail rechecks cancellation")
        let tailGate = StubURLProtocol.ChunkDeliveryGate {
            tailAttempted.fulfill()
        }
        defer { tailGate.release() }
        StubURLProtocol.enqueue(.init(
            chunks: [
                Data(repeating: 0x41, count: limit),
                Data([0x42]),
                Data("must-not-be-delivered".utf8),
            ],
            callbackDelay: 0.02,
            chunkDeliveryGates: [2: tailGate]
        ))
        let cache = ChannelLogoCache(
            dataLoader: logoDataLoader(downloadsDirectory: downloadsDirectory),
            cacheDirectory: cacheDirectory
        )

        let imageTask = Task { await cache.image(for: logoURL) }
        await waitForLogoProtocolCancellation()
        XCTAssertEqual(StubURLProtocol.deliveredChunkCount, 2)
        XCTAssertGreaterThanOrEqual(StubURLProtocol.stopLoadingCount, 1)

        tailGate.release()
        await fulfillment(of: [tailAttempted], timeout: 2)
        let image = await imageTask.value

        XCTAssertNil(image)
        XCTAssertEqual(StubURLProtocol.deliveredChunkCount, 2)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: downloadsDirectory.path),
            []
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path),
            []
        )
    }

    func testLastLogoDownloadWaiterCancellationReleasesSlotAndTemporaryFile() async throws {
        let downloadsDirectory = temporaryLogoDownloadsDirectory()
        defer { try? FileManager.default.removeItem(at: downloadsDirectory) }
        let loader = logoDataLoader(downloadsDirectory: downloadsDirectory)
        let urls = (0..<5).map {
            URL(string: "https://images.example/queued-\($0).png")!
        }
        for _ in 0..<4 {
            StubURLProtocol.enqueue(.init(
                chunks: [Data("partial".utf8)],
                completes: false,
                callbackDelay: 0.02
            ))
        }
        StubURLProtocol.enqueue(.init(chunks: [Data("logo".utf8)]))
        let firstFour = urls.prefix(4).map { url in
            Task { await loader.data(for: url, maximumByteCount: 16) }
        }
        let fourStarted = await waitForLogoRequestCount(4)
        guard fourStarted else {
            firstFour.forEach { $0.cancel() }
            XCTFail("四个下载应占满默认并发槽")
            return
        }
        let fifth = Task { await loader.data(for: urls[4], maximumByteCount: 16) }
        let fifthQueued = await waitForLogoCondition {
            await loader.pendingRemoteKeyCountForTesting == 1
        }
        XCTAssertTrue(fifthQueued)
        let requestsBeforeCancellation = StubURLProtocol.requests.count

        firstFour[0].cancel()
        let cancelledData = await firstFour[0].value
        let fifthStarted = await waitForLogoRequestCount(5)
        let fifthData: Data?
        if fifthStarted {
            fifthData = await fifth.value
        } else {
            fifth.cancel()
            fifthData = nil
        }
        for task in firstFour.dropFirst() {
            task.cancel()
            _ = await task.value
        }
        let filesRemoved = await waitForLogoDownloadDirectoryToEmpty(downloadsDirectory)

        XCTAssertEqual(requestsBeforeCancellation, 4)
        XCTAssertNil(cancelledData)
        XCTAssertTrue(fifthStarted)
        XCTAssertEqual(fifthData, Data("logo".utf8))
        XCTAssertTrue(filesRemoved)
        XCTAssertGreaterThanOrEqual(StubURLProtocol.stopLoadingCount, 1)
    }

    func testChannelLogoCacheDecodesAwayFromMainThreadWhenCalledOnMainActor() async throws {
        XCTAssertTrue(Thread.isMainThread)
        let cacheDirectory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/thread-probe.png"))
        let probe = ChannelLogoDecoderThreadProbe()
        let cache = ChannelLogoCache(
            dataLoader: FixedChannelLogoDataLoader(data: Self.onePixelPNG),
            imageDecoder: ThreadRecordingChannelLogoDecoder(probe: probe),
            cacheDirectory: cacheDirectory
        )

        let image = await cache.image(for: logoURL)

        XCTAssertNotNil(image)
        XCTAssertEqual(probe.threadValues, [false])
    }

    func testChannelLogoCacheDoesNotPersistMalformedDownloadedBytesAndNegativelyCachesSVG() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/malformed.svg"))
        let svgPayload = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".utf8)
        let loader = CountingImmediateChannelLogoDataLoader(data: svgPayload)
        let cache = ChannelLogoCache(
            dataLoader: loader,
            cacheDirectory: cacheDirectory
        )

        let first = await cache.image(for: logoURL)
        let second = await cache.image(for: logoURL)
        let calls = await loader.requestCount

        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(calls, 1, "Decode rejection (including SVG) must permanently negative-cache within TTL")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path),
            []
        )

        let relaunchedCache = ChannelLogoCache(
            dataLoader: NilChannelLogoDataLoader(),
            cacheDirectory: cacheDirectory
        )
        let relaunchedImage = await relaunchedCache.image(for: logoURL)

        XCTAssertNil(relaunchedImage)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path),
            []
        )
    }

    func testChannelLogoCacheEvictsMalformedDiskEntryBeforeFallbackCompletes() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        try FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/corrupt-disk.png"))
        let diskKey = SHA256.hash(data: Data(logoURL.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let corruptEntryURL = cacheDirectory.appendingPathComponent(diskKey)
        try Data("not-an-image".utf8).write(to: corruptEntryURL)
        let cache = ChannelLogoCache(
            dataLoader: NilChannelLogoDataLoader(),
            cacheDirectory: cacheDirectory
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptEntryURL.path))

        let image = await cache.image(for: logoURL)

        XCTAssertNil(image)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptEntryURL.path))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path),
            []
        )
    }

    func testChannelLogoCacheNegativeCacheRespectsTTLAndNeverCachesCancellation() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let clock = StartupLogoClock(Date(timeIntervalSince1970: 2_000_000_000))
        let loader = ClassifyingChannelLogoDataLoader()
        let cache = ChannelLogoCache(
            dataLoader: loader,
            cacheDirectory: cacheDirectory,
            transientNegativeTTL: 60,
            permanentNegativeTTL: 600,
            maximumNegativeCacheEntries: 2,
            now: { clock.date }
        )

        let transientURL = URL(string: "https://images.example/transient.png")!
        await loader.setResult(.failed(.transient), for: transientURL)
        _ = await cache.image(for: transientURL)
        _ = await cache.image(for: transientURL)
        let transientCallsBeforeExpiry = await loader.callCount(for: transientURL)
        XCTAssertEqual(transientCallsBeforeExpiry, 1, "Transient failure must be negative-cached")

        clock.advance(61)
        _ = await cache.image(for: transientURL)
        let transientCallsAfterExpiry = await loader.callCount(for: transientURL)
        XCTAssertEqual(transientCallsAfterExpiry, 2, "Transient negative entry must expire after TTL")

        let permanentURL = URL(string: "https://images.example/404.png")!
        await loader.setResult(.failed(.permanent), for: permanentURL)
        _ = await cache.image(for: permanentURL)
        clock.advance(120)
        _ = await cache.image(for: permanentURL)
        let permanentCallsWithinTTL = await loader.callCount(for: permanentURL)
        XCTAssertEqual(permanentCallsWithinTTL, 1, "Permanent failure must stay cached past transient TTL")

        let cancelledURL = URL(string: "https://images.example/cancelled.png")!
        await loader.setResult(.failed(.cancelled), for: cancelledURL)
        _ = await cache.image(for: cancelledURL)
        _ = await cache.image(for: cancelledURL)
        let cancelledCalls = await loader.callCount(for: cancelledURL)
        XCTAssertEqual(cancelledCalls, 2, "Cancellation must never be negative-cached")

        let thirdURL = URL(string: "https://images.example/third-404.png")!
        await loader.setResult(.failed(.permanent), for: thirdURL)
        clock.advance(1)
        _ = await cache.image(for: thirdURL)
        let fourthURL = URL(string: "https://images.example/fourth-404.png")!
        await loader.setResult(.failed(.permanent), for: fourthURL)
        clock.advance(1)
        _ = await cache.image(for: fourthURL)
        _ = await cache.image(for: permanentURL)
        let permanentCallsAfterEviction = await loader.callCount(for: permanentURL)
        XCTAssertEqual(permanentCallsAfterEviction, 2)
    }

    func testChannelLogoCacheDiskCachedImageAvoidsNetwork() async throws {
        let cacheDirectory = temporaryLogoCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let logoURL = try XCTUnwrap(URL(string: "https://images.example/disk-only.png"))
        let writerCache = ChannelLogoCache(
            dataLoader: FixedChannelLogoDataLoader(data: Self.onePixelPNG),
            cacheDirectory: cacheDirectory
        )
        let stored = await writerCache.image(for: logoURL)
        XCTAssertNotNil(stored)

        let loader = CountingImmediateChannelLogoDataLoader(data: Self.onePixelPNG)
        let readerCache = ChannelLogoCache(dataLoader: loader, cacheDirectory: cacheDirectory)
        let fromDisk = await readerCache.diskCachedImage(for: logoURL)
        XCTAssertNotNil(fromDisk)
        let cgImage = await readerCache.cachedCGImage(for: logoURL)
        XCTAssertEqual(cgImage?.width, 1)
        let missing = await readerCache.diskCachedImage(
            for: URL(string: "https://images.example/not-on-disk.png")!
        )
        XCTAssertNil(missing)
        let networkCalls = await loader.requestCount
        XCTAssertEqual(networkCalls, 0, "diskCachedImage must never touch the network")
    }

    private static let onePixelPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )!

    private func temporaryLogoCacheDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ChannelLogoCacheTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func temporaryLogoDownloadsDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ChannelLogoDownloads-\(UUID().uuidString)", isDirectory: true)
    }

    private func logoDataLoader(downloadsDirectory: URL) -> LiveChannelLogoDataLoader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return LiveChannelLogoDataLoader(
            downloader: URLSessionBoundedDownloader(
                configuration: configuration,
                downloadsDirectory: downloadsDirectory
            ),
            fileManager: .default
        )
    }

    private func waitForLogoCondition(
        _ condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if await condition() { return true }
            await Task.yield()
        }
        return false
    }

    private func waitForLogoProtocolCancellation() async {
        let deadline = Date().addingTimeInterval(2)
        while StubURLProtocol.stopLoadingCount == 0, Date() < deadline {
            await Task.yield()
        }
    }

    private func waitForLogoRequestCount(_ count: Int) async -> Bool {
        for _ in 0..<200 {
            if StubURLProtocol.requests.count >= count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func waitForLogoDownloadDirectoryToEmpty(_ directory: URL) async -> Bool {
        for _ in 0..<200 {
            let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            if files?.isEmpty == true { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

private struct FixedChannelLogoDataLoader: ChannelLogoDataLoading {
    let data: Data

    func data(for url: URL, maximumByteCount: Int) async -> Data? {
        _ = url
        return data.count <= maximumByteCount ? data : nil
    }
}

private struct NilChannelLogoDataLoader: ChannelLogoDataLoading {
    func data(for url: URL, maximumByteCount: Int) async -> Data? {
        _ = url
        _ = maximumByteCount
        return nil
    }
}

private struct ThreadRecordingChannelLogoDecoder: ChannelLogoImageDecoding {
    let probe: ChannelLogoDecoderThreadProbe

    func decodeThumbnail(from data: Data) -> DecodedChannelLogo? {
        probe.record(Thread.isMainThread)
        return ChannelLogoImageDecoder().decodeThumbnail(from: data)
    }
}

private final class ChannelLogoDecoderThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []

    var threadValues: [Bool] {
        lock.withLock { values }
    }

    func record(_ isMainThread: Bool) {
        lock.withLock { values.append(isMainThread) }
    }
}

private actor ControlledChannelLogoDataLoader: ChannelLogoDataLoading {
    private var identifiers: [UUID] = []
    private var pending: [UUID: CheckedContinuation<Data?, Never>] = [:]
    private var cancelled: Set<UUID> = []
    var requestCount: Int { identifiers.count }
    var cancellationCount: Int { cancelled.count }

    func data(for url: URL, maximumByteCount: Int) async -> Data? {
        let identifier = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                identifiers.append(identifier)
                pending[identifier] = continuation
            }
        } onCancel: {
            Task { await self.recordCancellation(identifier) }
        }
    }

    private func recordCancellation(_ identifier: UUID) {
        cancelled.insert(identifier)
    }

    func release(index: Int, data: Data?) {
        guard identifiers.indices.contains(index) else { return }
        pending.removeValue(forKey: identifiers[index])?.resume(returning: data)
    }

    func releaseAll(data: Data?) {
        let continuations = pending.values
        pending.removeAll()
        for continuation in continuations { continuation.resume(returning: data) }
    }
}

private actor CountingImmediateChannelLogoDataLoader: ChannelLogoDataLoading {
    let data: Data
    private(set) var requestCount = 0

    init(data: Data) { self.data = data }

    func data(for url: URL, maximumByteCount: Int) async -> Data? {
        requestCount += 1
        return data
    }
}

private final class StartupLogoClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) { self.current = initial }
    var date: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private actor ClassifyingChannelLogoDataLoader: ChannelLogoDataLoading {
    private var results: [URL: ChannelLogoDataLoadResult] = [:]
    private var counts: [URL: Int] = [:]

    func setResult(_ result: ChannelLogoDataLoadResult, for url: URL) {
        results[url] = result
    }

    func callCount(for url: URL) -> Int {
        counts[url, default: 0]
    }

    func data(for url: URL, maximumByteCount: Int) async -> Data? {
        switch await loadData(for: url, maximumByteCount: maximumByteCount) {
        case let .data(data): return data
        case .failed: return nil
        }
    }

    func loadData(for url: URL, maximumByteCount: Int) async -> ChannelLogoDataLoadResult {
        _ = maximumByteCount
        counts[url, default: 0] += 1
        return results[url] ?? .failed(.transient)
    }
}
