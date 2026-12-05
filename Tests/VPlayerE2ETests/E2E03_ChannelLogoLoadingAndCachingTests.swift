// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

private actor CountingLogoDataLoader: ChannelLogoDataLoading {
    private let underlying: any ChannelLogoDataLoading
    private var countsByURL: [URL: Int] = [:]

    init(underlying: any ChannelLogoDataLoading) {
        self.underlying = underlying
    }

    func fetchCount(for url: URL) -> Int {
        countsByURL[url, default: 0]
    }

    func data(for url: URL, maximumByteCount: Int) async -> Data? {
        countsByURL[url, default: 0] += 1
        return await underlying.data(for: url, maximumByteCount: maximumByteCount)
    }

    func loadData(for url: URL, maximumByteCount: Int) async -> ChannelLogoDataLoadResult {
        countsByURL[url, default: 0] += 1
        return await underlying.loadData(for: url, maximumByteCount: maximumByteCount)
    }
}

private struct AlwaysFailingLogoDataLoader: ChannelLogoDataLoading {
    func data(for url: URL, maximumByteCount: Int) async -> Data? { nil }
    func loadData(for url: URL, maximumByteCount: Int) async -> ChannelLogoDataLoadResult {
        .failed(.permanent)
    }
}

@MainActor
final class E2E03_ChannelLogoLoadingAndCachingTests: XCTestCase {
    func testRealChannelLogosDecodeCacheToDiskAndNegativeCacheUnsupportedFormats() async throws {
        let config = try RealPlaylistE2EConfiguration.loadOrSkip()
        let started = ContinuousClock.now

        let loaded = try await E2EPlaylistLoader.load(configuration: config)
        defer { loaded.loopbackServer?.stop() }

        let sampledByFormat = E2EStreamClassifier.sampleLogosByFormat(
            from: loaded.channels,
            maxPerFormat: config.sampling.maxLogoSamplesPerFormat
        )
        let hasAnyRemoteLogo = sampledByFormat.keys.contains { $0 != "missing" }
        guard hasAnyRemoteLogo else {
            E2EReportRecorder.shared.record(
                suite: "E2E03_ChannelLogoLoadingAndCachingTests",
                testCase: "testRealChannelLogosDecodeCacheToDiskAndNegativeCacheUnsupportedFormats",
                status: "skipped",
                durationSeconds: E2EPlaylistLoader.durationSeconds(since: started),
                notes: ["真实播放列表不包含任何台标 URL，跳过台标测试。"]
            )
            throw XCTSkip("真实播放列表未提供台标地址，跳过台标加载与缓存测试。")
        }

        let workspace = try E2ETemporaryWorkspace(prefix: "vplayer-e2e03")
        defer { workspace.cleanup() }

        let countingLoader = CountingLogoDataLoader(underlying: LiveChannelLogoDataLoader.makeFastFail())
        let cache = workspace.makeIsolatedLogoCache(dataLoader: countingLoader)

        var decodedRasterCount = 0
        var diskHitCount = 0
        var failedRasterCount = 0
        var svgNegativeCacheVerified = false
        var missingLogoChannelCount = 0
        var formatSummary: [String: String] = [:]

        for channel in loaded.channels where channel.logoURL == nil {
            missingLogoChannelCount += 1
        }

        var successfullyCachedURLs: [URL] = []

        for (format, channels) in sampledByFormat.sorted(by: { $0.key < $1.key }) {
            if format == "missing" { continue }
            var formatSuccess = 0
            var formatNil = 0
            for channel in channels {
                guard let logoURL = channel.logoURL else { continue }
                let image = await cache.image(for: logoURL)
                if format == "svg" {
                    // CGImageSource 不支持 SVG，必须安全返回 nil 且命中永久负缓存，不重复请求网络。
                    XCTAssertNil(image, "SVG 格式不应解码为位图")
                    let firstFetches = await countingLoader.fetchCount(for: logoURL)
                    let secondImage = await cache.image(for: logoURL)
                    XCTAssertNil(secondImage)
                    let secondFetches = await countingLoader.fetchCount(for: logoURL)
                    XCTAssertEqual(secondFetches, firstFetches, "SVG 失败后未命中负缓存，触发了重复网络下载")
                    svgNegativeCacheVerified = true
                    formatNil += 1
                } else if let image {
                    let cgImage = image.logoCGImage
                    XCTAssertNotNil(cgImage, "格式 \(format) 解码后缺少 CGImage")
                    XCTAssertGreaterThan(cgImage?.width ?? 0, 0)
                    XCTAssertGreaterThan(cgImage?.height ?? 0, 0)
                    // 内存缓存二次读取应立即命中
                    XCTAssertNotNil(cache.memoryCachedImage(for: logoURL))
                    decodedRasterCount += 1
                    formatSuccess += 1
                    successfullyCachedURLs.append(logoURL)
                } else {
                    failedRasterCount += 1
                    formatNil += 1
                }
            }
            formatSummary["logo_\(format)"] = "ok=\(formatSuccess),nil=\(formatNil)"
        }

        XCTAssertGreaterThan(decodedRasterCount, 0, "真实播放源的位图台标至少应成功解码 1 张")

        // 重建一个网络层恒定失败的全新 ChannelLogoCache，指向同一磁盘目录，证明磁盘缓存真实可读。
        let offlineCache = workspace.makeIsolatedLogoCache(dataLoader: AlwaysFailingLogoDataLoader())
        for cachedURL in successfullyCachedURLs {
            let diskImage = await offlineCache.diskCachedImage(for: cachedURL)
            XCTAssertNotNil(diskImage, "已下载台标未能从独立磁盘缓存读回")
            if diskImage != nil {
                diskHitCount += 1
            }
        }
        XCTAssertEqual(diskHitCount, successfullyCachedURLs.count)

        let elapsed = E2EPlaylistLoader.durationSeconds(since: started)
        var metrics = formatSummary
        metrics["decoded_raster_count"] = "\(decodedRasterCount)"
        metrics["disk_cache_hit_count"] = "\(diskHitCount)"
        metrics["failed_raster_count"] = "\(failedRasterCount)"
        metrics["missing_logo_channels"] = "\(missingLogoChannelCount)"
        metrics["svg_negative_cache_verified"] = svgNegativeCacheVerified ? "true" : "not-present"

        E2EReportRecorder.shared.record(
            suite: "E2E03_ChannelLogoLoadingAndCachingTests",
            testCase: "testRealChannelLogosDecodeCacheToDiskAndNegativeCacheUnsupportedFormats",
            status: "passed",
            durationSeconds: elapsed,
            metrics: metrics
        )
    }
}
