// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore

final class ChannelLogoDataLoaderTests: XCTestCase {
    private let maximumByteCount = 8 * 1_024 * 1_024

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    func testRemoteLoaderCoalescesConcurrentCallsForSameURL() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let downloader = HoldingChannelLogoDownloader(directory: directory)
        let loader = LiveChannelLogoDataLoader(
            downloader: downloader, fileManager: .default
        )
        let url = URL(string: "https://images.example/shared.png")!

        let first = Task { await loader.data(for: url, maximumByteCount: 16) }
        await downloader.waitForDownloadCount(1)
        let second = Task { await loader.data(for: url, maximumByteCount: 16) }
        let coalesced = await waitForCondition {
            await loader.remoteWaiterCountForTesting(for: url, maximumByteCount: 16) == 2
        }
        XCTAssertTrue(coalesced)
        let started = await downloader.startedURLs
        try await downloader.releaseAll(data: Data("logo".utf8))
        let firstData = await first.value
        let secondData = await second.value

        XCTAssertEqual(started, [url])
        XCTAssertEqual(firstData, Data("logo".utf8))
        XCTAssertEqual(secondData, Data("logo".utf8))
    }

    func testCancellingOneSameURLWaiterDoesNotCancelOtherWaiter() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let downloader = HoldingChannelLogoDownloader(directory: directory)
        let loader = LiveChannelLogoDataLoader(
            downloader: downloader, fileManager: .default
        )
        let url = URL(string: "https://images.example/cancel-shared.png")!

        let cancelled = Task { await loader.data(for: url, maximumByteCount: 16) }
        await downloader.waitForDownloadCount(1)
        let surviving = Task { await loader.data(for: url, maximumByteCount: 16) }
        let bothJoined = await waitForCondition {
            await loader.remoteWaiterCountForTesting(for: url, maximumByteCount: 16) == 2
        }
        XCTAssertTrue(bothJoined)
        cancelled.cancel()
        let oneLeft = await waitForCondition {
            await loader.remoteWaiterCountForTesting(for: url, maximumByteCount: 16) == 1
        }
        XCTAssertTrue(oneLeft)
        try await downloader.releaseAll(data: Data("logo".utf8))
        let cancelledData = await cancelled.value
        let survivingData = await surviving.value
        let started = await downloader.startedURLs

        XCTAssertNil(cancelledData)
        XCTAssertEqual(survivingData, Data("logo".utf8))
        XCTAssertEqual(started, [url])
    }

    func testSameURLWithDifferentByteLimitsKeepsEachCallerLimit() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let downloader = HoldingChannelLogoDownloader(directory: directory)
        let loader = LiveChannelLogoDataLoader(
            downloader: downloader, fileManager: .default
        )
        let url = URL(string: "https://images.example/different-limits.png")!

        let small = Task { await loader.data(for: url, maximumByteCount: 3) }
        await downloader.waitForDownloadCount(1)
        let large = Task { await loader.data(for: url, maximumByteCount: 5) }
        await downloader.waitForDownloadCount(2)
        try await downloader.releaseAll(data: Data("logo".utf8))
        let smallData = await small.value
        let largeData = await large.value
        let started = await downloader.startedURLs

        XCTAssertNil(smallData)
        XCTAssertEqual(largeData, Data("logo".utf8))
        XCTAssertEqual(started, [url, url])
    }

    func testDifferentRemoteURLsUseAtMostFourConcurrentDownloadSlots() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let downloader = HoldingChannelLogoDownloader(directory: directory)
        let loader = LiveChannelLogoDataLoader(
            downloader: downloader, fileManager: .default
        )
        let urls = (0..<5).map {
            URL(string: "https://images.example/logo-\($0).png")!
        }
        let firstFour = urls.prefix(4).map { url in
            Task { await loader.data(for: url, maximumByteCount: 16) }
        }
        await downloader.waitForDownloadCount(4)
        let fifth = Task { await loader.data(for: urls[4], maximumByteCount: 16) }
        let fifthQueued = await waitForCondition {
            await loader.pendingRemoteKeyCountForTesting == 1
        }
        XCTAssertTrue(fifthQueued)
        let startedBeforeRelease = await downloader.startedURLs.count

        try await downloader.releaseFirst(data: Data("logo".utf8))
        await downloader.waitForDownloadCount(5)
        try await downloader.releaseAll(data: Data("logo".utf8))
        for task in firstFour {
            let data = await task.value
            XCTAssertEqual(data, Data("logo".utf8))
        }
        let fifthData = await fifth.value
        XCTAssertEqual(fifthData, Data("logo".utf8))
        XCTAssertEqual(startedBeforeRelease, 4)
    }

    func testCancelledQueuedLogoRequestsDoNotAccumulateWhileAllSlotsAreBusy() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let downloader = HoldingChannelLogoDownloader(directory: directory)
        let loader = LiveChannelLogoDataLoader(downloader: downloader, fileManager: .default)
        let active = (0..<4).map { index in
            Task {
                await loader.data(
                    for: URL(string: "https://images.example/held-\(index).png")!,
                    maximumByteCount: 16
                )
            }
        }
        await downloader.waitForDownloadCount(4)

        for index in 0..<64 {
            let queued = Task {
                await loader.data(
                    for: URL(string: "https://images.example/abandoned-\(index).png")!,
                    maximumByteCount: 16
                )
            }
            let admitted = await waitForCondition {
                await loader.remoteRequestCountForTesting == 5
            }
            XCTAssertTrue(admitted)
            queued.cancel()
            let data = await queued.value
            XCTAssertNil(data)
            if !admitted { break }
        }
        let pendingCount = await loader.pendingRemoteKeyCountForTesting
        let startsBeforeRelease = await downloader.startedURLs.count
        XCTAssertEqual(pendingCount, 0, "Cancelled entries must not build up behind held downloads")
        XCTAssertEqual(startsBeforeRelease, 4)
        try await downloader.releaseAll(data: Data("logo".utf8))
        for task in active { _ = await task.value }
    }

    func testFileLogoLoaderAcceptsExactLimitAndRejectsOneByteOver() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let exactURL = directory.appendingPathComponent("exact.png")
        let oversizedURL = directory.appendingPathComponent("oversized.png")
        try Data(repeating: 0x44, count: maximumByteCount).write(to: exactURL)
        try Data(repeating: 0x45, count: maximumByteCount + 1).write(to: oversizedURL)
        let loader = LiveChannelLogoDataLoader(
            downloader: UnexpectedChannelLogoDownloader(),
            fileManager: .default
        )

        let exact = await loader.data(
            for: exactURL,
            maximumByteCount: maximumByteCount
        )
        let oversized = await loader.data(
            for: oversizedURL,
            maximumByteCount: maximumByteCount
        )

        XCTAssertEqual(exact?.count, maximumByteCount)
        XCTAssertNil(oversized)
    }

    func testRemoteLogoLoaderRejectsMismatchedReportedByteCountsAndDeletesTemporaryFiles() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let payload = Data("logo".utf8)
        let cases: [(name: String, reportedByteCount: Int64)] = [
            ("under-reported", Int64(payload.count - 1)),
            ("over-reported", Int64(payload.count + 1)),
        ]

        for testCase in cases {
            let temporaryFileURL = directory.appendingPathComponent(testCase.name)
            try payload.write(to: temporaryFileURL)
            let loader = LiveChannelLogoDataLoader(
                downloader: FixedDownloadedResourceChannelLogoDownloader(
                    resource: DownloadedResource(
                        temporaryFileURL: temporaryFileURL,
                        byteCount: testCase.reportedByteCount,
                        responseURL: URL(string: "https://images.example/\(testCase.name).png")!
                    )
                ),
                fileManager: .default
            )
            let remoteURL = try XCTUnwrap(
                URL(string: "https://images.example/\(testCase.name).png")
            )

            let data = await loader.data(
                for: remoteURL,
                maximumByteCount: maximumByteCount
            )

            XCTAssertNil(data, testCase.name)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: temporaryFileURL.path),
                testCase.name
            )
        }
    }

    func testFastFailInMemoryLoaderClassifiesSuccessClientErrorServerErrorAndOversized() async throws {
        StubURLProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let loader = LiveChannelLogoDataLoader.makeFastFail(configuration: configuration)

        let okURL = URL(string: "https://images.example/fast-ok.png")!
        StubURLProtocol.enqueue(.init(
            response: .http(statusCode: 200),
            chunks: [Data("png".utf8)]
        ))
        let okResult = await loader.loadData(for: okURL, maximumByteCount: 16)
        XCTAssertEqual(okResult, .data(Data("png".utf8)))

        let notFoundURL = URL(string: "https://images.example/fast-404.png")!
        StubURLProtocol.enqueue(.init(response: .http(statusCode: 404)))
        let notFoundResult = await loader.loadData(for: notFoundURL, maximumByteCount: 16)
        XCTAssertEqual(notFoundResult, .failed(.permanent))

        let serverErrorURL = URL(string: "https://images.example/fast-503.png")!
        StubURLProtocol.enqueue(.init(response: .http(statusCode: 503)))
        let serverErrorResult = await loader.loadData(for: serverErrorURL, maximumByteCount: 16)
        XCTAssertEqual(serverErrorResult, .failed(.transient))

        let oversizedURL = URL(string: "https://images.example/fast-oversized.png")!
        StubURLProtocol.enqueue(.init(
            response: .http(statusCode: 200),
            chunks: [Data(repeating: 0x41, count: 32)]
        ))
        let oversizedResult = await loader.loadData(for: oversizedURL, maximumByteCount: 16)
        XCTAssertEqual(oversizedResult, .failed(.permanent))
    }

    func testFastFailInMemoryLoaderHandlesSchemesDeclaredLengthNonHTTPRedirectAndCancellation() async throws {
        StubURLProtocol.reset()
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let localFile = directory.appendingPathComponent("local-logo.png")
        try Data("local".utf8).write(to: localFile)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let loader = LiveChannelLogoDataLoader.makeFastFail(configuration: configuration)

        // file:// reads locally without issuing HTTP requests.
        let localResult = await loader.loadData(for: localFile, maximumByteCount: 16)
        XCTAssertEqual(localResult, .data(Data("local".utf8)))
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)

        // Unsupported scheme & zero byte limit fail permanently without network requests.
        let unsupportedResult = await loader.loadData(
            for: URL(string: "ftp://images.example/logo.png")!,
            maximumByteCount: 16
        )
        XCTAssertEqual(unsupportedResult, .failed(.permanent))
        let zeroLimitResult = await loader.loadData(
            for: URL(string: "https://images.example/zero.png")!,
            maximumByteCount: 0
        )
        XCTAssertEqual(zeroLimitResult, .failed(.permanent))
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)

        // Declared Content-Length over byte limit cancels before reading body.
        let declaredTooLargeURL = URL(string: "https://images.example/declared-large.png")!
        StubURLProtocol.enqueue(.init(
            response: .http(statusCode: 200, headers: ["Content-Length": "32"]),
            chunks: [Data(repeating: 0x41, count: 32)]
        ))
        let declaredResult = await loader.loadData(for: declaredTooLargeURL, maximumByteCount: 16)
        XCTAssertEqual(declaredResult, .failed(.permanent))

        // Non-HTTP response fails permanently.
        let nonHTTPURL = URL(string: "https://images.example/non-http.png")!
        StubURLProtocol.enqueue(.init(response: .nonHTTP))
        let nonHTTPResult = await loader.loadData(for: nonHTTPURL, maximumByteCount: 16)
        XCTAssertEqual(nonHTTPResult, .failed(.permanent))

        // Redirect to a non-HTTP scheme is rejected as permanent.
        let badRedirectURL = URL(string: "https://images.example/bad-redirect.png")!
        StubURLProtocol.enqueue(.init(
            response: .redirect(statusCode: 302, location: URL(string: "file:///etc/passwd")!)
        ))
        let redirectResult = await loader.loadData(for: badRedirectURL, maximumByteCount: 16)
        XCTAssertEqual(redirectResult, .failed(.permanent))

        // Cancelling an in-flight fast-fail fetch returns .failed(.cancelled).
        let gate = StubURLProtocol.ChunkDeliveryGate {}
        defer { gate.release() }
        let cancelURL = URL(string: "https://images.example/cancel-fast.png")!
        let requestsBeforeCancel = StubURLProtocol.requests.count
        StubURLProtocol.enqueue(.init(
            response: .http(statusCode: 200),
            chunks: [Data("delayed".utf8)],
            chunkDeliveryGates: [0: gate]
        ))
        let fetchTask = Task { await loader.loadData(for: cancelURL, maximumByteCount: 16) }
        let started = await waitForCondition {
            StubURLProtocol.requests.count > requestsBeforeCancel
        }
        XCTAssertTrue(started)
        fetchTask.cancel()
        let cancelResult = await fetchTask.value
        XCTAssertEqual(cancelResult, .failed(.cancelled))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "ChannelLogoDataLoaderTests-\(UUID().uuidString)",
            isDirectory: true
        )
    }

    private func waitForCondition(
        _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if await condition() { return true }
            await Task.yield()
        }
        return false
    }
}

private actor HoldingChannelLogoDownloader: BoundedHTTPDownloading {
    private struct Pending {
        let url: URL
        let continuation: CheckedContinuation<DownloadedResource, any Error>
    }

    let directory: URL
    private var pending: [Pending] = []
    private var requests: [URL] = []
    private var countWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var releasedData: Data?

    init(directory: URL) {
        self.directory = directory
    }

    var startedURLs: [URL] { requests }

    func waitForDownloadCount(_ count: Int) async {
        guard requests.count < count else { return }
        await withCheckedContinuation { continuation in
            countWaiters.append((count: count, continuation: continuation))
        }
    }

    func download(url: URL, byteLimit: Int64) async throws -> DownloadedResource {
        _ = byteLimit
        return try await withCheckedThrowingContinuation { continuation in
            requests.append(url)
            let satisfied = countWaiters.filter { $0.count <= requests.count }
            countWaiters.removeAll { $0.count <= requests.count }
            for waiter in satisfied {
                waiter.continuation.resume()
            }
            if let releasedData {
                do {
                    continuation.resume(returning: try makeResource(data: releasedData, responseURL: url))
                } catch {
                    continuation.resume(throwing: error)
                }
            } else {
                pending.append(Pending(url: url, continuation: continuation))
            }
        }
    }

    func releaseFirst(data: Data) throws {
        guard !pending.isEmpty else { return }
        let item = pending.removeFirst()
        do {
            item.continuation.resume(returning: try makeResource(data: data, responseURL: item.url))
        } catch {
            item.continuation.resume(throwing: error)
            throw error
        }
    }

    func releaseAll(data: Data) throws {
        releasedData = data
        while !pending.isEmpty {
            try releaseFirst(data: data)
        }
    }

    private func makeResource(data: Data, responseURL: URL) throws -> DownloadedResource {
        let fileURL = directory.appendingPathComponent(UUID().uuidString)
        try data.write(to: fileURL)
        return DownloadedResource(
            temporaryFileURL: fileURL, byteCount: Int64(data.count),
            responseURL: responseURL
        )
    }
}

private struct UnexpectedChannelLogoDownloader: BoundedHTTPDownloading {
    func download(url: URL, byteLimit: Int64) async throws -> DownloadedResource {
        _ = url
        _ = byteLimit
        throw UnexpectedChannelLogoDownloaderError.called
    }
}

private struct FixedDownloadedResourceChannelLogoDownloader: BoundedHTTPDownloading {
    let resource: DownloadedResource

    func download(url: URL, byteLimit: Int64) async throws -> DownloadedResource {
        _ = url
        _ = byteLimit
        return resource
    }
}

private enum UnexpectedChannelLogoDownloaderError: Error {
    case called
}
