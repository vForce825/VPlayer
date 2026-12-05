// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

@MainActor
final class URLSessionBoundedDownloaderTests: XCTestCase {
    nonisolated(unsafe) private var downloadsDirectory: URL!

    override func setUpWithError() throws {
        StubURLProtocol.reset()
        downloadsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "URLSessionBoundedDownloaderTests-\(UUID().uuidString)",
                isDirectory: true
            )
    }

    override func tearDownWithError() throws {
        StubURLProtocol.reset()
        if let downloadsDirectory {
            try? FileManager.default.removeItem(at: downloadsDirectory)
        }
    }

    func testRefreshRequestAdapterUsesExactResourceCaps() async {
        let url = URL(string: "https://example.test/resource")!
        let (downloader, _) = makeDownloader()

        for (resource, limit) in [
            (RefreshResource.playlist, Int64(10 * 1_024 * 1_024)),
            (.epg, Int64(200 * 1_024 * 1_024))
        ] {
            StubURLProtocol.enqueue(.init(
                response: .http(statusCode: 200, headers: ["Content-Length": "\(limit + 1)"])
            ))

            let error = await captureError {
                try await downloader.download(RemoteResourceRequest(url: url, resource: resource))
            }

            XCTAssertEqual(error as? RemoteDownloadError, .responseTooLarge(limit: limit))
        }
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testExactLimitSucceedsAcrossChunksAndTransfersFileOwnership() async throws {
        StubURLProtocol.enqueue(.init(chunks: [Data("1234".utf8), Data("567890".utf8)]))
        let (downloader, configuration) = makeDownloader()
        let boundedDownloader: any BoundedHTTPDownloading = downloader

        let result = try await boundedDownloader.download(url: request().url, byteLimit: 10)

        XCTAssertEqual(result.byteCount, 10)
        XCTAssertEqual(result.responseURL, request().url)
        XCTAssertEqual(try Data(contentsOf: result.temporaryFileURL), Data("1234567890".utf8))
        XCTAssertEqual(result.temporaryFileURL.deletingLastPathComponent(), downloadsDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryFileURL.path))
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 15)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 180)
        XCTAssertTrue(configuration.waitsForConnectivity)
        try FileManager.default.removeItem(at: result.temporaryFileURL)
    }

    func testSequentialDownloadsReuseOneSession() async throws {
        SessionIdentityURLProtocol.reset()
        defer { SessionIdentityURLProtocol.reset() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionIdentityURLProtocol.self]
        let downloader = URLSessionBoundedDownloader(
            configuration: configuration,
            downloadsDirectory: downloadsDirectory
        )

        for index in 0..<2 {
            let result = try await downloader.download(
                url: URL(string: "https://session-identity.example/logo-\(index).png")!,
                byteLimit: 16
            )
            XCTAssertEqual(try Data(contentsOf: result.temporaryFileURL), Data("logo".utf8))
            try FileManager.default.removeItem(at: result.temporaryFileURL)
        }

        let taskIdentifiers = SessionIdentityURLProtocol.taskIdentifiers
        XCTAssertEqual(taskIdentifiers.count, 2)
        XCTAssertEqual(taskIdentifiers, [1, 2], "同一 URLSession 的 taskIdentifier 应连续增长")
    }

    func testConcurrentDownloadsKeepTheirLimitsAndTemporaryFilesIndependent() async throws {
        let smallGate = StubURLProtocol.ChunkDeliveryGate {}
        StubURLProtocol.enqueue(.init(
            chunks: [Data("small".utf8)],
            callbackDelay: 0.001,
            chunkDeliveryGates: [0: smallGate]
        ))
        StubURLProtocol.enqueue(.init(
            chunks: [Data("large".utf8)],
            callbackDelay: 0.001
        ))
        let (downloader, _) = makeDownloader()
        let smallURL = URL(string: "https://example.test/small.png")!
        let largeURL = URL(string: "https://example.test/large.png")!

        let small = Task { try await downloader.download(url: smallURL, byteLimit: 4) }
        await waitUntil { StubURLProtocol.requests.count == 1 }
        let large = Task { try await downloader.download(url: largeURL, byteLimit: 5) }
        await waitUntil { StubURLProtocol.requests.count == 2 }
        smallGate.release()

        let smallError = await captureError { try await small.value }
        let largeResource = try await large.value

        XCTAssertEqual(smallError as? RemoteDownloadError, .responseTooLarge(limit: 4))
        XCTAssertEqual(try Data(contentsOf: largeResource.temporaryFileURL), Data("large".utf8))
        try FileManager.default.removeItem(at: largeResource.temporaryFileURL)
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testUnknownLengthOverflowFailsAtElevenBytesAndRemovesPartialFile() async {
        StubURLProtocol.enqueue(.init(chunks: [Data("123456".utf8), Data("78901".utf8)]))
        let (downloader, _) = makeDownloader()

        let error = await captureError {
            try await downloader.download(url: self.request().url, byteLimit: 10)
        }

        XCTAssertEqual(error as? RemoteDownloadError, .responseTooLarge(limit: 10))
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testBodyIsWrittenWhileCompletionConsumerIsNotRunning() async throws {
        let (delegate, stream, fileURL, _) = try makeDelegate(byteLimit: 512 * 1_024)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request().url)
        let response = HTTPURLResponse(url: request().url, statusCode: 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        delegate.urlSession(session, dataTask: task, didReceive: response) { _ in }
        for _ in 0..<512 {
            delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 7, count: 1_024))
        }
        // 在读取异步结果之前就应完成落盘，正文不能等待消费者再检查或写入。
        XCTAssertEqual(try Data(contentsOf: fileURL).count, 512 * 1_024)
        delegate.urlSession(session, task: task, didCompleteWithError: nil)
        var iterator = stream.makeAsyncIterator()
        let result = try await iterator.next()
        XCTAssertEqual(result?.byteCount, 512 * 1_024)
        let end = try await iterator.next()
        XCTAssertNil(end)
    }

    func testBurstOverflowIsRejectedAtReceptionAndLateCallbacksCannotWrite() async throws {
        let (delegate, stream, fileURL, handle) = try makeDelegate(byteLimit: 1_024)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request().url)
        let response = HTTPURLResponse(url: request().url, statusCode: 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        delegate.urlSession(session, dataTask: task, didReceive: response) { _ in }
        delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 1, count: 512))
        for _ in 0..<512 {
            delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 2, count: 64 * 1_024))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL).count, 512)
        XCTAssertThrowsError(try handle.write(contentsOf: Data([0])))
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        let error = await captureError {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }
        XCTAssertEqual(error as? RemoteDownloadError, .responseTooLarge(limit: 1_024))
    }

    func testFileWriteFailureSurvivesSubsequentCancellation() async throws {
        let (delegate, stream, _, handle) = try makeDelegate(byteLimit: 1_024)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request().url)
        let response = HTTPURLResponse(url: request().url, statusCode: 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        delegate.urlSession(session, dataTask: task, didReceive: response) { _ in }
        try handle.close()
        delegate.urlSession(session, dataTask: task, didReceive: Data([1]))
        delegate.cancel()
        let error = await captureError {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }
        XCTAssertEqual((error as NSError?)?.domain, NSCocoaErrorDomain)
    }

    func testDataWithoutResponseAndCompletionWithoutResponseFailAsInvalidResponse() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let (dataDelegate, dataStream, _, _) = try makeDelegate(byteLimit: 1_024)
        let dataTask = session.dataTask(with: request().url)
        dataDelegate.urlSession(session, dataTask: dataTask, didReceive: Data([1, 2, 3]))
        let dataError = await captureError {
            var iterator = dataStream.makeAsyncIterator()
            return try await iterator.next()
        }
        XCTAssertEqual(dataError as? RemoteDownloadError, .invalidResponse)

        let (completeDelegate, completeStream, _, _) = try makeDelegate(byteLimit: 1_024)
        let completeTask = session.dataTask(with: request().url)
        completeDelegate.urlSession(session, task: completeTask, didCompleteWithError: nil)
        let completeError = await captureError {
            var iterator = completeStream.makeAsyncIterator()
            return try await iterator.next()
        }
        XCTAssertEqual(completeError as? RemoteDownloadError, .invalidResponse)
    }

    func testDeclaredLengthOverLimitRejectsBeforeWritingBody() async {
        StubURLProtocol.enqueue(.init(
            response: .http(statusCode: 200, headers: ["Content-Length": "11"]),
            chunks: [Data("12345678901".utf8)]
        ))
        let (downloader, _) = makeDownloader()

        let error = await captureError {
            try await downloader.download(url: self.request().url, byteLimit: 10)
        }

        XCTAssertEqual(error as? RemoteDownloadError, .responseTooLarge(limit: 10))
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testHTTPErrorAndNonHTTPResponseAreRejectedAndCleaned() async {
        StubURLProtocol.enqueue(.init(response: .http(statusCode: 500), chunks: [Data("secret".utf8)]))
        StubURLProtocol.enqueue(.init(response: .nonHTTP, chunks: [Data("body".utf8)]))
        let (downloader, _) = makeDownloader()

        let httpError = await captureError {
            try await downloader.download(url: self.request().url, byteLimit: 10)
        }
        let invalidError = await captureError {
            try await downloader.download(url: self.request().url, byteLimit: 10)
        }

        XCTAssertEqual(httpError as? RemoteDownloadError, .httpStatus(500))
        XCTAssertEqual(invalidError as? RemoteDownloadError, .invalidResponse)
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testCancellationClosesAndRemovesPartialFile() async {
        let lateChunkAttempted = expectation(description: "Released gate checked stopped state")
        let gate = StubURLProtocol.ChunkDeliveryGate {
            lateChunkAttempted.fulfill()
        }
        StubURLProtocol.enqueue(.init(
            chunks: [Data("partial".utf8), Data("late".utf8)],
            completes: false,
            callbackDelay: 0.001,
            chunkDeliveryGates: [1: gate]
        ))
        let (downloader, _) = makeDownloader()
        let operation = Task { try await downloader.download(url: self.request().url, byteLimit: 100) }
        await waitUntil { StubURLProtocol.deliveredChunkCount == 1 }

        operation.cancel()
        let error = await captureError { try await operation.value }
        await waitUntil { StubURLProtocol.stopLoadingCount >= 1 }
        gate.release()
        await fulfillment(of: [lateChunkAttempted], timeout: 2)

        XCTAssertEqual(error as? RemoteDownloadError, .cancelled)
        XCTAssertEqual(StubURLProtocol.deliveredChunkCount, 1)
        XCTAssertGreaterThanOrEqual(StubURLProtocol.stopLoadingCount, 1)
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testNonRemoteSchemeIsRejectedWithoutStartingURLSession() async {
        let (downloader, _) = makeDownloader()
        let fileURL = URL(fileURLWithPath: "/tmp/list.m3u")

        let error = await captureError {
            try await downloader.download(url: fileURL, byteLimit: 10)
        }

        XCTAssertEqual(error as? RemoteDownloadError, .invalidResponse)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testValidRemoteRedirectIsFollowedAndDownloaded() async throws {
        let redirectedURL = URL(string: "https://cdn.example.test/list.m3u")!
        StubURLProtocol.enqueue(.init(response: .redirect(location: redirectedURL)))
        StubURLProtocol.enqueue(.init(chunks: [Data("redirected".utf8)]))
        let (downloader, _) = makeDownloader()

        let result = try await downloader.download(url: request().url, byteLimit: 10)

        XCTAssertEqual(try Data(contentsOf: result.temporaryFileURL), Data("redirected".utf8))
        XCTAssertEqual(result.responseURL, redirectedURL)
        XCTAssertEqual(StubURLProtocol.requests.compactMap(\.url), [request().url, redirectedURL])
        try FileManager.default.removeItem(at: result.temporaryFileURL)
    }

    func testRedirectedPlaylistResolvesRelativeStreamsAndLogosAndKeepsOriginalSubscription() async throws {
        let originalURL = URL(string: "https://origin.example/api/list.m3u")!
        let finalURL = URL(string: "https://cdn.example/package/channels/list.m3u")!
        let payload = Data("""
        #EXTM3U
        #EXTINF:-1 tvg-logo="../logos/news.png",News
        live/news.ts
        """.utf8)
        let container = try VPlayerModelContainer.make(inMemory: true)
        let repository = SwiftDataLibraryStore(modelContainer: container)
        let input = try SourceProfileInput(
            name: "Redirected",
            m3uURLString: originalURL.absoluteString,
            epgURLString: "https://origin.example/guide.xml",
            m3uRefreshInterval: .sixHours,
            epgRefreshInterval: .daily
        ).validated()
        let profile = try await repository.createProfile(input, now: Date())
        let (downloader, _) = makeDownloader()
        let coordinator = RefreshCoordinator(repository: repository, downloader: downloader)
        var firstChannelID: String?

        for _ in 0..<2 {
            StubURLProtocol.enqueue(.init(response: .redirect(location: finalURL)))
            StubURLProtocol.enqueue(.init(chunks: [payload]))
            let outcomes = await coordinator.refresh(
                profileID: profile.id, resources: [.playlist], trigger: .manual
            )
            XCTAssertEqual(outcomes.map(\.succeeded), [true])
            let channels = try await repository.channels(profileID: profile.id)
            let channel = try XCTUnwrap(channels.first)
            XCTAssertEqual(channels.count, 1)
            XCTAssertEqual(channel.streamURL.absoluteString,
                           "https://cdn.example/package/channels/live/news.ts")
            XCTAssertEqual(channel.logoURL?.absoluteString,
                           "https://cdn.example/package/logos/news.png")
            if let firstChannelID { XCTAssertEqual(channel.id, firstChannelID) }
            firstChannelID = channel.id
            let profiles = try await repository.profiles()
            XCTAssertEqual(profiles.first?.m3uURL, originalURL)
            XCTAssertEqual(profiles.first?.m3uStatus.state, .succeeded)
        }
        XCTAssertEqual(StubURLProtocol.requests.compactMap(\.url),
                       [originalURL, finalURL, originalURL, finalURL])
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testFileCustomAndHostlessRedirectsAreRejectedBeforeWriting() async {
        let invalidTargets = [
            URL(fileURLWithPath: "/tmp/redirected-list.m3u"),
            URL(string: "vplayer://receiver/list.m3u")!,
            URL(string: "https:/missing-host/list.m3u")!
        ]

        for target in invalidTargets {
            StubURLProtocol.enqueue(.init(response: .redirect(location: target)))
            let (downloader, _) = makeDownloader()

            let error = await captureError {
                try await downloader.download(url: self.request().url, byteLimit: 10)
            }

            XCTAssertEqual(error as? RemoteDownloadError, .invalidResponse, target.absoluteString)
            await assertDownloadsDirectoryBecomesEmpty()
        }
        XCTAssertEqual(StubURLProtocol.requests.count, invalidTargets.count)
    }

    func testFinalHTTPResponseURLMustRemainRemoteBeforeWriting() async {
        StubURLProtocol.enqueue(.init(
            response: .httpAt(
                url: URL(fileURLWithPath: "/tmp/final-list.m3u"),
                statusCode: 200
            ),
            chunks: [Data("must-not-be-written".utf8)]
        ))
        let (downloader, _) = makeDownloader()

        let error = await captureError {
            try await downloader.download(url: self.request().url, byteLimit: 100)
        }

        XCTAssertEqual(error as? RemoteDownloadError, .invalidResponse)
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testNonpositiveByteLimitIsRejectedWithoutStartingURLSession() async {
        let (downloader, _) = makeDownloader()

        for limit: Int64 in [0, -1] {
            let error = await captureError {
                try await downloader.download(url: self.request().url, byteLimit: limit)
            }

            XCTAssertEqual(error as? RemoteDownloadError, .invalidResponse)
        }

        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        await assertDownloadsDirectoryBecomesEmpty()
    }

    func testDefaultDownloadsDirectoryIsScopedToCurrentLaunchSubdirectory() {
        let directory = URLSessionBoundedDownloader.defaultDownloadsDirectory()
        XCTAssertEqual(directory.lastPathComponent, URLSessionBoundedDownloader.launchDirectoryName)
        XCTAssertEqual(directory.deletingLastPathComponent().lastPathComponent, "VPlayerDownloads")
    }

    func testPurgeOrphanedDownloadsRemovesSiblingsWhilePreservingActiveLaunchDirectory() throws {
        let fm = FileManager.default
        let root = downloadsDirectory.appendingPathComponent("VPlayerDownloadsRoot", isDirectory: true)
        let activeDir = root.appendingPathComponent("active-launch", isDirectory: true)
        let staleDir = root.appendingPathComponent("stale-launch", isDirectory: true)
        let legacyLooseFile = root.appendingPathComponent("legacy-orphan.tmp")
        let activeFile = activeDir.appendingPathComponent("in-progress.tmp")
        let staleFile = staleDir.appendingPathComponent("crashed.tmp")

        try fm.createDirectory(at: activeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: staleDir, withIntermediateDirectories: true)
        try Data("active".utf8).write(to: activeFile)
        try Data("stale".utf8).write(to: staleFile)
        try Data("legacy".utf8).write(to: legacyLooseFile)

        URLSessionBoundedDownloader.purgeOrphanedDownloads(
            in: root,
            keepingDirectoryNamed: "active-launch",
            fileManager: fm
        )

        XCTAssertTrue(fm.fileExists(atPath: activeDir.path))
        XCTAssertTrue(fm.fileExists(atPath: activeFile.path))
        XCTAssertFalse(fm.fileExists(atPath: staleDir.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyLooseFile.path))

        // 根目录不存在时公开静态方法也应安全无副作用。
        URLSessionBoundedDownloader.purgeOrphanedDownloads(
            in: downloadsDirectory.appendingPathComponent("NonExistentRoot", isDirectory: true),
            keepingDirectoryNamed: "active-launch",
            fileManager: fm
        )
    }

    private func makeDelegate(byteLimit: Int64) throws -> (
        URLSessionBoundedDownloader.SingleDownloadDelegate,
        AsyncThrowingStream<DownloadedResource, any Error>, URL, FileHandle
    ) {
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        let fileURL = downloadsDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: fileURL)
        let handle = try FileHandle(forWritingTo: fileURL)
        let (stream, continuation) = AsyncThrowingStream<DownloadedResource, any Error>
            .makeStream(bufferingPolicy: .bufferingOldest(1))
        return (URLSessionBoundedDownloader.SingleDownloadDelegate(
            byteLimit: byteLimit, fileURL: fileURL, fileHandle: handle,
            continuation: continuation
        ), stream, fileURL, handle)
    }

    private func makeDownloader() -> (URLSessionBoundedDownloader, URLSessionConfiguration) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return (
            URLSessionBoundedDownloader(
                configuration: configuration,
                downloadsDirectory: downloadsDirectory
            ),
            configuration
        )
    }

    private func request() -> RemoteResourceRequest {
        RemoteResourceRequest(
            url: URL(string: "https://example.test/list.m3u")!,
            resource: .playlist
        )
    }

    private func downloadedFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: downloadsDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
    }

    private func assertDownloadsDirectoryBecomesEmpty(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await waitUntil { self.downloadedFiles().isEmpty }
        XCTAssertTrue(downloadedFiles().isEmpty, file: file, line: line)
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func captureError<T>(
        _ operation: () async throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> (any Error)? {
        do {
            _ = try await operation()
            XCTFail("Expected operation to throw", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }
}

private final class SessionIdentityURLProtocol: URLProtocol, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var identifiers: [Int] = []

        func append(_ identifier: Int) {
            lock.withLock { identifiers.append(identifier) }
        }

        var snapshot: [Int] {
            lock.withLock { identifiers }
        }

        func reset() {
            lock.withLock { identifiers.removeAll() }
        }
    }

    private static let state = State()

    static var taskIdentifiers: [Int] { state.snapshot }
    static func reset() { state.reset() }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "session-identity.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.state.append(task?.taskIdentifier ?? -1)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200,
            httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("logo".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
