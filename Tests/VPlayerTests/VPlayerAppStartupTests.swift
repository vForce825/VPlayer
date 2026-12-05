// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

#if os(tvOS)
import Foundation
import XCTest
@testable import VPlayer
@testable import VPlayerCore

@MainActor
final class VPlayerAppStartupTests: XCTestCase {
    func testAppInitializationDefersMaintenanceUntilLibraryLaunchAndThenRunsItOnce() async {
        let probe = StartupMaintenanceProbe()
        let dependencies = makeDependencies(maintenance: probe)

        _ = VPlayerApp(dependencies: dependencies)
        for _ in 0..<50 {
            await Task.yield()
        }
        let countBeforeLibraryLaunch = await probe.attemptCount
        XCTAssertEqual(countBeforeLibraryLaunch, 0)

        dependencies.launch()
        await probe.waitUntilAttempted()
        let repeatedOutcome = await dependencies.start()
        let attemptCount = await probe.attemptCount

        XCTAssertEqual(repeatedOutcome, .alreadyCompleted)
        XCTAssertEqual(attemptCount, 1)
    }

    func testLiveAppRegistersBackgroundBeforeDetachedRuntimeStarts() async {
        let repository = RepositorySpy(profiles: [])
        let factory = LiveRuntimeAttemptCounter(repository: repository)
        let loader = LiveLibraryRuntimeLoader {
            await factory.makeRuntime()
        }
        let scheduler = StartupBackgroundSchedulerSpy()
        let bootstrap = LiveAppBootstrap(
            runtimeLoader: loader,
            libraryChanges: LibraryChangeSignal(),
            backgroundScheduler: scheduler
        )

        _ = VPlayerApp(liveBootstrap: bootstrap)

        XCTAssertEqual(scheduler.registrationCount, 1)
        let attemptCount = await factory.attemptCount
        XCTAssertEqual(attemptCount, 0)
    }

    func testAppInitializationRegistersBackgroundRefreshExactlyOnce() {
        let scheduler = StartupBackgroundSchedulerSpy()
        let dependencies = makeDependencies(
            maintenance: StartupMaintenanceProbe(),
            scheduler: scheduler
        )

        _ = VPlayerApp(dependencies: dependencies)

        XCTAssertEqual(scheduler.registrationCount, 1)
    }

    func testScenePhaseRoutesActiveThenBackgroundLifecycle() async {
        let loopProbe = StartupLoopProbe()
        let scheduler = StartupBackgroundSchedulerSpy()
        let dependencies = makeDependencies(
            maintenance: StartupMaintenanceProbe(),
            scheduler: scheduler,
            sleep: {
                await loopProbe.recordSleepStarted()
                do {
                    try await Task.sleep(for: .seconds(3_600))
                } catch {
                    await loopProbe.recordCancellation()
                    throw error
                }
            }
        )
        let app = VPlayerApp(dependencies: dependencies)

        app.handleScenePhase(.active)
        for _ in 0..<50 {
            await Task.yield()
        }
        let sleepCountBeforeInitialLoad = await loopProbe.sleepCount
        XCTAssertEqual(sleepCountBeforeInitialLoad, 0)
        dependencies.foregroundRefreshDriver.initialLibraryLoadDidComplete()
        await loopProbe.waitUntilSleeping()
        app.handleScenePhase(.background)
        await loopProbe.waitUntilCancelled()
        await scheduler.waitUntilCancelled()

        let cancellationCount = await loopProbe.cancellationCount
        XCTAssertEqual(cancellationCount, 1)
        XCTAssertEqual(scheduler.cancelledIdentifiers, [BackgroundRefreshRegistrar.identifier])
    }

    private func makeDependencies(
        maintenance: any LibrarySnapshotMaintenance,
        scheduler: StartupBackgroundSchedulerSpy = StartupBackgroundSchedulerSpy(),
        sleep: @escaping ForegroundRefreshDriver.Sleep = {
            try await ContinuousClock().sleep(for: .seconds(60))
        }
    ) -> VPlayerDependencies {
        let foreground = ForegroundRefreshDriver(
            loadProfiles: { [] },
            refresh: { _, _, _ in [] },
            sleep: sleep,
            reportStatus: { _ in }
        )
        let background = BackgroundRefreshRegistrar(
            scheduler: scheduler,
            loadProfiles: { [] },
            refresh: { _, _, _ in [] },
            reportStatus: { _ in }
        )
        return VPlayerDependencies(
            libraryStartup: LibraryStartup {
                try await maintenance.purgeUnreferencedSnapshots()
            },
            foregroundRefreshDriver: foreground,
            backgroundRefreshRegistrar: background
        )
    }
}

private actor LiveRuntimeAttemptCounter {
    private let repository: RepositorySpy
    private(set) var attemptCount = 0

    init(repository: RepositorySpy) {
        self.repository = repository
    }

    func makeRuntime() -> LiveLibraryRuntime {
        attemptCount += 1
        return LiveLibraryRuntime(
            repository: repository,
            refresh: { _, _, _ in [] },
            prepare: {},
            maintenance: {}
        )
    }
}

private actor StartupMaintenanceProbe: LibrarySnapshotMaintenance {
    private(set) var attemptCount = 0
    private var firstAttemptWaiter: CheckedContinuation<Void, Never>?

    func purgeUnreferencedSnapshots() {
        attemptCount += 1
        firstAttemptWaiter?.resume()
        firstAttemptWaiter = nil
    }

    func waitUntilAttempted() async {
        guard attemptCount == 0 else { return }
        await withCheckedContinuation { continuation in
            firstAttemptWaiter = continuation
        }
    }
}

private actor StartupLoopProbe {
    private(set) var sleepCount = 0
    private(set) var cancellationCount = 0
    private var sleepWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelWaiters: [CheckedContinuation<Void, Never>] = []

    func recordSleepStarted() {
        sleepCount += 1
        let waiters = sleepWaiters
        sleepWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func recordCancellation() {
        cancellationCount += 1
        let waiters = cancelWaiters
        cancelWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilSleeping() async {
        guard sleepCount == 0 else { return }
        await withCheckedContinuation { sleepWaiters.append($0) }
    }

    func waitUntilCancelled() async {
        guard cancellationCount == 0 else { return }
        await withCheckedContinuation { cancelWaiters.append($0) }
    }
}

@MainActor
private final class StartupBackgroundSchedulerSpy: BackgroundRefreshScheduling {
    private(set) var registrationCount = 0
    private(set) var cancelledIdentifiers: [String] = []
    private var cancelWaiters: [CheckedContinuation<Void, Never>] = []

    func register(
        identifier: String,
        handler: @escaping @MainActor @Sendable (any BackgroundRefreshTask) -> Void
    ) -> Bool {
        _ = identifier
        _ = handler
        registrationCount += 1
        return true
    }

    func cancel(identifier: String) {
        cancelledIdentifiers.append(identifier)
        let waiters = cancelWaiters
        cancelWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func submit(identifier: String, earliestBeginDate: Date) async throws {
        _ = identifier
        _ = earliestBeginDate
    }

    func waitUntilCancelled() async {
        guard cancelledIdentifiers.isEmpty else { return }
        await withCheckedContinuation { cancelWaiters.append($0) }
    }
}
#endif
