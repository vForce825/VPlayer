// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif

@MainActor
final class ForegroundRefreshReducedResourceTests: XCTestCase {
    func testReducedResourcePreferenceDefersAutomaticProfileLoads() async {
        let probe = ReducedResourceRefreshProbe()
        let driver = ForegroundRefreshDriver(
            loadProfiles: { await probe.loaded(); return [] },
            refresh: { _, _, _ in [] },
            sleep: { await probe.slept(); try await Task.sleep(for: .seconds(3_600)) },
            reportStatus: { _ in }
        )
        driver.setPrefersReducedResourceUsage(true)
        driver.initialLibraryLoadDidComplete()
        driver.activate()
        await probe.waitUntilSlept()

        let loads = await probe.loadCount
        let sleeps = await probe.sleepCount
        XCTAssertEqual(loads, 0)
        XCTAssertEqual(sleeps, 1)
        driver.deactivate()
    }

    func testPreferenceChangeDoesNotStartAnImmediateRefresh() async {
        let probe = ReducedResourceRefreshProbe()
        let driver = ForegroundRefreshDriver(
            loadProfiles: { await probe.loaded(); return [] },
            refresh: { _, _, _ in [] },
            sleep: { await probe.slept(); try await Task.sleep(for: .seconds(3_600)) },
            reportStatus: { _ in }
        )
        driver.setPrefersReducedResourceUsage(true)
        driver.initialLibraryLoadDidComplete()
        driver.activate()
        await probe.waitUntilSlept()

        driver.setPrefersReducedResourceUsage(false)
        for _ in 0..<50 { await Task.yield() }
        let loads = await probe.loadCount
        XCTAssertEqual(loads, 0, "Preference changes must not trigger expensive work")
        driver.deactivate()
    }
}

private actor ReducedResourceRefreshProbe {
    private(set) var loadCount = 0
    private(set) var sleepCount = 0
    private var sleepWaiters: [CheckedContinuation<Void, Never>] = []

    func loaded() { loadCount += 1 }

    func slept() {
        sleepCount += 1
        let waiters = sleepWaiters
        sleepWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilSlept() async {
        guard sleepCount == 0 else { return }
        await withCheckedContinuation { sleepWaiters.append($0) }
    }
}
