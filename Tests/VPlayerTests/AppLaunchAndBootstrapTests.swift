// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore
import VPlayerPlayback

private enum BootstrapLoadTaskContext {
    @TaskLocal static var inheritedMarker = false
}

@MainActor
final class AppLaunchAndBootstrapTests: XCTestCase {
    func testSeededFixtureLaunchFlagIsHonoredOnlyInDebugBuilds() {
        #if DEBUG
        let expectedSeededMode: AppLaunchMode = .seededFixture
        let expectedReset = true
        let expectedPlaybackFixture: String? = "failed-diagnostic"
        #else
        let expectedSeededMode: AppLaunchMode = .live
        let expectedReset = false
        let expectedPlaybackFixture: String? = nil
        #endif
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: ["VPlayer", "-ui-fixture", "seeded"]).mode,
            expectedSeededMode
        )
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: ["VPlayer", "-ui-testing"]).mode,
            .live
        )
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: ["VPlayer", "-ui-fixture"]).mode,
            .live
        )
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: ["VPlayer", "-ui-fixture", "unknown"]).mode,
            .live
        )
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: [
                "VPlayer", "-ui-fixture", "unknown", "-ui-fixture", "seeded",
            ]).mode,
            .live
        )
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: ["VPlayer", "-uiTestResetPlaybackSettings"])
                .resetsPlaybackSettings,
            expectedReset
        )
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: [
                "VPlayer", "-ui-fixture", "seeded",
                "-ui-playback-fixture", "failed-diagnostic",
            ]).playbackFixture,
            expectedPlaybackFixture
        )
        XCTAssertNil(AppLaunchConfiguration(arguments: [
            "VPlayer", "-ui-playback-fixture",
        ]).playbackFixture)
        XCTAssertNil(AppLaunchConfiguration(arguments: [
            "VPlayer", "-ui-playback-fixture", "failed-diagnostic",
            "-ui-playback-fixture", "another-fixture",
        ]).playbackFixture)
        let combined = AppLaunchConfiguration(arguments: [
            "VPlayer", "-ui-fixture", "seeded", "-acceptance-playback",
            "-uiTestResetPlaybackSettings", "-ui-playback-fixture", "failed-diagnostic",
        ])
        XCTAssertEqual(combined.mode, .live)
        XCTAssertEqual(combined.resetsPlaybackSettings, expectedReset)
        XCTAssertEqual(combined.playbackFixture, expectedPlaybackFixture)
    }

    func testAcceptanceLaunchIsExactDebugOnlyAndNeverSelectsTheFixtureEngine() {
        let acceptance = AppLaunchConfiguration(arguments: [
            "VPlayer", "-acceptance-playback",
        ])
        #if DEBUG
        XCTAssertNotEqual(acceptance.mode, .live)
        #else
        XCTAssertEqual(acceptance.mode, .live)
        #endif
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: [
                "VPlayer", "-acceptance-playback", "duplicate",
                "-acceptance-playback",
            ]).mode,
            .live
        )
        XCTAssertEqual(
            AppLaunchConfiguration(arguments: [
                "VPlayer", "-ui-fixture", "seeded", "-acceptance-playback",
            ]).mode,
            .live
        )
    }

    #if DEBUG
    func testAcceptanceSourcePrefillAcceptsOnlyBase64LaunchTransport() throws {
        let source = "https://example.test/list.m3u"
        let epg = "http://example.test/epg.xml"
        let encoded = Data(source.utf8).base64EncodedString()
        let encodedEPG = Data(epg.utf8).base64EncodedString()

        let prefill = try XCTUnwrap(AcceptanceSourcePrefill.current(
            arguments: ["VPlayer", "-acceptance-playback"],
            environment: [
                AcceptanceSourcePrefill.encodedM3UKey: encoded,
                AcceptanceSourcePrefill.encodedEPGKey: encodedEPG,
            ]
        ))

        XCTAssertEqual(prefill.m3uURLString, source)
        XCTAssertEqual(prefill.epgURLString, epg)
        XCTAssertNil(AcceptanceSourcePrefill.current(
            arguments: ["VPlayer"],
            environment: [AcceptanceSourcePrefill.encodedM3UKey: encoded]
        ))
        XCTAssertNil(AcceptanceSourcePrefill.current(
            arguments: ["VPlayer", "-acceptance-playback"],
            environment: ["VPLAYER_ACCEPTANCE_M3U_URL": source]
        ))
        XCTAssertNil(AcceptanceSourcePrefill.current(
            arguments: [
                "VPlayer", "-ui-fixture", "seeded", "-acceptance-playback",
            ],
            environment: [AcceptanceSourcePrefill.encodedM3UKey: encoded]
        ))
        XCTAssertFalse(AcceptanceSourcePrefill.isActive(arguments: [
            "VPlayer", "-ui-fixture", "seeded", "-acceptance-playback",
        ]))
        XCTAssertNil(AcceptanceSourcePrefill.current(
            arguments: ["VPlayer", "-acceptance-playback"],
            environment: [
                AcceptanceSourcePrefill.encodedM3UKey: encoded,
                AcceptanceSourcePrefill.encodedEPGKey: "not-base64",
            ]
        ))
    }

    func testAcceptancePlaybackStatePresentationUsesOnlySanitizedStateAndFailureCode() {
        let secretChannelID = "secret-channel-id"
        let secretTitle = "Secret Channel Title"
        let secretURL = "https://user:password@example.test/live?token=secret"
        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: secretChannelID,
            streamURL: URL(string: secretURL)!,
            title: secretTitle
        )
        let failure = PlaybackFailure(
            code: "decoder.invalid-data",
            userMessage: "Could not play \(secretTitle) from \(secretURL)"
        )
        let presentations = [
            AcceptancePlaybackStatePresentation(state: .idle).value,
            AcceptancePlaybackStatePresentation(state: .preparing(request)).value,
            AcceptancePlaybackStatePresentation(state: .buffering(request)).value,
            AcceptancePlaybackStatePresentation(state: .recovering(request)).value,
            AcceptancePlaybackStatePresentation(state: .playing(request)).value,
            AcceptancePlaybackStatePresentation(state: .paused(request)).value,
            AcceptancePlaybackStatePresentation(state: .stopped).value,
            AcceptancePlaybackStatePresentation(state: .failed(failure)).value,
        ]

        XCTAssertEqual(presentations, [
            "idle", "preparing", "buffering", "recovering", "playing", "paused", "stopped",
            "failed:decoder.invalid-data",
        ])
        for presentation in presentations {
            XCTAssertFalse(presentation.contains(secretChannelID))
            XCTAssertFalse(presentation.contains(secretTitle))
            XCTAssertFalse(presentation.contains(secretURL))
            XCTAssertFalse(presentation.contains(failure.userMessage))
        }
    }

    func testAcceptancePlaybackStatePresentationPrefersDiagnosticCodeWithoutSecrets() {
        let secretChannelID = "secret-channel-id"
        let secretTitle = "Secret Channel Title"
        let secretURL = "https://user:password@example.test/live?token=secret"
        let failure = PlaybackFailure(
            code: "public-\(secretChannelID)",
            userMessage: "Could not play \(secretTitle) from \(secretURL)",
            diagnosticCode: "video.decode.status.-12909"
        )

        let presentation = AcceptancePlaybackStatePresentation(
            state: .failed(failure)
        ).value

        XCTAssertEqual(presentation, "failed:video.decode.status.-12909")
        XCTAssertFalse(presentation.contains(secretChannelID))
        XCTAssertFalse(presentation.contains(secretTitle))
        XCTAssertFalse(presentation.contains(secretURL))
        XCTAssertFalse(presentation.contains(failure.userMessage))
    }

    func testAcceptanceFocusPolicyOwnsEveryRealFlowBoundaryOnlyWhenExactLaunchIsActive() {
        let acceptance = AcceptanceFocusPolicy(isEnabled: true)
        XCTAssertEqual(acceptance.initialRootTab, .sources)
        XCTAssertEqual(acceptance.initialSourceControl, .add)
        XCTAssertEqual(acceptance.sourceControlAfterEditorDismissal, .playlistRefresh)
        XCTAssertTrue(acceptance.focusesFirstChannel)
        XCTAssertEqual(acceptance.initialPlayerControl, .settings)

        let normal = AcceptanceFocusPolicy(isEnabled: false)
        XCTAssertEqual(normal.initialRootTab, .channels)
        XCTAssertNil(normal.initialSourceControl)
        XCTAssertNil(normal.sourceControlAfterEditorDismissal)
        XCTAssertFalse(normal.focusesFirstChannel)
        XCTAssertEqual(normal.initialPlayerControl, .playPause)

        #if os(tvOS)
        XCTAssertEqual(
            SourceProfileEditorFocusPolicy(protectsAcceptanceSourceValue: true).initialTarget,
            .save
        )
        XCTAssertNil(
            SourceProfileEditorFocusPolicy(protectsAcceptanceSourceValue: false).initialTarget
        )
        #endif
    }
    #endif

    func testLiveRuntimeLoadIsDetachedCoalescedAndCached() async throws {
        let repository = RepositorySpy(profiles: [])
        let factory = BootstrapRuntimeFactoryProbe(repository: repository, blocksFirstAttempt: true)
        let loader = LiveLibraryRuntimeLoader {
            try await factory.makeRuntime(
                inheritedTaskLocal: BootstrapLoadTaskContext.inheritedMarker
            )
        }

        let first = Task {
            try await BootstrapLoadTaskContext.$inheritedMarker.withValue(true) {
                try await loader.load()
            }
        }
        await factory.waitUntilAttemptCount(1)
        let second = Task { try await loader.load() }
        for _ in 0..<50 {
            await Task.yield()
        }

        let countWhileBlocked = await factory.attemptCount
        XCTAssertEqual(countWhileBlocked, 1)
        await factory.releaseFirstAttempt()
        _ = try await first.value
        _ = try await second.value
        _ = try await loader.load()

        let finalCount = await factory.attemptCount
        let inheritedTaskLocal = await factory.inheritedTaskLocal
        XCTAssertEqual(finalCount, 1)
        XCTAssertEqual(inheritedTaskLocal, false)
    }

    func testLiveRuntimeFailureCanRetryAndBootstrapSharesTheSuccessfulRuntime() async throws {
        let repository = RepositorySpy(profiles: [])
        let factory = BootstrapRuntimeFactoryProbe(repository: repository, failsFirstAttempt: true)
        let loader = LiveLibraryRuntimeLoader {
            try await factory.makeRuntime(
                inheritedTaskLocal: BootstrapLoadTaskContext.inheritedMarker
            )
        }
        let bootstrap = LiveAppBootstrap(
            runtimeLoader: loader,
            libraryChanges: LibraryChangeSignal(),
            backgroundScheduler: BootstrapBackgroundSchedulerSpy()
        )

        do {
            _ = try await bootstrap.dependencies()
            XCTFail("Expected the first runtime construction to fail")
        } catch is BootstrapProbeError {
            // Expected: a failed shared task must be discarded for retry.
        }

        let dependencies = try await bootstrap.dependencies()
        let profiles = try await dependencies.repository.profiles()
        let attemptCount = await factory.attemptCount

        XCTAssertTrue(profiles.isEmpty)
        XCTAssertEqual(attemptCount, 2)
    }

    func testRuntimePreparationRetriesFailureAndSharesSuccessfulPreparation() async throws {
        let repository = RepositorySpy(profiles: [])
        let prepare = BootstrapRetryingPrepareProbe()
        let loader = LiveLibraryRuntimeLoader {
            LiveLibraryRuntime(repository: repository, refresh: { _, _, _ in [] },
                prepare: { try await prepare.run() }, maintenance: {})
        }
        do {
            try await loader.prepare()
            XCTFail("首次准备应返回注入的错误")
        } catch is BootstrapProbeError {}

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<10 { group.addTask { try await loader.prepare() } }
            try await group.waitForAll()
        }
        try await loader.prepare()
        let attempts = await prepare.attemptCount
        XCTAssertEqual(attempts, 2, "并发入口应共享一次成功准备；失败不能永久缓存")
    }

    func testInitialLibraryUsesPreparedCacheBeforeBlockedMaintenanceCompletes() async {
        await assertInitialLibraryUsesPreparedCacheBeforeBlockedMaintenanceCompletes(
            prefersReducedResourceUsage: false
        )
    }

    func testReducedResourcePreferencePreservesInitialCachedLibraryBeforeBlockedMaintenanceCompletes() async {
        await assertInitialLibraryUsesPreparedCacheBeforeBlockedMaintenanceCompletes(
            prefersReducedResourceUsage: true
        )
    }

    private func assertInitialLibraryUsesPreparedCacheBeforeBlockedMaintenanceCompletes(
        prefersReducedResourceUsage: Bool
    ) async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = SourceProfile(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            name: "Source",
            m3uURL: URL(string: "https://example.test/list.m3u")!,
            epgURL: URL(string: "https://example.test/epg.xml")!,
            m3uRefreshInterval: .sixHours,
            epgRefreshInterval: .daily,
            m3uStatus: ResourceRefreshStatus(),
            epgStatus: ResourceRefreshStatus(),
            createdAt: now,
            updatedAt: now
        )
        let channel = Channel(
            sourceProfileID: profile.id,
            displayName: "Cached Channel",
            streamURL: URL(string: "https://example.test/live")!,
            tvgID: nil,
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 0
        )
        let repository = RepositorySpy(profiles: [profile])
        let maintenance = BootstrapBlockingMaintenanceProbe()
        let completion = BootstrapOpeningCompletionProbe()
        let opened = expectation(description: "Initial library returned before optional maintenance")
        let foregroundSleeping = prefersReducedResourceUsage
            ? expectation(description: "Reduced foreground work is deferred") : nil
        let automaticWork = expectation(description: "Reduced mode must not start automatic refresh")
        automaticWork.isInverted = true
        let refresh: AppModel.Refresh = { _, _, _ in automaticWork.fulfill(); return [] }
        let dependencies = AppDependencies(
            libraryStartup: LibraryStartup {
                try await maintenance.purgeUnreferencedSnapshots()
            },
            foregroundRefreshDriver: ForegroundRefreshDriver(
                loadProfiles: { automaticWork.fulfill(); return [profile] },
                refresh: refresh,
                sleep: { foregroundSleeping?.fulfill(); try await Task.sleep(for: .seconds(3_600)) },
                reportStatus: { _ in XCTFail("Automatic foreground refresh must remain deferred") }
            ),
            backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                scheduler: BootstrapBackgroundSchedulerSpy(),
                loadProfiles: { [profile] },
                refresh: refresh,
                reportStatus: { _ in }
            ),
            repository: repository,
            refresh: refresh,
            prepare: {
                await repository.replaceChannels(
                    profileID: profile.id,
                    channels: [channel]
                )
            }
        )
        let model = AppModel(
            repository: repository,
            refresh: dependencies.refresh,
            now: { now }
        )

        dependencies.foregroundRefreshDriver.setPrefersReducedResourceUsage(prefersReducedResourceUsage)
        dependencies.backgroundRefreshRegistrar.setPrefersReducedResourceUsage(prefersReducedResourceUsage)
        if prefersReducedResourceUsage {
            dependencies.foregroundRefreshDriver.activate()
        }
        defer { dependencies.foregroundRefreshDriver.deactivate() }
        let opening = Task {
            let result = await dependencies.openInitialLibrary(using: model)
            await completion.recordCompletion()
            opened.fulfill()
            return result
        }
        await maintenance.waitUntilAttempted()
        await fulfillment(of: [opened], timeout: 2)
        if let foregroundSleeping {
            await fulfillment(of: [foregroundSleeping], timeout: 2)
        }
        let completedBeforeCleanupRelease = await completion.isComplete

        XCTAssertEqual(model.channels, [channel])
        await maintenance.release()
        let didOpen = await opening.value
        XCTAssertTrue(didOpen)
        XCTAssertTrue(dependencies.foregroundRefreshDriver.isInitialLibraryLoadComplete)
        XCTAssertTrue(completedBeforeCleanupRelease)
        await fulfillment(of: [automaticWork], timeout: 0.05)
    }

    func testInitialLibraryPreparationFailureKeepsLibraryClosedUntilRetrySucceeds() async {
        let repository = RepositorySpy(profiles: [])
        let prepare = BootstrapRetryingPrepareProbe()
        let foreground = ForegroundRefreshDriver(
            loadProfiles: { try await repository.profiles() },
            refresh: { _, _, _ in [] },
            reportStatus: { _ in }
        )
        defer { foreground.deactivate() }
        foreground.activate()
        let dependencies = AppDependencies(
            libraryStartup: LibraryStartup {},
            foregroundRefreshDriver: foreground,
            backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                scheduler: BootstrapBackgroundSchedulerSpy(),
                loadProfiles: { try await repository.profiles() },
                refresh: { _, _, _ in [] },
                reportStatus: { _ in }
            ),
            repository: repository,
            prepare: {
                try await prepare.run()
            }
        )
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] }
        )

        let firstOpen = await dependencies.openInitialLibrary(using: model)
        let firstSnapshot = await repository.snapshot()

        XCTAssertFalse(firstOpen)
        XCTAssertFalse(foreground.isInitialLibraryLoadComplete)
        XCTAssertEqual(firstSnapshot.profileLookupCount, 0)
        XCTAssertTrue(model.alertMessage?.contains("BootstrapProbeError") == true)
        XCTAssertTrue(model.alertMessage?.contains("expected") == true)

        let retryOpen = await dependencies.openInitialLibrary(using: model)
        let prepareAttemptCount = await prepare.attemptCount

        XCTAssertTrue(retryOpen)
        XCTAssertTrue(foreground.isInitialLibraryLoadComplete)
        XCTAssertEqual(prepareAttemptCount, 2)
        foreground.deactivate()
    }

    func testInitialLibraryReadFailureKeepsLibraryClosedUntilRetryAppliesSnapshot() async {
        let repository = RepositorySpy(profiles: [])
        await repository.setReadFailure(true)
        let foreground = ForegroundRefreshDriver(
            loadProfiles: { try await repository.profiles() },
            refresh: { _, _, _ in [] },
            reportStatus: { _ in }
        )
        defer { foreground.deactivate() }
        foreground.activate()
        let dependencies = AppDependencies(
            libraryStartup: LibraryStartup {},
            foregroundRefreshDriver: foreground,
            backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                scheduler: BootstrapBackgroundSchedulerSpy(),
                loadProfiles: { try await repository.profiles() },
                refresh: { _, _, _ in [] },
                reportStatus: { _ in }
            ),
            repository: repository
        )
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] }
        )

        let firstOpen = await dependencies.openInitialLibrary(using: model)

        XCTAssertFalse(firstOpen)
        XCTAssertFalse(foreground.isInitialLibraryLoadComplete)

        await repository.setReadFailure(false)
        let retryOpen = await dependencies.openInitialLibrary(using: model)

        XCTAssertTrue(retryOpen)
        XCTAssertTrue(foreground.isInitialLibraryLoadComplete)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertFalse(model.isLoading)
        foreground.deactivate()
    }

    func testFailedLibraryStartupCanRetryAndCompletesOnlyOnceAfterSuccess() async {
        let probe = BootstrapMaintenanceProbe(failFirstAttempt: true)
        let startup = LibraryStartup {
            try await probe.purgeUnreferencedSnapshots()
        }

        let firstOutcome = await startup.start()
        let firstFailure = await startup.lastFailure
        let retryOutcome = await startup.start()
        let failureAfterRetry = await startup.lastFailure
        let repeatedOutcome = await startup.start()
        let attemptCount = await probe.attemptCount

        XCTAssertEqual(firstOutcome, .failed)
        XCTAssertTrue(firstFailure?.typeName.contains("BootstrapProbeError") == true)
        XCTAssertTrue(firstFailure?.summary.contains("expected") == true)
        XCTAssertEqual(retryOutcome, .completed)
        XCTAssertNil(failureAfterRetry)
        XCTAssertEqual(repeatedOutcome, .alreadyCompleted)
        XCTAssertEqual(attemptCount, 2)
    }

    func testUnavailableDefaultRefreshPreservesDependencyFailureReason() async {
        let dependencies = AppDependencies(
            libraryStartup: LibraryStartup {},
            foregroundRefreshDriver: ForegroundRefreshDriver(
                loadProfiles: { [] },
                refresh: { _, _, _ in [] },
                reportStatus: { _ in }
            ),
            backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                scheduler: BootstrapBackgroundSchedulerSpy(),
                loadProfiles: { [] },
                refresh: { _, _, _ in [] },
                reportStatus: { _ in }
            )
        )

        let outcomes = await dependencies.refresh(UUID(), [.playlist, .epg], .manual)

        XCTAssertEqual(outcomes.count, 2)
        for outcome in outcomes {
            XCTAssertFalse(outcome.succeeded)
            XCTAssertTrue(outcome.message?.contains("ProductionDependencyError") == true)
            XCTAssertTrue(outcome.message?.contains("libraryUnavailable") == true)
        }
    }
}

private enum BootstrapProbeError: Error {
    case expected
}

private actor BootstrapRuntimeFactoryProbe {
    private let repository: RepositorySpy
    private let blocksFirstAttempt: Bool
    private let failsFirstAttempt: Bool
    private var attemptWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstAttemptRelease: CheckedContinuation<Void, Never>?
    private var isFirstAttemptReleased = false
    private(set) var attemptCount = 0
    private(set) var inheritedTaskLocal: Bool?

    init(
        repository: RepositorySpy,
        blocksFirstAttempt: Bool = false,
        failsFirstAttempt: Bool = false
    ) {
        self.repository = repository
        self.blocksFirstAttempt = blocksFirstAttempt
        self.failsFirstAttempt = failsFirstAttempt
    }

    func makeRuntime(inheritedTaskLocal: Bool) async throws -> LiveLibraryRuntime {
        attemptCount += 1
        let attempt = attemptCount
        self.inheritedTaskLocal = inheritedTaskLocal
        for waiter in attemptWaiters {
            waiter.resume()
        }
        attemptWaiters = []

        if blocksFirstAttempt, attempt == 1, !isFirstAttemptReleased {
            await withCheckedContinuation { continuation in
                firstAttemptRelease = continuation
            }
        }
        if failsFirstAttempt, attempt == 1 {
            throw BootstrapProbeError.expected
        }

        let repository = repository
        return LiveLibraryRuntime(
            repository: repository,
            refresh: { _, resources, _ in
                resources.map {
                    RefreshOutcome(resource: $0, succeeded: true, message: nil)
                }
            },
            prepare: {},
            maintenance: {}
        )
    }

    func waitUntilAttemptCount(_ expectedCount: Int) async {
        guard attemptCount < expectedCount else { return }
        await withCheckedContinuation { continuation in
            attemptWaiters.append(continuation)
        }
    }

    func releaseFirstAttempt() {
        isFirstAttemptReleased = true
        firstAttemptRelease?.resume()
        firstAttemptRelease = nil
    }
}

private actor BootstrapMaintenanceProbe: LibrarySnapshotMaintenance {
    private(set) var attemptCount = 0
    private let failFirstAttempt: Bool

    init(failFirstAttempt: Bool = false) {
        self.failFirstAttempt = failFirstAttempt
    }

    func purgeUnreferencedSnapshots() throws {
        attemptCount += 1
        if failFirstAttempt && attemptCount == 1 {
            throw BootstrapProbeError.expected
        }
    }
}

private actor BootstrapBlockingMaintenanceProbe: LibrarySnapshotMaintenance {
    private var attemptedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var hasAttempted = false

    func purgeUnreferencedSnapshots() async throws {
        hasAttempted = true
        for waiter in attemptedWaiters {
            waiter.resume()
        }
        attemptedWaiters = []
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilAttempted() async {
        guard !hasAttempted else { return }
        await withCheckedContinuation { continuation in
            attemptedWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor BootstrapOpeningCompletionProbe {
    private(set) var isComplete = false

    func recordCompletion() {
        isComplete = true
    }
}

private actor BootstrapRetryingPrepareProbe {
    private(set) var attemptCount = 0

    func run() throws {
        attemptCount += 1
        if attemptCount == 1 {
            throw BootstrapProbeError.expected
        }
    }
}

@MainActor
private final class BootstrapBackgroundSchedulerSpy: BackgroundRefreshScheduling {
    private(set) var registrationCount = 0
    private(set) var cancelledIdentifiers: [String] = []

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
    }

    func submit(identifier: String, earliestBeginDate: Date) async throws {
        _ = identifier
        _ = earliestBeginDate
    }
}
