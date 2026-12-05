// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CryptoKit
import Foundation
import XCTest
@testable import VPlayerCore

enum E2EPlaylistInput: Sendable, Equatable {
    case remoteURL(URL)
    case localFile(URL)
}

struct E2ETimeoutSettings: Codable, Sendable, Equatable {
    var playlistDownloadSeconds: Double = 20
    var epgDownloadSeconds: Double = 30
    var streamStartupSeconds: Double = 25
    var steadyPlaybackSeconds: Double = 5
    var channelSwitchSeconds: Double = 25
    var errorFailureSeconds: Double = 20

    init(
        playlistDownloadSeconds: Double = 20,
        epgDownloadSeconds: Double = 30,
        streamStartupSeconds: Double = 25,
        steadyPlaybackSeconds: Double = 5,
        channelSwitchSeconds: Double = 25,
        errorFailureSeconds: Double = 20
    ) {
        self.playlistDownloadSeconds = playlistDownloadSeconds
        self.epgDownloadSeconds = epgDownloadSeconds
        self.streamStartupSeconds = streamStartupSeconds
        self.steadyPlaybackSeconds = steadyPlaybackSeconds
        self.channelSwitchSeconds = channelSwitchSeconds
        self.errorFailureSeconds = errorFailureSeconds
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        playlistDownloadSeconds = try container.decodeIfPresent(Double.self, forKey: .playlistDownloadSeconds) ?? 20
        epgDownloadSeconds = try container.decodeIfPresent(Double.self, forKey: .epgDownloadSeconds) ?? 30
        streamStartupSeconds = try container.decodeIfPresent(Double.self, forKey: .streamStartupSeconds) ?? 25
        steadyPlaybackSeconds = try container.decodeIfPresent(Double.self, forKey: .steadyPlaybackSeconds) ?? 5
        channelSwitchSeconds = try container.decodeIfPresent(Double.self, forKey: .channelSwitchSeconds) ?? 25
        errorFailureSeconds = try container.decodeIfPresent(Double.self, forKey: .errorFailureSeconds) ?? 20
    }
}

struct E2ESamplingSettings: Codable, Sendable, Equatable {
    var maxProbeCandidatesPerCategory: Int = 3
    var maxLogoSamplesPerFormat: Int = 2
    var enableInterlacedYADIFCheck: Bool = true
    var enable4KHEVCCheck: Bool = true
    var enableHLSCheck: Bool = true
    var enableErrorAndProtocolCheck: Bool = true

    init(
        maxProbeCandidatesPerCategory: Int = 3,
        maxLogoSamplesPerFormat: Int = 2,
        enableInterlacedYADIFCheck: Bool = true,
        enable4KHEVCCheck: Bool = true,
        enableHLSCheck: Bool = true,
        enableErrorAndProtocolCheck: Bool = true
    ) {
        self.maxProbeCandidatesPerCategory = maxProbeCandidatesPerCategory
        self.maxLogoSamplesPerFormat = maxLogoSamplesPerFormat
        self.enableInterlacedYADIFCheck = enableInterlacedYADIFCheck
        self.enable4KHEVCCheck = enable4KHEVCCheck
        self.enableHLSCheck = enableHLSCheck
        self.enableErrorAndProtocolCheck = enableErrorAndProtocolCheck
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maxProbeCandidatesPerCategory = try container.decodeIfPresent(Int.self, forKey: .maxProbeCandidatesPerCategory) ?? 3
        maxLogoSamplesPerFormat = try container.decodeIfPresent(Int.self, forKey: .maxLogoSamplesPerFormat) ?? 2
        enableInterlacedYADIFCheck = try container.decodeIfPresent(Bool.self, forKey: .enableInterlacedYADIFCheck) ?? true
        enable4KHEVCCheck = try container.decodeIfPresent(Bool.self, forKey: .enable4KHEVCCheck) ?? true
        enableHLSCheck = try container.decodeIfPresent(Bool.self, forKey: .enableHLSCheck) ?? true
        enableErrorAndProtocolCheck = try container.decodeIfPresent(Bool.self, forKey: .enableErrorAndProtocolCheck) ?? true
    }
}

struct E2EChannelOverrides: Codable, Sendable, Equatable {
    var interlacedIndex: Int?
    var uhd4kIndex: Int?
    var hlsIndex: Int?
    var unreachableIndex: Int?

    init(
        interlacedIndex: Int? = nil,
        uhd4kIndex: Int? = nil,
        hlsIndex: Int? = nil,
        unreachableIndex: Int? = nil
    ) {
        self.interlacedIndex = interlacedIndex
        self.uhd4kIndex = uhd4kIndex
        self.hlsIndex = hlsIndex
        self.unreachableIndex = unreachableIndex
    }
}

private struct RawE2EConfigFile: Decodable {
    let schemaVersion: Int?
    let playlistURL: String?
    let playlistFile: String?
    let epgURL: String?
    let usePlaylistHeaderEPG: Bool?
    let failOnCategoryUnavailable: Bool?
    let timeouts: E2ETimeoutSettings?
    let sampling: E2ESamplingSettings?
    let channelOverrides: E2EChannelOverrides?
}

struct RealPlaylistE2EConfiguration: Sendable {
    static let placeholderEPGURL = URL(string: "https://example.invalid/unused-epg.xml")!

    let playlistInput: E2EPlaylistInput
    let explicitEPGURL: URL?
    let usePlaylistHeaderEPG: Bool
    let failOnCategoryUnavailable: Bool
    let timeouts: E2ETimeoutSettings
    let sampling: E2ESamplingSettings
    let channelOverrides: E2EChannelOverrides
    let sourceOriginLabel: String

    static func loadOrSkip(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) throws -> RealPlaylistE2EConfiguration {
        if environment["VPLAYER_E2E_FORCE_SKIP"] == "1" {
            throw XCTSkip("已通过环境变量 VPLAYER_E2E_FORCE_SKIP=1 强制跳过端到端测试。")
        }

        if let rawConfigPath = environment["VPLAYER_E2E_CONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawConfigPath.isEmpty {
            let expanded = (rawConfigPath as NSString).expandingTildeInPath
            guard fileManager.fileExists(atPath: expanded) else {
                throw XCTSkip("环境变量 VPLAYER_E2E_CONFIG 指向的配置文件不存在，跳过真实播放源端到端测试。")
            }
            return try parseJSONConfig(at: URL(fileURLWithPath: expanded), originLabel: "env:VPLAYER_E2E_CONFIG")
        }

        if let rawPlaylist = environment["VPLAYER_E2E_PLAYLIST"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPlaylist.isEmpty {
            return try parseDirectPlaylistValue(rawPlaylist, originLabel: "env:VPLAYER_E2E_PLAYLIST", fileManager: fileManager)
        }

        let repoRoot = repositoryRootURL()
        let defaultJSONCandidates = [
            repoRoot.appendingPathComponent(".local/e2e-config.json"),
            repoRoot.appendingPathComponent(".vplayer-e2e.local.json"),
        ]
        for candidate in defaultJSONCandidates where fileManager.fileExists(atPath: candidate.path) {
            return try parseJSONConfig(at: candidate, originLabel: "local:\(candidate.lastPathComponent)")
        }

        var defaultPlaylistCandidates = [
            repoRoot.appendingPathComponent(".local/playlist.m3u"),
            repoRoot.appendingPathComponent(".local/playlist.m3u8"),
        ]
        let localDir = repoRoot.appendingPathComponent(".local", isDirectory: true)
        if let localItems = try? fileManager.contentsOfDirectory(
            at: localDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            let discovered = localItems
                .filter { ["m3u", "m3u8"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for item in discovered where !defaultPlaylistCandidates.contains(item) {
                defaultPlaylistCandidates.append(item)
            }
        }
        for candidate in defaultPlaylistCandidates where fileManager.fileExists(atPath: candidate.path) {
            return RealPlaylistE2EConfiguration(
                playlistInput: .localFile(candidate),
                explicitEPGURL: nil,
                usePlaylistHeaderEPG: true,
                failOnCategoryUnavailable: false,
                timeouts: E2ETimeoutSettings(),
                sampling: E2ESamplingSettings(),
                channelOverrides: E2EChannelOverrides(),
                sourceOriginLabel: "local-playlist-file"
            )
        }

        throw XCTSkip("未找到本地 E2E 配置文件（.local/e2e-config.json）或本地播放列表（.local/playlist.m3u），跳过真实播放源端到端测试。")
    }

    static func repositoryRootURL(filePath: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(filePath)")
            .deletingLastPathComponent() // Support
            .deletingLastPathComponent() // VPlayerE2ETests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private static func parseJSONConfig(at url: URL, originLabel: String) throws -> RealPlaylistE2EConfiguration {
        let data = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(RawE2EConfigFile.self, from: data)
        if let version = decoded.schemaVersion, version != 1 {
            throw XCTSkip("本地 E2E 配置 schemaVersion=\(version) 不受支持（仅支持 1）。")
        }

        let input: E2EPlaylistInput
        if let rawURL = decoded.playlistURL?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            let parsedURL = try validatedHTTPURL(rawURL, fieldName: "playlistURL")
            if parsedURL.host?.lowercased() == "example.invalid" {
                throw XCTSkip("本地 E2E 配置仍为占位地址 example.invalid，请替换为真实播放源后重试。")
            }
            input = .remoteURL(parsedURL)
        } else if let rawFile = decoded.playlistFile?.trimmingCharacters(in: .whitespacesAndNewlines), !rawFile.isEmpty {
            let resolvedURL = resolveLocalPath(rawFile, relativeTo: url.deletingLastPathComponent())
            guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
                throw XCTSkip("本地 E2E 配置中的 playlistFile 文件不存在，跳过端到端测试。")
            }
            input = .localFile(resolvedURL)
        } else {
            throw XCTSkip("本地 E2E 配置未提供有效的 playlistURL 或 playlistFile，跳过端到端测试。")
        }

        let explicitEPG: URL?
        if let rawEPG = decoded.epgURL?.trimmingCharacters(in: .whitespacesAndNewlines), !rawEPG.isEmpty {
            let parsedEPG = try validatedHTTPURL(rawEPG, fieldName: "epgURL")
            explicitEPG = parsedEPG.host?.lowercased() == "example.invalid" ? nil : parsedEPG
        } else {
            explicitEPG = nil
        }

        return RealPlaylistE2EConfiguration(
            playlistInput: input,
            explicitEPGURL: explicitEPG,
            usePlaylistHeaderEPG: decoded.usePlaylistHeaderEPG ?? true,
            failOnCategoryUnavailable: decoded.failOnCategoryUnavailable ?? false,
            timeouts: decoded.timeouts ?? E2ETimeoutSettings(),
            sampling: decoded.sampling ?? E2ESamplingSettings(),
            channelOverrides: decoded.channelOverrides ?? E2EChannelOverrides(),
            sourceOriginLabel: originLabel
        )
    }

    private static func parseDirectPlaylistValue(
        _ value: String,
        originLabel: String,
        fileManager: FileManager
    ) throws -> RealPlaylistE2EConfiguration {
        if value.lowercased().hasPrefix("http://") || value.lowercased().hasPrefix("https://") {
            let url = try validatedHTTPURL(value, fieldName: "VPLAYER_E2E_PLAYLIST")
            if url.host?.lowercased() == "example.invalid" {
                throw XCTSkip("环境变量 VPLAYER_E2E_PLAYLIST 为占位地址，跳过端到端测试。")
            }
            return RealPlaylistE2EConfiguration(
                playlistInput: .remoteURL(url),
                explicitEPGURL: nil,
                usePlaylistHeaderEPG: true,
                failOnCategoryUnavailable: false,
                timeouts: E2ETimeoutSettings(),
                sampling: E2ESamplingSettings(),
                channelOverrides: E2EChannelOverrides(),
                sourceOriginLabel: originLabel
            )
        }

        let expanded = (value as NSString).expandingTildeInPath
        guard fileManager.fileExists(atPath: expanded) else {
            throw XCTSkip("环境变量 VPLAYER_E2E_PLAYLIST 指向的本地文件不存在，跳过端到端测试。")
        }
        return RealPlaylistE2EConfiguration(
            playlistInput: .localFile(URL(fileURLWithPath: expanded)),
            explicitEPGURL: nil,
            usePlaylistHeaderEPG: true,
            failOnCategoryUnavailable: false,
            timeouts: E2ETimeoutSettings(),
            sampling: E2ESamplingSettings(),
            channelOverrides: E2EChannelOverrides(),
            sourceOriginLabel: originLabel
        )
    }

    private static func resolveLocalPath(_ raw: String, relativeTo directory: URL) -> URL {
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded)
        }
        return directory.appendingPathComponent(expanded).standardizedFileURL
    }

    private static func validatedHTTPURL(_ raw: String, fieldName: String) throws -> URL {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            throw XCTSkip("本地 E2E 配置字段 \(fieldName) 不是有效的 HTTP/HTTPS 地址，跳过端到端测试。")
        }
        return url
    }

    /// 从真实 M3U 头部 `#EXTM3U` 提取 `x-tvg-url` / `url-tvg` / `tvg-url` 中的首个有效 HTTP/HTTPS 地址。
    static func extractEmbeddedEPGURL(from playlistData: Data) -> URL? {
        guard let text = try? PlaylistTextDecoder().decode(playlistData) else { return nil }
        guard let firstLine = text
            .components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              firstLine.hasPrefix("#EXTM3U") else {
            return nil
        }
        let pattern = #"(?i)(?:x-tvg-url|url-tvg|tvg-url)\s*=\s*"([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(firstLine.startIndex..<firstLine.endIndex, in: firstLine)
        guard let match = regex.firstMatch(in: firstLine, range: range),
              match.numberOfRanges >= 2,
              let valueRange = Range(match.range(at: 1), in: firstLine) else {
            return nil
        }
        let rawList = String(firstLine[valueRange])
        for candidate in rawList.split(separator: ",") {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               let host = url.host,
               !host.isEmpty {
                return url
            }
        }
        return nil
    }
}

enum E2ERedaction {
    static func opaqueTag(category: String, index: Int) -> String {
        "\(category)#\(index)"
    }

    static func anonymizedChannelDigest(_ channel: Channel) -> String {
        let digest = SHA256.hash(data: Data(channel.id.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static func anonymizedURLShape(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? "none"
        let hostKind = E2EStreamClassifier.hostKind(for: url)
        let port = url.port.map(String.init) ?? "default"
        let hasQuery = (url.query?.isEmpty == false)
        return "scheme=\(scheme),host=\(hostKind),port=\(port),query=\(hasQuery)"
    }

    /// 检查面向用户的错误文本中是否意外泄漏了敏感主机或查询参数。
    static func leaksSensitiveTokens(in text: String, from url: URL) -> Bool {
        if let host = url.host, host.count >= 4, text.localizedCaseInsensitiveContains(host) {
            return true
        }
        if let query = url.query, query.count >= 4, text.localizedCaseInsensitiveContains(query) {
            return true
        }
        return false
    }
}

struct E2ELoadedPlaylistContext: Sendable {
    let rawData: Data
    let resolvedM3UURL: URL
    let resolvedEPGURL: URL?
    let channels: [Channel]
    let rawEXTINFCount: Int
    let downloadElapsedSeconds: Double
    let loopbackServer: E2ELoopbackHTTPServer?
}

enum E2EPlaylistLoader {
    static func load(configuration: RealPlaylistE2EConfiguration) async throws -> E2ELoadedPlaylistContext {
        let start = ContinuousClock.now
        let rawData: Data
        let resolvedM3UURL: URL
        var loopbackServer: E2ELoopbackHTTPServer?

        switch configuration.playlistInput {
        case let .remoteURL(url):
            let downloader = URLSessionBoundedDownloader()
            let resource = try await downloader.download(
                RemoteResourceRequest(url: url, resource: .playlist)
            )
            defer { try? FileManager.default.removeItem(at: resource.temporaryFileURL) }
            rawData = try Data(contentsOf: resource.temporaryFileURL)
            resolvedM3UURL = url
        case let .localFile(fileURL):
            rawData = try Data(contentsOf: fileURL)
            let server = try E2ELoopbackHTTPServer(routes: [
                "/playlist.m3u": .init(statusCode: 200, contentType: "application/vnd.apple.mpegurl", body: rawData)
            ])
            loopbackServer = server
            resolvedM3UURL = server.url(for: "/playlist.m3u")
        }

        let elapsed = durationSeconds(since: start)
        let text = try PlaylistTextDecoder().decode(rawData)
        let rawEXTINFCount = text
            .components(separatedBy: .newlines)
            .filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTINF:") }
            .count

        let parser = M3UParser()
        let channels = try parser.parse(data: rawData, sourceURL: resolvedM3UURL, profileID: UUID())

        let resolvedEPGURL: URL?
        if let explicit = configuration.explicitEPGURL {
            resolvedEPGURL = explicit
        } else if configuration.usePlaylistHeaderEPG {
            resolvedEPGURL = RealPlaylistE2EConfiguration.extractEmbeddedEPGURL(from: rawData)
        } else {
            resolvedEPGURL = nil
        }

        return E2ELoadedPlaylistContext(
            rawData: rawData,
            resolvedM3UURL: resolvedM3UURL,
            resolvedEPGURL: resolvedEPGURL,
            channels: channels,
            rawEXTINFCount: rawEXTINFCount,
            downloadElapsedSeconds: elapsed,
            loopbackServer: loopbackServer
        )
    }

    static func durationSeconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now)
        return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
