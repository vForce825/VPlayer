// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Darwin
import Foundation
@testable import VPlayerCore

enum E2EStreamCategory: String, Sendable, CaseIterable {
    case httpUdpxyTS = "http-udpxy-ts"
    case uhd4KTS = "uhd-4k-ts"
    case httpHLS = "http-hls"
    case httpsHLS = "https-hls"
    case ipv6HLS = "ipv6-hls"
    case otherHTTP = "other-http"
    case unsupportedProtocol = "unsupported-protocol"
}

enum E2EPayloadKind: String, Sendable, Equatable {
    case mpegTS = "mpeg-ts"
    case hlsMaster = "hls-master"
    case hlsMedia = "hls-media"
    case other = "other"
}

enum E2EHTTPPrecheckResult: Sendable, Equatable {
    case reachable(statusCode: Int, contentType: String?, payloadKind: E2EPayloadKind, elapsedSeconds: Double)
    case httpError(statusCode: Int, elapsedSeconds: Double)
    case transportError(domain: String, code: Int, elapsedSeconds: Double)

    var isReachablePlayable: Bool {
        if case let .reachable(statusCode, _, _, _) = self {
            return (200..<300).contains(statusCode)
        }
        return false
    }

    var summaryLabel: String {
        switch self {
        case let .reachable(code, _, kind, elapsed):
            return "http_\(code)_\(kind.rawValue)_\(String(format: "%.2fs", elapsed))"
        case let .httpError(code, elapsed):
            return "http_error_\(code)_\(String(format: "%.2fs", elapsed))"
        case let .transportError(domain, code, elapsed):
            return "transport_\(domain)_\(code)_\(String(format: "%.2fs", elapsed))"
        }
    }
}

struct E2EClassifiedChannel: Sendable {
    let index: Int
    let channel: Channel
    let category: E2EStreamCategory

    var opaqueTag: String {
        E2ERedaction.opaqueTag(category: category.rawValue, index: index)
    }
}

struct E2ECandidateSelection: Sendable {
    let selected: E2EClassifiedChannel?
    let precheck: E2EHTTPPrecheckResult?
    let probedCount: Int
    let failureSummaries: [String]
}

enum E2EStreamClassifier {
    static func hostKind(for url: URL) -> String {
        guard let host = url.host, !host.isEmpty else { return "empty" }
        let stripped = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var ipv4 = in_addr()
        if inet_pton(AF_INET, stripped, &ipv4) == 1 { return "ipv4" }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, stripped, &ipv6) == 1 { return "ipv6" }
        return "domain"
    }

    static func classify(_ channel: Channel) -> E2EStreamCategory {
        let url = channel.streamURL
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            return .unsupportedProtocol
        }

        let kind = hostKind(for: url)
        let pathLower = url.path.lowercased()
        let isHLS = pathLower.hasSuffix(".m3u8") || pathLower.contains(".m3u8")
        if kind == "ipv6", isHLS {
            return .ipv6HLS
        }

        let isUHDNamed = matchesUHDHint(channel.displayName) || (channel.tvgName.map(matchesUHDHint) ?? false)
        let isUdpxyOrTS = pathLower.contains("/rtp/") || pathLower.contains("/udp/") || pathLower.hasSuffix(".ts")
        if isUHDNamed && (isUdpxyOrTS || !isHLS) {
            return .uhd4KTS
        }
        if isUdpxyOrTS {
            return .httpUdpxyTS
        }
        if isHLS {
            return scheme == "https" ? .httpsHLS : .httpHLS
        }
        return .otherHTTP
    }

    static func classifyAll(_ channels: [Channel]) -> [E2EClassifiedChannel] {
        channels.enumerated().map { index, channel in
            E2EClassifiedChannel(index: index, channel: channel, category: classify(channel))
        }
    }

    static func categoryCounts(_ classified: [E2EClassifiedChannel]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for item in classified {
            counts[item.category.rawValue, default: 0] += 1
        }
        return counts
    }

    static func logoFormatBucket(for url: URL?) -> String {
        guard let url else { return "missing" }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "png": return "png"
        case "jpg", "jpeg": return "jpg"
        case "webp": return "webp"
        case "svg": return "svg"
        case "": return "no-ext"
        default: return "other-\(ext)"
        }
    }

    static func sampleLogosByFormat(
        from channels: [Channel],
        maxPerFormat: Int
    ) -> [String: [Channel]] {
        var grouped: [String: [Channel]] = [:]
        for channel in channels {
            let bucket = logoFormatBucket(for: channel.logoURL)
            if grouped[bucket, default: []].count < max(1, maxPerFormat) {
                grouped[bucket, default: []].append(channel)
            }
        }
        return grouped
    }

    static func precheckStream(url: URL, timeoutSeconds: TimeInterval = 6) async -> E2EHTTPPrecheckResult {
        let started = ContinuousClock.now
        let probe = BoundedPrefixHTTPProbe(timeoutSeconds: timeoutSeconds, maximumBytes: 4_096)
        let outcome = await probe.fetchPrefix(url: url)
        let elapsed = E2EPlaylistLoader.durationSeconds(since: started)

        switch outcome {
        case let .httpStatus(code, contentType, prefix):
            guard (200..<300).contains(code) else {
                return .httpError(statusCode: code, elapsedSeconds: elapsed)
            }
            return .reachable(
                statusCode: code,
                contentType: contentType,
                payloadKind: classifyPayload(prefix: prefix, contentType: contentType),
                elapsedSeconds: elapsed
            )
        case let .transportError(domain, code):
            return .transportError(domain: domain, code: code, elapsedSeconds: elapsed)
        }
    }

    static func findPlayableCandidate(
        in classified: [E2EClassifiedChannel],
        matching categories: [E2EStreamCategory],
        overrideIndex: Int?,
        maxProbeCount: Int,
        preferredPayloadKinds: Set<E2EPayloadKind>? = nil,
        excludingChannelIDs: Set<String> = []
    ) async -> E2ECandidateSelection {
        var candidates: [E2EClassifiedChannel] = []
        if let overrideIndex, classified.indices.contains(overrideIndex) {
            let forced = classified[overrideIndex]
            if !excludingChannelIDs.contains(forced.channel.id) {
                candidates.append(forced)
            }
        }
        let matching = classified.filter {
            categories.contains($0.category) && !excludingChannelIDs.contains($0.channel.id)
        }
        let distributed = spreadSamples(from: matching, limit: max(1, maxProbeCount * 2))
        for item in distributed where !candidates.contains(where: { $0.index == item.index }) {
            candidates.append(item)
        }

        let probeBudget = max(1, maxProbeCount)
        var probed = 0
        var failureSummaries: [String] = []
        var fallbackCandidate: (E2EClassifiedChannel, E2EHTTPPrecheckResult)?

        for candidate in candidates {
            if probed >= probeBudget { break }
            probed += 1
            let result = await precheckStream(url: candidate.channel.streamURL)
            if case let .reachable(_, _, payloadKind, _) = result {
                if let preferredPayloadKinds {
                    if preferredPayloadKinds.contains(payloadKind) {
                        return E2ECandidateSelection(
                            selected: candidate,
                            precheck: result,
                            probedCount: probed,
                            failureSummaries: failureSummaries
                        )
                    }
                    if fallbackCandidate == nil {
                        fallbackCandidate = (candidate, result)
                    }
                } else {
                    return E2ECandidateSelection(
                        selected: candidate,
                        precheck: result,
                        probedCount: probed,
                        failureSummaries: failureSummaries
                    )
                }
            } else {
                failureSummaries.append("\(candidate.opaqueTag):\(result.summaryLabel)")
            }
        }

        if let fallbackCandidate {
            return E2ECandidateSelection(
                selected: fallbackCandidate.0,
                precheck: fallbackCandidate.1,
                probedCount: probed,
                failureSummaries: failureSummaries
            )
        }

        return E2ECandidateSelection(
            selected: nil,
            precheck: nil,
            probedCount: probed,
            failureSummaries: failureSummaries
        )
    }

    static func findFailingHTTPChannel(
        in classified: [E2EClassifiedChannel],
        overrideIndex: Int?,
        maxProbeCount: Int
    ) async -> (candidate: E2EClassifiedChannel, precheck: E2EHTTPPrecheckResult)? {
        var candidates: [E2EClassifiedChannel] = []
        if let overrideIndex, classified.indices.contains(overrideIndex) {
            candidates.append(classified[overrideIndex])
        }
        // 优先探测现实中常见的 IPv6 / 带鉴权查询参数的 HLS 候选，以便快速覆盖真实 403/不可达场景。
        let priority = classified.filter { $0.category == .ipv6HLS }
            + classified.filter { $0.category == .httpsHLS && ($0.channel.streamURL.query?.isEmpty == false) }
            + classified.filter { $0.category == .httpHLS && ($0.channel.streamURL.query?.isEmpty == false) }
        for item in spreadSamples(from: priority, limit: max(2, maxProbeCount * 2))
            where !candidates.contains(where: { $0.index == item.index }) {
            candidates.append(item)
        }

        for candidate in candidates.prefix(max(1, maxProbeCount * 2)) {
            let result = await precheckStream(url: candidate.channel.streamURL, timeoutSeconds: 5)
            if !result.isReachablePlayable {
                return (candidate, result)
            }
        }
        return nil
    }

    private static func matchesUHDHint(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper.contains("4K") || upper.contains("8K") || upper.contains("UHD") || upper.contains("HDR")
    }

    private static func spreadSamples(
        from items: [E2EClassifiedChannel],
        limit: Int
    ) -> [E2EClassifiedChannel] {
        guard items.count > limit, limit > 1 else { return Array(items.prefix(limit)) }
        var picked: [E2EClassifiedChannel] = []
        let step = Double(items.count - 1) / Double(limit - 1)
        var usedIndices = Set<Int>()
        for i in 0..<limit {
            let idx = min(items.count - 1, Int((Double(i) * step).rounded()))
            if usedIndices.insert(idx).inserted {
                picked.append(items[idx])
            }
        }
        return picked
    }

    private static func classifyPayload(prefix: Data, contentType: String?) -> E2EPayloadKind {
        if let text = String(data: prefix, encoding: .utf8), text.contains("#EXTM3U") {
            return text.contains("#EXT-X-STREAM-INF") ? .hlsMaster : .hlsMedia
        }
        if prefix.first == 0x47 {
            return .mpegTS
        }
        let ct = contentType?.lowercased() ?? ""
        if ct.contains("mpegurl") {
            return .hlsMedia
        }
        if ct.contains("mp2t") || ct.contains("video/mpeg") {
            return .mpegTS
        }
        return .other
    }
}

private enum PrefixFetchOutcome: Sendable {
    case httpStatus(code: Int, contentType: String?, prefix: Data)
    case transportError(domain: String, code: Int)
}

/// 仅读取 HTTP 响应头及前 `maximumBytes` 字节后立即取消连接，避免无限直播 MPEG-TS 流阻塞探测。
private final class BoundedPrefixHTTPProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let timeoutSeconds: TimeInterval
    private let maximumBytes: Int
    private let lock = NSLock()
    private var statusCode: Int?
    private var contentType: String?
    private var buffer = Data()
    private var continuation: CheckedContinuation<PrefixFetchOutcome, Never>?
    private var completed = false

    init(timeoutSeconds: TimeInterval, maximumBytes: Int) {
        self.timeoutSeconds = timeoutSeconds
        self.maximumBytes = maximumBytes
        super.init()
    }

    func fetchPrefix(url: URL) async -> PrefixFetchOutcome {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds + 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        request.setValue("VPlayerE2EProbe/1.0", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: request)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                lock.withLock {
                    continuation = cont
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
            self.finish(.transportError(domain: NSURLErrorDomain, code: URLError.cancelled.rawValue))
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finish(.transportError(domain: NSURLErrorDomain, code: URLError.badServerResponse.rawValue))
            completionHandler(.cancel)
            return
        }
        let shouldContinue = lock.withLock { () -> Bool in
            statusCode = http.statusCode
            contentType = http.value(forHTTPHeaderField: "Content-Type")
            return (200..<300).contains(http.statusCode)
        }
        if !shouldContinue {
            finish(.httpStatus(code: http.statusCode, contentType: http.value(forHTTPHeaderField: "Content-Type"), prefix: Data()))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let reachedLimit = lock.withLock { () -> (Bool, Int, String?, Data) in
            let remaining = max(0, maximumBytes - buffer.count)
            if remaining > 0 {
                buffer.append(data.prefix(remaining))
            }
            let done = buffer.count >= min(512, maximumBytes)
            return (done, statusCode ?? 200, contentType, buffer)
        }
        if reachedLimit.0 {
            dataTask.cancel()
            finish(.httpStatus(code: reachedLimit.1, contentType: reachedLimit.2, prefix: reachedLimit.3))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let state = lock.withLock { (statusCode, contentType, buffer) }
        if let code = state.0 {
            if (200..<300).contains(code), !state.2.isEmpty {
                finish(.httpStatus(code: code, contentType: state.1, prefix: state.2))
                return
            }
            if !(200..<300).contains(code) {
                finish(.httpStatus(code: code, contentType: state.1, prefix: state.2))
                return
            }
        }
        if let error {
            let nsError = error as NSError
            finish(.transportError(domain: nsError.domain, code: nsError.code))
        } else if let code = state.0 {
            finish(.httpStatus(code: code, contentType: state.1, prefix: state.2))
        } else {
            finish(.transportError(domain: NSURLErrorDomain, code: URLError.unknown.rawValue))
        }
    }

    private func finish(_ outcome: PrefixFetchOutcome) {
        let cont = lock.withLock { () -> CheckedContinuation<PrefixFetchOutcome, Never>? in
            guard !completed else { return nil }
            completed = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(returning: outcome)
    }
}
