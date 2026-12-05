// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Darwin
import Foundation
import SwiftData
@testable import VPlayerCore

final class E2ETemporaryWorkspace: @unchecked Sendable {
    let rootURL: URL
    let storeURL: URL
    let recoveryURL: URL
    let logoCacheURL: URL
    let defaultsSuiteName: String

    init(prefix: String = "vplayer-e2e") throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        rootURL = base
        storeURL = base.appendingPathComponent("VPlayerE2E.store")
        recoveryURL = base.appendingPathComponent("Recovery", isDirectory: true)
        logoCacheURL = base.appendingPathComponent("LogoCache", isDirectory: true)
        defaultsSuiteName = "com.vplayer.e2e.\(UUID().uuidString)"
    }

    func makePersistentContainer() throws -> ModelContainer {
        try VPlayerModelContainer.make(
            persistentStoreURL: storeURL,
            recoveryRootURL: recoveryURL
        )
    }

    func makePersistentStore() throws -> (container: ModelContainer, store: SwiftDataLibraryStore) {
        let container = try makePersistentContainer()
        let store = SwiftDataLibraryStore(modelContainer: container)
        return (container, store)
    }

    func makeUserDefaults() -> UserDefaults {
        UserDefaults(suiteName: defaultsSuiteName) ?? .standard
    }

    @MainActor
    func makeIsolatedLogoCache(
        dataLoader: any ChannelLogoDataLoading = LiveChannelLogoDataLoader.makeFastFail()
    ) -> ChannelLogoCache {
        ChannelLogoCache(
            dataLoader: dataLoader,
            imageDecoder: ChannelLogoImageDecoder(),
            cacheDirectory: logoCacheURL
        )
    }

    func cleanup() {
        UserDefaults(suiteName: defaultsSuiteName)?.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: rootURL)
    }

    deinit {
        cleanup()
    }
}

/// 轻量级本机回环 HTTP 服务器：用于将本地 `.m3u` 文件以标准 HTTP 形态交付 `RefreshCoordinator`，
/// 或在异常场景中提供确定性的 HTTP 404/503 端点。
final class E2ELoopbackHTTPServer: @unchecked Sendable {
    struct RouteResponse: Sendable {
        let statusCode: Int
        let contentType: String
        let body: Data
    }

    let port: UInt16
    private let listenFD: Int32
    private let routes: [String: RouteResponse]
    private let lock = NSLock()
    private var stopped = false
    private let queue = DispatchQueue(label: "com.vplayer.e2e.loopback", qos: .utility)

    init(routes: [String: RouteResponse]) throws {
        self.routes = routes
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(.EIO)
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    deinit {
        stop()
    }

    func url(for path: String) -> URL {
        let normalized = path.hasPrefix("/") ? path : "/\(path)"
        return URL(string: "http://127.0.0.1:\(port)\(normalized)")!
    }

    func stop() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if shouldClose {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func acceptLoop() {
        while !isStopped() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if isStopped() { return }
                continue
            }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let bytesRead = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        guard bytesRead > 0 else { return }
        let requestText = String(decoding: buffer.prefix(bytesRead), as: UTF8.self)
        let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
        let cleanPath = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        let response = routes[cleanPath] ?? RouteResponse(
            statusCode: 404,
            contentType: "text/plain; charset=utf-8",
            body: Data("Not Found".utf8)
        )
        let reason: String
        switch response.statusCode {
        case 200: reason = "OK"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 503: reason = "Service Unavailable"
        default: reason = "Status"
        }
        let header = "HTTP/1.1 \(response.statusCode) \(reason)\r\n"
            + "Content-Type: \(response.contentType)\r\n"
            + "Content-Length: \(response.body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(response.body)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalSent = 0
            while totalSent < raw.count {
                let written = Darwin.send(clientFD, base.advanced(by: totalSent), raw.count - totalSent, 0)
                if written <= 0 { break }
                totalSent += written
            }
        }
    }
}
