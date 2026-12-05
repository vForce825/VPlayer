// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore

@MainActor
final class ForegroundRefreshDriverTests: XCTestCase {
    func testForegroundActivationReplacesAndDeactivationCancelsTheLoopTask() async {
        let probe = ForegroundLoopProbe()
        let driver = ForegroundRefreshDriver(
            loadProfiles: { [] },
            refresh: { _, _, _ in [] },
            now: Date.init,
            sleep: {
                await probe.recordSleepStarted()
                do {
                    try await Task.sleep(for: .seconds(3_600))
                } catch {
                    await probe.recordCancellation()
                    throw error
                }
            },
            reportStatus: { _ in }
        )

        driver.initialLibraryLoadDidComplete()
        driver.activate()
        await probe.waitForSleepCount(1)
        driver.activate()
        await probe.waitForCancellationCount(1)
        await probe.waitForSleepCount(2)
        driver.deactivate()
        await probe.waitForCancellationCount(2)

        let cancellationCount = await probe.cancellationCount
        XCTAssertEqual(cancellationCount, 2)
    }

    func testForegroundReplacementDoesNotReportLoadErrorFromCancelledLoop() async {
        let loadGate = ForegroundLoadFailureGate()
        var reportedStatuses: [String] = []
        let driver = ForegroundRefreshDriver(
            loadProfiles: {
                try await loadGate.load()
            },
            refresh: { _, _, _ in [] },
            sleep: {
                try await Task.sleep(for: .seconds(3_600))
            },
            reportStatus: { message in
                reportedStatuses.append(message)
            }
        )

        driver.initialLibraryLoadDidComplete()
        driver.activate()
        await loadGate.waitForLoadCount(1)
        driver.activate()
        await loadGate.waitForLoadCount(2)
        await loadGate.failFirstLoad()
        await loadGate.waitUntilFirstLoadReturned()
        for _ in 0..<20 {
            await Task.yield()
        }
        driver.deactivate()

        XCTAssertEqual(reportedStatuses, [])
    }

    func testForegroundProfileLoadFailureKeepsOriginalTypeAndReasonWithoutPrivateAddresses() async {
        let probe = ForegroundLoopProbe()
        let failure = NSError(
            domain: "Lifecycle.ProfileLoad",
            code: -412,
            userInfo: [NSLocalizedDescriptionKey:
                "配置读取原始失败 https://private.example/config?token=secret /private/source.sqlite password=secret"]
        )
        var reportedStatuses: [String] = []
        let driver = ForegroundRefreshDriver(
            loadProfiles: { throw failure },
            refresh: { _, _, _ in [] },
            sleep: {
                await probe.recordSleepStarted()
                try await Task.sleep(for: .seconds(3_600))
            },
            reportStatus: { reportedStatuses.append($0) }
        )
        defer { driver.deactivate() }

        driver.initialLibraryLoadDidComplete()
        driver.activate()
        await probe.waitForSleepCount(1)

        XCTAssertEqual(reportedStatuses.count, 1)
        let message = reportedStatuses.first ?? ""
        XCTAssertTrue(message.contains("NSError"))
        XCTAssertTrue(message.contains("Lifecycle.ProfileLoad"))
        XCTAssertTrue(message.contains("-412"))
        XCTAssertTrue(message.contains("配置读取原始失败"))
        XCTAssertFalse(message.contains("private.example"))
        XCTAssertFalse(message.contains("/private/source.sqlite"))
        XCTAssertFalse(message.contains("password=secret"))
    }

    func testForegroundProfileNotFoundErrorReportsDedicatedMessage() async {
        let probe = ForegroundLoopProbe()
        var reportedStatuses: [String] = []
        let driver = ForegroundRefreshDriver(
            loadProfiles: { throw LibraryRepositoryError.profileNotFound },
            refresh: { _, _, _ in [] },
            sleep: {
                await probe.recordSleepStarted()
                try await Task.sleep(for: .seconds(3_600))
            },
            reportStatus: { reportedStatuses.append($0) }
        )
        defer { driver.deactivate() }

        driver.initialLibraryLoadDidComplete()
        driver.activate()
        await probe.waitForSleepCount(1)

        XCTAssertEqual(reportedStatuses.count, 1)
        XCTAssertTrue(reportedStatuses[0].contains("无法读取源配置：找不到源配置。"))
    }

    func testForegroundActivationWaitsForInitialLibraryLoadBeforeStartingLoop() async {
        let probe = ForegroundLoopProbe()
        let driver = ForegroundRefreshDriver(
            loadProfiles: { [] },
            refresh: { _, _, _ in [] },
            sleep: {
                await probe.recordSleepStarted()
                try await Task.sleep(for: .seconds(3_600))
            },
            reportStatus: { _ in }
        )

        driver.activate()
        for _ in 0..<20 {
            await Task.yield()
        }
        let sleepCountBeforeInitialLoad = await probe.sleepCountValue()
        XCTAssertEqual(sleepCountBeforeInitialLoad, 0)

        driver.initialLibraryLoadDidComplete()
        await probe.waitForSleepCount(1)
        let sleepCountAfterInitialLoad = await probe.sleepCountValue()
        XCTAssertEqual(sleepCountAfterInitialLoad, 1)
        driver.deactivate()
    }

    func testInitialLibraryLoadCompletionWhileInactiveWaitsForActivation() async {
        let probe = ForegroundLoopProbe()
        let driver = ForegroundRefreshDriver(
            loadProfiles: { [] },
            refresh: { _, _, _ in [] },
            sleep: {
                await probe.recordSleepStarted()
                try await Task.sleep(for: .seconds(3_600))
            },
            reportStatus: { _ in }
        )

        driver.initialLibraryLoadDidComplete()
        for _ in 0..<20 {
            await Task.yield()
        }
        let sleepCountWhileInactive = await probe.sleepCountValue()
        XCTAssertEqual(sleepCountWhileInactive, 0)

        driver.activate()
        await probe.waitForSleepCount(1)
        let sleepCountAfterActivation = await probe.sleepCountValue()
        XCTAssertEqual(sleepCountAfterActivation, 1)
        driver.deactivate()
    }

    func testForegroundCycleDeduplicatesSharedURLsBeforeSequentialCalls() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var first = makeProfile(now: now)
        first.epgRefreshInterval = .hourly
        let second = SourceProfile(
            id: UUID(),
            name: "共享源",
            m3uURL: first.m3uURL,
            epgURL: first.epgURL,
            m3uRefreshInterval: .hourly,
            epgRefreshInterval: .hourly,
            m3uStatus: .init(),
            epgStatus: .init(),
            createdAt: now,
            updatedAt: now
        )
        let profiles = [first, second]
        let work = ForegroundWorkProbe()
        let loop = ForegroundLoopProbe()
        let driver = ForegroundRefreshDriver(
            loadProfiles: { profiles },
            refresh: { _, resources, trigger in
                await work.recordRefresh(resources: resources, trigger: trigger)
                return resources.map { RefreshOutcome(resource: $0, succeeded: false, message: "下载失败") }
            },
            now: { now },
            sleep: {
                await loop.recordSleepStarted()
                try await Task.sleep(for: .seconds(3_600))
            },
            reportStatus: { _ in }
        )
        driver.initialLibraryLoadDidComplete()
        driver.activate()
        await loop.waitForSleepCount(1)
        driver.deactivate()

        let count = await work.refreshCount
        let resources = await work.resources
        XCTAssertEqual(count, 1)
        XCTAssertEqual(resources, [.playlist, .epg])
    }

    private func makeProfile(now: Date) -> SourceProfile {
        SourceProfile(
            id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            name: "Test",
            m3uURL: URL(string: "https://example.com/playlist.m3u")!,
            epgURL: URL(string: "https://example.com/epg.xml")!,
            m3uRefreshInterval: .hourly,
            epgRefreshInterval: .manual,
            m3uStatus: ResourceRefreshStatus(),
            epgStatus: ResourceRefreshStatus(),
            createdAt: now,
            updatedAt: now
        )
    }
}

private actor ForegroundLoopProbe {
    private(set) var cancellationCount = 0
    private var sleepCount = 0
    private var sleepWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var cancellationWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func recordSleepStarted() {
        sleepCount += 1
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in sleepWaiters {
            if sleepCount >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        sleepWaiters = remaining
    }

    func recordCancellation() {
        cancellationCount += 1
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in cancellationWaiters {
            if cancellationCount >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        cancellationWaiters = remaining
    }

    func waitForCancellationCount(_ expected: Int) async {
        if cancellationCount >= expected { return }
        await withCheckedContinuation { continuation in
            cancellationWaiters.append((expected, continuation))
        }
    }

    func waitForSleepCount(_ expected: Int) async {
        if sleepCount >= expected { return }
        await withCheckedContinuation { continuation in
            sleepWaiters.append((expected, continuation))
        }
    }

    func sleepCountValue() -> Int {
        sleepCount
    }
}

private actor ForegroundLoadFailureGate {
    private enum TestError: Error {
        case loadFailed
    }

    private var loadCount = 0
    private var firstLoadContinuation: CheckedContinuation<[SourceProfile], any Error>?
    private var firstLoadReturned = false
    private var loadCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var returnWaiters: [CheckedContinuation<Void, Never>] = []

    func load() async throws -> [SourceProfile] {
        loadCount += 1
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in loadCountWaiters {
            if loadCount >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        loadCountWaiters = remaining

        guard loadCount == 1 else { return [] }

        do {
            return try await withCheckedThrowingContinuation { continuation in
                firstLoadContinuation = continuation
            }
        } catch {
            firstLoadReturned = true
            let pending = returnWaiters
            returnWaiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
            throw error
        }
    }

    func failFirstLoad() {
        firstLoadContinuation?.resume(throwing: TestError.loadFailed)
        firstLoadContinuation = nil
    }

    func waitForLoadCount(_ expected: Int) async {
        if loadCount >= expected { return }
        await withCheckedContinuation { continuation in
            loadCountWaiters.append((expected, continuation))
        }
    }

    func waitUntilFirstLoadReturned() async {
        if firstLoadReturned { return }
        await withCheckedContinuation { continuation in
            returnWaiters.append(continuation)
        }
    }
}

private actor ForegroundWorkProbe {
    private(set) var refreshCount = 0
    private(set) var resources: Set<RefreshResource> = []
    private(set) var trigger: RefreshTrigger?

    func recordRefresh(resources: Set<RefreshResource>, trigger: RefreshTrigger) {
        refreshCount += 1
        self.resources = resources
        self.trigger = trigger
    }
}
