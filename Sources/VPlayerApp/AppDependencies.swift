// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreGraphics
import CryptoKit
import Foundation
import OSLog
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import VPlayerCore
import VPlayerPlayback

@MainActor
final class ChannelLogoCache {
    static let shared = ChannelLogoCache()

    private struct NegativeCacheEntry {
        let recordedAt: Date
        let expiresAt: Date
    }

    private enum LoadResult {
        case loaded(DecodedChannelLogo)
        case failed(ChannelLogoLoadFailureKind)
    }

    private let memoryCache = NSCache<NSURL, ChannelLogoImage>()
    private let dataLoader: any ChannelLogoDataLoading
    private let imageDecoder: any ChannelLogoImageDecoding
    private let diskCache: ChannelLogoDiskCache?
    private let maximumResponseBytes: Int
    private let transientNegativeTTL: TimeInterval
    private let permanentNegativeTTL: TimeInterval
    private let maximumNegativeCacheEntries: Int
    private let now: @Sendable () -> Date
    private var negativeCache: [URL: NegativeCacheEntry] = [:]
    private struct LogoRequest {
        let identifier: UUID
        var waiters: [UUID: CheckedContinuation<ChannelLogoImage?, Never>]
        let task: Task<Void, Never>
    }

    private var inFlight: [URL: LogoRequest] = [:]

    #if DEBUG
    func inFlightWaiterCountForTesting(for url: URL) -> Int {
        inFlight[url]?.waiters.count ?? 0
    }

    func inFlightLoadTaskForTesting(for url: URL) -> Task<Void, Never>? {
        inFlight[url]?.task
    }
    #endif

    init(
        dataLoader: any ChannelLogoDataLoading = LiveChannelLogoDataLoader.makeFastFail(),
        imageDecoder: any ChannelLogoImageDecoding = ChannelLogoImageDecoder(),
        fileManager: FileManager = .default,
        cacheDirectory: URL? = nil,
        memoryCostLimit: Int = 64 * 1_024 * 1_024,
        diskCapacity: Int = 128 * 1_024 * 1_024,
        maximumResponseBytes: Int = 8 * 1_024 * 1_024,
        transientNegativeTTL: TimeInterval = 60,
        permanentNegativeTTL: TimeInterval = 600,
        maximumNegativeCacheEntries: Int = 2_048,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.dataLoader = dataLoader
        self.imageDecoder = imageDecoder
        self.maximumResponseBytes = maximumResponseBytes
        self.transientNegativeTTL = transientNegativeTTL
        self.permanentNegativeTTL = permanentNegativeTTL
        self.maximumNegativeCacheEntries = maximumNegativeCacheEntries
        self.now = now
        memoryCache.totalCostLimit = memoryCostLimit
        memoryCache.countLimit = 256

        do {
            let directory = try cacheDirectory
                ?? Self.defaultCacheDirectory(fileManager: fileManager)
            diskCache = try ChannelLogoDiskCache(
                directory: directory,
                capacity: diskCapacity
            )
        } catch {
            // A cache failure must not prevent the channel browser from loading.
            // The in-memory layer and direct network request remain available.
            diskCache = nil
        }
    }

    func image(for url: URL) async -> ChannelLogoImage? {
        guard !Task.isCancelled else { return nil }
        if let image = memoryCache.object(forKey: url as NSURL) {
            return image
        }
        if isNegativelyCached(url) {
            return nil
        }
        let waiter = UUID()
        let image: ChannelLogoImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                if var request = inFlight[url] {
                    request.waiters[waiter] = continuation
                    inFlight[url] = request
                } else {
                    let identifier = UUID()
                    let task = Task { [weak self] in
                        guard let self else { return }
                        let result = await self.loadLogo(for: url)
                        self.completeLogoRequest(for: url, identifier: identifier, result: result)
                    }
                    inFlight[url] = LogoRequest(
                        identifier: identifier, waiters: [waiter: continuation], task: task
                    )
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelLogoWaiter(waiter, for: url) }
        }
        return Task.isCancelled ? nil : image
    }

    private func cancelLogoWaiter(_ waiter: UUID, for url: URL) {
        guard var request = inFlight[url],
              let continuation = request.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        if request.waiters.isEmpty {
            // Remove before cancelling so a new visible consumer can start a
            // fresh generation while the old download acknowledges cancellation.
            inFlight.removeValue(forKey: url)
            request.task.cancel()
        } else {
            inFlight[url] = request
        }
    }

    private func completeLogoRequest(
        for url: URL, identifier: UUID, result: LoadResult
    ) {
        guard let request = inFlight[url], request.identifier == identifier else { return }
        inFlight.removeValue(forKey: url)
        let image: ChannelLogoImage?
        switch result {
        case let .loaded(loaded):
            negativeCache.removeValue(forKey: url)
            memoryCache.setObject(loaded.image, forKey: url as NSURL, cost: loaded.cost)
            image = loaded.image
        case let .failed(kind):
            recordNegativeCache(for: url, kind: kind)
            image = nil
        }
        for continuation in request.waiters.values {
            continuation.resume(returning: image)
        }
    }

    func memoryCachedImage(for url: URL) -> ChannelLogoImage? {
        memoryCache.object(forKey: url as NSURL)
    }

    /// Reads an already cached logo from memory or disk without issuing any
    /// network request. Used by Now Playing artwork loading.
    func diskCachedImage(for url: URL) async -> ChannelLogoImage? {
        if let image = memoryCache.object(forKey: url as NSURL) {
            return image
        }
        guard !Task.isCancelled, let diskCache else { return nil }
        let diskKey = Self.diskKey(for: url)
        guard let data = await diskCache.data(
            forKey: diskKey,
            maximumByteCount: maximumResponseBytes
        ), !Task.isCancelled else {
            return nil
        }
        guard let decoded = await decode(data) else {
            if !Task.isCancelled {
                await diskCache.removeData(forKey: diskKey)
            }
            return nil
        }
        guard !Task.isCancelled else { return nil }
        memoryCache.setObject(decoded.image, forKey: url as NSURL, cost: decoded.cost)
        return decoded.image
    }

    func cachedCGImage(for url: URL) async -> CGImage? {
        await diskCachedImage(for: url)?.logoCGImage
    }

    static func defaultCacheDirectory(
        fileManager: FileManager = .default
    ) throws -> URL {
        let cachesRoot = try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return cachesRoot
            .appendingPathComponent("VPlayer", isDirectory: true)
            .appendingPathComponent("ChannelLogos", isDirectory: true)
    }

    private func isNegativelyCached(_ url: URL) -> Bool {
        guard let entry = negativeCache[url] else { return false }
        if entry.expiresAt > now() {
            return true
        }
        negativeCache.removeValue(forKey: url)
        return false
    }

    private func recordNegativeCache(for url: URL, kind: ChannelLogoLoadFailureKind) {
        let ttl: TimeInterval
        switch kind {
        case .cancelled:
            return
        case .transient:
            ttl = transientNegativeTTL
        case .permanent:
            ttl = permanentNegativeTTL
        }
        guard ttl > 0, maximumNegativeCacheEntries > 0 else { return }
        let currentDate = now()
        if negativeCache[url] == nil, negativeCache.count >= maximumNegativeCacheEntries {
            negativeCache = negativeCache.filter { $0.value.expiresAt > currentDate }
            if negativeCache.count >= maximumNegativeCacheEntries {
                let overflowCount = negativeCache.count - maximumNegativeCacheEntries + 1
                let keysToEvict = negativeCache
                    .sorted { $0.value.recordedAt < $1.value.recordedAt }
                    .prefix(overflowCount)
                    .map(\.key)
                for key in keysToEvict {
                    negativeCache.removeValue(forKey: key)
                }
            }
        }
        negativeCache[url] = NegativeCacheEntry(
            recordedAt: currentDate,
            expiresAt: currentDate.addingTimeInterval(ttl)
        )
    }

    private func loadLogo(for url: URL) async -> LoadResult {
        guard !Task.isCancelled else { return .failed(.cancelled) }
        let diskKey = Self.diskKey(for: url)
        if let diskCache,
           let data = await diskCache.data(
            forKey: diskKey,
            maximumByteCount: maximumResponseBytes
        ) {
            guard !Task.isCancelled else { return .failed(.cancelled) }
            if let decoded = await decode(data) {
                return Task.isCancelled ? .failed(.cancelled) : .loaded(decoded)
            }
            guard !Task.isCancelled else { return .failed(.cancelled) }
            await diskCache.removeData(forKey: diskKey)
        }

        guard !Task.isCancelled else { return .failed(.cancelled) }
        let dataResult = await dataLoader.loadData(
            for: url,
            maximumByteCount: maximumResponseBytes
        )
        guard !Task.isCancelled else { return .failed(.cancelled) }
        let data: Data
        switch dataResult {
        case let .data(loadedData):
            data = loadedData
        case let .failed(kind):
            return .failed(kind)
        }
        guard let decoded = await decode(data) else {
            return Task.isCancelled ? .failed(.cancelled) : .failed(.permanent)
        }
        guard !Task.isCancelled else { return .failed(.cancelled) }
        if let diskCache {
            await diskCache.store(
                data,
                forKey: diskKey,
                maximumByteCount: maximumResponseBytes
            )
        }
        return Task.isCancelled ? .failed(.cancelled) : .loaded(decoded)
    }

    private func decode(_ data: Data) async -> DecodedChannelLogo? {
        let imageDecoder = imageDecoder
        return await Task.detached(priority: .utility) {
            imageDecoder.decodeThumbnail(from: data)
        }.value
    }

    private static func diskKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

protocol LibrarySnapshotMaintenance: Sendable {
    func purgeUnreferencedSnapshots() async throws
}

extension SwiftDataLibraryStore: LibrarySnapshotMaintenance {}

enum LibraryStartupOutcome: Equatable, Sendable {
    case completed
    case alreadyCompleted
    case failed
}

actor LibraryStartup {
    typealias Maintenance = @Sendable () async throws -> Void

    private let maintenance: Maintenance
    private var runningTask: Task<ErrorDiagnosticSnapshot?, Never>?
    private var isCompleted = false
    private(set) var lastFailure: ErrorDiagnosticSnapshot?

    init(maintenance: @escaping Maintenance) {
        self.maintenance = maintenance
    }

    func start() async -> LibraryStartupOutcome {
        if isCompleted {
            return .alreadyCompleted
        }
        if let runningTask {
            return await runningTask.value == nil ? .alreadyCompleted : .failed
        }

        let maintenance = maintenance
        let task = Task<ErrorDiagnosticSnapshot?, Never> {
            do {
                try await maintenance()
                return nil
            } catch {
                return .init(error)
            }
        }
        runningTask = task
        let failure = await task.value
        runningTask = nil
        lastFailure = failure
        if failure == nil {
            isCompleted = true
            return .completed
        }
        if let failure {
            logger.error("资料库维护失败（\(failure.typeName, privacy: .public)；\(failure.summary, privacy: .private)）。")
        }
        return .failed
    }
}

struct LiveLibraryRuntime: Sendable {
    typealias Refresh = @Sendable (
        UUID,
        Set<RefreshResource>,
        RefreshTrigger
    ) async -> [RefreshOutcome]
    typealias Operation = @Sendable () async throws -> Void

    let repository: any LibraryRepository & RefreshSnapshotCommitting
        & ConditionalRefreshStatusWriting
    let refresh: Refresh
    let prepare: Operation
    let maintenance: Operation
}

/// Owns the one production-library construction task shared by the initial
/// scene, foreground scheduling, and a background launch. The factory runs in
/// a detached user-initiated task so opening or recovering the SwiftData store
/// can never hold MainActor before the first SwiftUI frame. Failed attempts are
/// deliberately not cached, allowing the launch retry UI to try again.
actor LiveLibraryRuntimeLoader {
    typealias Factory = @Sendable () async throws -> LiveLibraryRuntime

    private struct RunningLoad {
        let id: UUID
        let task: Task<LiveLibraryRuntime, Error>
    }

    private let factory: Factory
    private var loadedRuntime: LiveLibraryRuntime?
    private var runningLoad: RunningLoad?
    private var preparationTask: Task<Void, Error>?
    private var preparationID: UUID?

    func prepare() async throws {
        if let preparationTask { return try await preparationTask.value }
        let runtime = try await load()
        if let preparationTask { return try await preparationTask.value }
        let id = UUID()
        let task = Task { try await runtime.prepare() }
        preparationID = id
        preparationTask = task
        do { try await task.value }
        catch {
            if preparationID == id { preparationTask = nil; preparationID = nil }
            throw error
        }
    }

    init(factory: @escaping Factory) {
        self.factory = factory
    }

    func load() async throws -> LiveLibraryRuntime {
        if let loadedRuntime {
            return loadedRuntime
        }
        if let runningLoad {
            return try await resolve(runningLoad)
        }

        let factory = factory
        let runningLoad = RunningLoad(
            id: UUID(),
            task: Task.detached(priority: .userInitiated) {
                try await factory()
            }
        )
        self.runningLoad = runningLoad
        return try await resolve(runningLoad)
    }

    private func resolve(_ load: RunningLoad) async throws -> LiveLibraryRuntime {
        do {
            let runtime = try await load.task.value
            if runningLoad?.id == load.id {
                loadedRuntime = runtime
                runningLoad = nil
            }
            return runtime
        } catch {
            if runningLoad?.id == load.id {
                runningLoad = nil
            }
            throw error
        }
    }
}

private func makeProductionLibraryRuntime(
    onPersistedOutcome: @escaping RefreshCoordinator.PersistedOutcomeHandler,
    onRefreshStarted: @escaping RefreshCoordinator.RefreshStartedHandler
) throws -> LiveLibraryRuntime {
    let container = try VPlayerModelContainer.make()
    let repository = SwiftDataLibraryStore(
        modelContainer: container,
        profileMirror: SourceProfileMirror(defaults: .standard)
    )
    let coordinator = RefreshCoordinator(
        repository: repository,
        downloader: URLSessionBoundedDownloader(),
        onPersistedOutcome: onPersistedOutcome,
        onRefreshStarted: onRefreshStarted
    )
    let refresh: LiveLibraryRuntime.Refresh = { profileID, resources, trigger in
        await coordinator.refresh(
            profileID: profileID,
            resources: resources,
            trigger: trigger
        )
    }
    return LiveLibraryRuntime(
        repository: repository,
        refresh: refresh,
        prepare: {
            // tvOS can delete the Caches-resident store between launches.
            // Restore the non-refetchable source profiles before the first
            // library read.
            if try await repository.synchronizeProfileMirror() > 0 {
                logger.notice("Restored source profiles after a purged persistent store.")
            }
            try await repository.recoverInterruptedRefreshes()
        },
        maintenance: {
            URLSessionBoundedDownloader.purgeOrphanedDownloads()
            try await repository.purgeUnreferencedSnapshots()
        }
    )
}

@MainActor
final class LiveAppBootstrap {
    let foregroundRefreshDriver: ForegroundRefreshDriver
    let backgroundRefreshRegistrar: BackgroundRefreshRegistrar

    private let runtimeLoader: LiveLibraryRuntimeLoader
    private let libraryChanges: LibraryChangeSignal
    private var loadedDependencies: AppDependencies?

    static func production() -> LiveAppBootstrap {
        let libraryChanges = LibraryChangeSignal()
        let onPersistedOutcome: RefreshCoordinator.PersistedOutcomeHandler = {
            [weak libraryChanges] profileID, outcome in
            await MainActor.run {
                libraryChanges?.notify(
                    profileID: profileID,
                    resource: outcome.resource,
                    includesSnapshotData: outcome.succeeded
                )
            }
        }
        let onRefreshStarted: RefreshCoordinator.RefreshStartedHandler = {
            [weak libraryChanges] profileID, resource in
            await MainActor.run {
                libraryChanges?.notifyRefreshStarted(
                    profileID: profileID,
                    resource: resource
                )
            }
        }
        let runtimeLoader = LiveLibraryRuntimeLoader {
            try makeProductionLibraryRuntime(
                onPersistedOutcome: onPersistedOutcome,
                onRefreshStarted: onRefreshStarted
            )
        }
        return LiveAppBootstrap(
            runtimeLoader: runtimeLoader,
            libraryChanges: libraryChanges
        )
    }

    init(
        runtimeLoader: LiveLibraryRuntimeLoader,
        libraryChanges: LibraryChangeSignal,
        backgroundScheduler: (any BackgroundRefreshScheduling)? = nil
    ) {
        self.runtimeLoader = runtimeLoader
        self.libraryChanges = libraryChanges

        let loadProfiles: ForegroundRefreshDriver.LoadProfiles = {
            let runtime = try await runtimeLoader.load()
            try await runtimeLoader.prepare()
            return try await runtime.repository.profiles()
        }
        let refresh: ForegroundRefreshDriver.Refresh = {
            profileID,
            resources,
            trigger in
            do {
                let runtime = try await runtimeLoader.load()
                try await runtimeLoader.prepare()
                return await runtime.refresh(profileID, resources, trigger)
            } catch {
                return libraryFailureOutcomes(resources: resources, diagnostic: .init(error))
            }
        }
        foregroundRefreshDriver = ForegroundRefreshDriver(
            loadProfiles: loadProfiles,
            refresh: refresh,
            reportStatus: { _ in }
        )
        if let backgroundScheduler {
            backgroundRefreshRegistrar = BackgroundRefreshRegistrar(
                scheduler: backgroundScheduler,
                loadProfiles: loadProfiles,
                refresh: refresh,
                reportStatus: { _ in }
            )
        } else {
            backgroundRefreshRegistrar = BackgroundRefreshRegistrar(
                loadProfiles: loadProfiles,
                refresh: refresh,
                reportStatus: { _ in }
            )
        }
    }

    func dependencies() async throws -> AppDependencies {
        if let loadedDependencies {
            return loadedDependencies
        }
        let runtime = try await runtimeLoader.load()
        try Task.checkCancellation()
        if let loadedDependencies {
            return loadedDependencies
        }

        let runtimeLoader = runtimeLoader
        let dependencies = AppDependencies(
            libraryStartup: LibraryStartup(maintenance: runtime.maintenance),
            foregroundRefreshDriver: foregroundRefreshDriver,
            backgroundRefreshRegistrar: backgroundRefreshRegistrar,
            repository: runtime.repository,
            refresh: runtime.refresh,
            prepare: { try await runtimeLoader.prepare() },
            libraryChanges: libraryChanges
        )
        loadedDependencies = dependencies
        return dependencies
    }
}

@MainActor
struct AppDependencies {
    typealias Refresh = AppModel.Refresh
    typealias Prepare = @Sendable () async throws -> Void
    typealias PlaybackPresentationProvider = @Sendable () async throws -> AsyncStream<PlaybackPresentationReplacement>
    typealias PlaybackMediaInformationProvider = @Sendable () async -> AsyncStream<PlaybackMediaInformation?>
    typealias PlaybackMetricsProvider = @Sendable (Duration) async -> PlaybackMetricsSnapshot?

    let repository: any LibraryRepository
    let refresh: Refresh
    let prepare: Prepare
    let playbackSettings: PlaybackSettingsStore
    let nowPlaying: PlaybackNowPlayingCoordinator
    let channelBrowsingSettings: ChannelBrowsingSettingsStore
    let playbackEngine: any PlaybackEngine
    let playbackPresentationController: (any PlaybackPresentationControlling)?
    let playbackPresentationProvider: PlaybackPresentationProvider
    let playbackMediaInformationProvider: PlaybackMediaInformationProvider
    let playbackMetricsProvider: PlaybackMetricsProvider
    let exposesAcceptanceMetrics: Bool
    let exposesAcceptanceState: Bool
    /// False when the persistent store could not be opened at all. Every
    /// repository call then fails, so the UI shows a dedicated explanation
    /// instead of a generic "try again later" alert on every screen.
    let isLibraryAvailable: Bool
    let libraryUnavailableDiagnostic: ErrorDiagnosticSnapshot?
    let libraryChanges: LibraryChangeSignal
    let libraryStartup: LibraryStartup
    let foregroundRefreshDriver: ForegroundRefreshDriver
    let backgroundRefreshRegistrar: BackgroundRefreshRegistrar

    init(
        libraryStartup: LibraryStartup,
        foregroundRefreshDriver: ForegroundRefreshDriver,
        backgroundRefreshRegistrar: BackgroundRefreshRegistrar,
        repository: any LibraryRepository = UnavailableLibraryRepository(),
        refresh: @escaping Refresh = { _, resources, _ in
            libraryFailureOutcomes(
                resources: resources,
                diagnostic: .init(ProductionDependencyError.libraryUnavailable)
            )
        },
        prepare: @escaping Prepare = {},
        playbackSettings: PlaybackSettingsStore = PlaybackSettingsStore(),
        channelBrowsingSettings: ChannelBrowsingSettingsStore = ChannelBrowsingSettingsStore(),
        playbackEngine: (any PlaybackEngine)? = nil,
        playbackPresentationProvider: PlaybackPresentationProvider? = nil,
        playbackMediaInformationProvider: PlaybackMediaInformationProvider? = nil,
        playbackMetricsProvider: PlaybackMetricsProvider? = nil,
        exposesAcceptanceMetrics: Bool = false,
        exposesAcceptanceState: Bool = false,
        isLibraryAvailable: Bool = true,
        libraryUnavailableDiagnostic: ErrorDiagnosticSnapshot? = nil,
        libraryChanges: LibraryChangeSignal = LibraryChangeSignal()
    ) {
        self.isLibraryAvailable = isLibraryAvailable
        self.libraryUnavailableDiagnostic = libraryUnavailableDiagnostic
        self.repository = repository
        self.refresh = refresh
        if let store = repository as? SwiftDataLibraryStore {
            self.prepare = {
                try await libraryChanges.observeCommittedChanges(in: store)
                try await prepare()
            }
        } else {
            self.prepare = prepare
        }
        self.playbackSettings = playbackSettings
        self.nowPlaying = PlaybackNowPlayingCoordinator()
        self.channelBrowsingSettings = channelBrowsingSettings
        let resolvedPlaybackEngine: any PlaybackEngine
        if let playbackEngine {
            resolvedPlaybackEngine = playbackEngine
            let presentationController = playbackEngine as? any PlaybackPresentationControlling
            self.playbackPresentationController = presentationController
            self.playbackPresentationProvider = playbackPresentationProvider ?? {
                guard let presentationController else {
                    return AsyncStream { continuation in continuation.finish() }
                }
                return try await presentationController.presentations()
            }
            self.playbackMediaInformationProvider = playbackMediaInformationProvider ?? {
                AsyncStream<PlaybackMediaInformation?> { continuation in
                    continuation.finish()
                }
            }
            self.playbackMetricsProvider = playbackMetricsProvider ?? { _ in nil }
        } else {
            let controller = PlaybackController()
            resolvedPlaybackEngine = controller
            self.playbackPresentationController = controller
            self.playbackPresentationProvider = {
                try await controller.presentations()
            }
            self.playbackMediaInformationProvider = {
                await controller.playbackMediaInformation()
            }
            self.playbackMetricsProvider = { window in
                await controller.playbackMetricsSnapshot(window: window)
            }
        }
        self.playbackEngine = resolvedPlaybackEngine
        self.libraryChanges = libraryChanges
        self.exposesAcceptanceMetrics = exposesAcceptanceMetrics
        self.exposesAcceptanceState = exposesAcceptanceState
        self.libraryStartup = libraryStartup
        self.foregroundRefreshDriver = foregroundRefreshDriver
        self.backgroundRefreshRegistrar = backgroundRefreshRegistrar

        let tuningSelection = PlaybackTuningSelectionController(
            engine: resolvedPlaybackEngine
        )
        playbackSettings.setTuningChangeHandler(tuningSelection.apply)
        // A stored buffer length has to reach the engine before the first stream
        // starts, otherwise the setting only takes effect once it is changed.
        tuningSelection.apply(playbackSettings.tuning)
    }

    static func live() -> Self {
        do {
            let libraryChanges = LibraryChangeSignal()
            let runtime = try makeProductionLibraryRuntime(
                onPersistedOutcome: { [weak libraryChanges] profileID, outcome in
                    await MainActor.run {
                        libraryChanges?.notify(
                            profileID: profileID,
                            resource: outcome.resource,
                            includesSnapshotData: outcome.succeeded
                        )
                    }
                },
                onRefreshStarted: { [weak libraryChanges] profileID, resource in
                    await MainActor.run {
                        libraryChanges?.notifyRefreshStarted(
                            profileID: profileID,
                            resource: resource
                        )
                    }
                }
            )

            return make(
                repository: runtime.repository,
                refresh: runtime.refresh,
                libraryChanges: libraryChanges,
                libraryStartup: LibraryStartup(maintenance: runtime.maintenance),
                prepare: runtime.prepare
            )
        } catch {
            let diagnostic = ErrorDiagnosticSnapshot(error)
            logger.error(
                "本地资料库不可用（\(diagnostic.typeName, privacy: .public)；\(diagnostic.summary, privacy: .private)）。"
            )
            let repository = UnavailableLibraryRepository(diagnostic: diagnostic)
            let loadProfiles: ForegroundRefreshDriver.LoadProfiles = {
                throw diagnostic
            }
            let refresh: ForegroundRefreshDriver.Refresh = { _, resources, _ in
                libraryFailureOutcomes(resources: resources, diagnostic: diagnostic)
            }
            return Self(
                libraryStartup: LibraryStartup {
                    throw diagnostic
                },
                foregroundRefreshDriver: ForegroundRefreshDriver(
                    loadProfiles: loadProfiles,
                    refresh: refresh,
                    reportStatus: { _ in }
                ),
                backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                    loadProfiles: loadProfiles,
                    refresh: refresh,
                    reportStatus: { _ in }
                ),
                repository: repository,
                refresh: refresh,
                isLibraryAvailable: false,
                libraryUnavailableDiagnostic: diagnostic
            )
        }
    }

    static func production() -> Self {
        live()
    }

    #if DEBUG
    static func acceptance() -> Self {
        do {
            let container = try VPlayerModelContainer.make(inMemory: true)
            let repository = SwiftDataLibraryStore(modelContainer: container)
            let libraryChanges = LibraryChangeSignal()
            let coordinator = RefreshCoordinator(
                repository: repository,
                downloader: URLSessionBoundedDownloader(),
                onPersistedOutcome: { [weak libraryChanges] profileID, outcome in
                    await MainActor.run {
                        libraryChanges?.notify(
                            profileID: profileID,
                            resource: outcome.resource,
                            includesSnapshotData: outcome.succeeded
                        )
                    }
                },
                onRefreshStarted: { [weak libraryChanges] profileID, resource in
                    await MainActor.run {
                        libraryChanges?.notifyRefreshStarted(
                            profileID: profileID,
                            resource: resource
                        )
                    }
                }
            )
            let refresh: ForegroundRefreshDriver.Refresh = { profileID, resources, trigger in
                await coordinator.refresh(
                    profileID: profileID,
                    resources: resources,
                    trigger: trigger
                )
            }
            return make(
                repository: repository,
                refresh: refresh,
                libraryChanges: libraryChanges,
                libraryStartup: LibraryStartup {
                    try await repository.purgeUnreferencedSnapshots()
                },
                exposesAcceptanceMetrics: true,
                exposesAcceptanceState: true
            )
        } catch {
            // Acceptance runs must never silently fall back to the on-disk
            // production store; fail loudly instead so the harness surfaces it.
            fatalError("验收依赖需要内存资料库；容器创建失败：\(ErrorDiagnosticSnapshot(error).summary)")
        }
    }

    private static func uiTestMediaInformationProvider(
        for playbackFixture: String?
    ) -> PlaybackMediaInformationProvider? {
        guard playbackFixture == "media-information" else { return nil }
        return {
            AsyncStream { continuation in
                continuation.yield(.some(PlaybackMediaInformation(
                    width: 1_920,
                    height: 1_080,
                    scanMode: .interlaced,
                    sourceFrameRate: MediaRational(num: 25, den: 1),
                    outputFrameRate: 50,
                    isSmoothMotionEnhanced: true
                )))
                continuation.finish()
            }
        }
    }

    static func uiTesting(playbackFixture: String? = nil) -> Self {
        do {
            let container = try VPlayerModelContainer.make(inMemory: true)
            let repository = SwiftDataLibraryStore(modelContainer: container)
            let seeder = SeededLibrarySeeder(repository: repository)
            let libraryChanges = LibraryChangeSignal()
            let refresh = fixtureRefresh(
                repository: repository,
                libraryChanges: libraryChanges
            )
            let loadProfiles: ForegroundRefreshDriver.LoadProfiles = {
                try await repository.profiles()
            }
            return Self(
                libraryStartup: LibraryStartup {
                    try await repository.purgeUnreferencedSnapshots()
                },
                foregroundRefreshDriver: ForegroundRefreshDriver(
                    loadProfiles: loadProfiles,
                    refresh: refresh,
                    reportStatus: { _ in }
                ),
                backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                    scheduler: InertBackgroundRefreshScheduler(),
                    loadProfiles: loadProfiles,
                    refresh: refresh,
                    reportStatus: { _ in }
                ),
                repository: repository,
                refresh: refresh,
                prepare: {
                    try await seeder.seed()
                },
                playbackEngine: UITestPlaybackEngine(fixture: playbackFixture),
                playbackPresentationProvider: {
                    AsyncStream { continuation in continuation.finish() }
                },
                playbackMediaInformationProvider: uiTestMediaInformationProvider(
                    for: playbackFixture
                ),
                exposesAcceptanceState: true,
                libraryChanges: libraryChanges
            )
        } catch {
            let diagnostic = ErrorDiagnosticSnapshot(error)
            let repository = UnavailableLibraryRepository(diagnostic: diagnostic)
            let refresh: Refresh = { _, resources, _ in
                libraryFailureOutcomes(resources: resources, diagnostic: diagnostic)
            }
            return Self(
                libraryStartup: LibraryStartup {},
                foregroundRefreshDriver: ForegroundRefreshDriver(
                    loadProfiles: { [] },
                    refresh: refresh,
                    reportStatus: { _ in }
                ),
                backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                    scheduler: InertBackgroundRefreshScheduler(),
                    loadProfiles: { [] },
                    refresh: refresh,
                    reportStatus: { _ in }
                ),
                repository: repository,
                refresh: refresh,
                playbackEngine: UITestPlaybackEngine(fixture: playbackFixture),
                playbackPresentationProvider: {
                    AsyncStream { continuation in continuation.finish() }
                },
                playbackMediaInformationProvider: uiTestMediaInformationProvider(
                    for: playbackFixture
                ),
                exposesAcceptanceState: true,
                isLibraryAvailable: false,
                libraryUnavailableDiagnostic: diagnostic
            )
        }
    }
    #endif

    @discardableResult
    func start() async -> LibraryStartupOutcome {
        await libraryStartup.start()
    }

    @discardableResult
    func openInitialLibrary(using model: AppModel) async -> Bool {
        do {
            try await prepare()
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled else { return false }
            let diagnostic = ErrorDiagnosticSnapshot(error)
            logger.error(
                "首次资料库准备失败（\(diagnostic.typeName, privacy: .public)；\(diagnostic.summary, privacy: .private)）。"
            )
            model.alertMessage = "准备本地资料库失败：\(diagnostic.summary)"
            return false
        }
        guard !Task.isCancelled else { return false }

        _ = await model.reload()
        let didApplyLibrarySnapshot = await model.waitForLibraryReloadsToSettle()
        guard !Task.isCancelled, didApplyLibrarySnapshot else { return false }

        foregroundRefreshDriver.initialLibraryLoadDidComplete()
        // Orphan cleanup is maintenance, not a prerequisite for rendering a
        // cached library. Start it only after the first stable snapshot is
        // visible and foreground refresh can recover network-backed data.
        launch()
        return true
    }

    func launch() {
        Task(priority: .utility) {
            _ = await start()
        }
    }

    private static func make(
        repository: any LibraryRepository & RefreshSnapshotCommitting
            & ConditionalRefreshStatusWriting,
        refresh: @escaping Refresh,
        libraryChanges: LibraryChangeSignal,
        libraryStartup: LibraryStartup,
        prepare: @escaping Prepare = {},
        exposesAcceptanceMetrics: Bool = false,
        exposesAcceptanceState: Bool = false
    ) -> Self {
        let loadProfiles: ForegroundRefreshDriver.LoadProfiles = {
            try await repository.profiles()
        }
        return Self(
            libraryStartup: libraryStartup,
            foregroundRefreshDriver: ForegroundRefreshDriver(
                loadProfiles: loadProfiles,
                refresh: refresh,
                reportStatus: { _ in }
            ),
            backgroundRefreshRegistrar: BackgroundRefreshRegistrar(
                loadProfiles: loadProfiles,
                refresh: refresh,
                reportStatus: { _ in }
            ),
            repository: repository,
            refresh: refresh,
            prepare: prepare,
            exposesAcceptanceMetrics: exposesAcceptanceMetrics,
            exposesAcceptanceState: exposesAcceptanceState,
            libraryChanges: libraryChanges
        )
    }

    private static func fixtureRefresh(
        repository: any LibraryRepository,
        libraryChanges: LibraryChangeSignal
    ) -> Refresh {
        { profileID, resources, _ in
            let timestamp = Date()
            var outcomes: [RefreshOutcome] = []
            for resource in resources.sorted(by: { $0.rawValue < $1.rawValue }) {
                let attemptID = UUID()
                let outcome: RefreshOutcome
                do {
                    try await repository.recordAttempt(
                        profileID: profileID,
                        resource: resource,
                        at: timestamp,
                        attemptID: attemptID
                    )
                    try await repository.recordSuccess(
                        profileID: profileID,
                        resource: resource,
                        at: timestamp,
                        attemptID: attemptID
                    )
                    outcome = RefreshOutcome(
                        resource: resource,
                        succeeded: true,
                        message: nil,
                        attemptID: attemptID
                    )
                } catch {
                    let message = "测试刷新失败：\(ErrorDiagnosticSnapshot(error).summary)"
                    try? await repository.recordFailure(
                        profileID: profileID,
                        resource: resource,
                        summary: message,
                        at: timestamp,
                        attemptID: attemptID
                    )
                    outcome = RefreshOutcome(
                        resource: resource,
                        succeeded: false,
                        message: message,
                        attemptID: attemptID
                    )
                }
                outcomes.append(outcome)
                await MainActor.run {
                    libraryChanges.notify(
                        profileID: profileID,
                        resource: resource,
                        includesSnapshotData: outcome.succeeded
                    )
                }
            }
            return outcomes
        }
    }
}

typealias VPlayerDependencies = AppDependencies

private let logger = Logger(subsystem: "com.vforce.vplayer", category: "AppDependencies")

private enum ProductionDependencyError: Error {
    case libraryUnavailable
}

private func libraryFailureOutcomes(
    resources: Set<RefreshResource>,
    diagnostic: ErrorDiagnosticSnapshot
) -> [RefreshOutcome] {
    let message = "资料库依赖不可用：\(diagnostic.summary)"
    return resources.map { RefreshOutcome(resource: $0, succeeded: false, message: message) }
}

#if DEBUG
@MainActor
private final class InertBackgroundRefreshScheduler: BackgroundRefreshScheduling {
    func register(
        identifier: String,
        handler: @escaping @MainActor @Sendable (any BackgroundRefreshTask) -> Void
    ) -> Bool {
        _ = identifier
        _ = handler
        return true
    }

    func cancel(identifier: String) {
        _ = identifier
    }

    func submit(identifier: String, earliestBeginDate: Date) async throws {
        _ = identifier
        _ = earliestBeginDate
    }
}

private actor SeededLibrarySeeder {
    private let repository: any LibraryRepository
    private var didSeed = false

    init(repository: any LibraryRepository) {
        self.repository = repository
    }

    func seed() async throws {
        guard !didSeed else { return }
        didSeed = true
        let now = Date()
        if ProcessInfo.processInfo.arguments.contains("-ui-card-focus-diagnostics") {
            try await seedFocusDiagnostics(now: now)
            return
        }

        do {
            // Channel identity hashes the stream URL, so every fixture channel
            // needs its own or the playlist install rejects the duplicate.
            guard let relayStreamURL = URL(
                string: "https://relay.fixture.invalid/rtp/239.1.1.1:5000"
            ), let multicastStreamURL = URL(string: "udp://239.1.1.1:5000"),
                let secondGroupStreamURL = URL(
                    string: "https://relay.fixture.invalid/rtp/239.1.1.2:5000"
                ), let ungroupedStreamURL = URL(
                    string: "https://relay.fixture.invalid/rtp/239.1.1.3:5000"
                ) else {
                return
            }
            let profile = try await repository.createProfile(
                SourceProfileInput(
                    name: "测试播放列表",
                    m3uURLString: "https://fixture.invalid/playlist.m3u",
                    epgURLString: "https://fixture.invalid/epg.xml",
                    m3uRefreshInterval: .manual,
                    epgRefreshInterval: .manual
                ).validated(),
                now: now
            )
            try await repository.installPlaylist(
                profileID: profile.id,
                channels: [
                    Channel(
                        sourceProfileID: profile.id,
                        displayName: "测试频道",
                        streamURL: relayStreamURL,
                        tvgID: "fixture-channel",
                        tvgName: "测频道",
                        logoURL: nil,
                        groupTitle: "测试分组",
                        attributes: ["ui-test-id": "channel.http"],
                        order: 0
                    ),
                    Channel(
                        sourceProfileID: profile.id,
                        displayName: "组播频道",
                        streamURL: multicastStreamURL,
                        tvgID: nil,
                        tvgName: nil,
                        logoURL: nil,
                        groupTitle: "测试分组",
                        attributes: ["ui-test-id": "channel.udp"],
                        order: 1
                    ),
                    // A second group makes the group rail real, and a blank
                    // group-title covers the playlists that leave it out.
                    Channel(
                        sourceProfileID: profile.id,
                        displayName: "另一组频道",
                        streamURL: secondGroupStreamURL,
                        tvgID: nil,
                        tvgName: nil,
                        logoURL: nil,
                        groupTitle: "第二分组",
                        attributes: ["ui-test-id": "channel.grouped"],
                        order: 2
                    ),
                    Channel(
                        sourceProfileID: profile.id,
                        displayName: "无分组频道",
                        streamURL: ungroupedStreamURL,
                        tvgID: nil,
                        tvgName: nil,
                        logoURL: nil,
                        groupTitle: "   ",
                        attributes: ["ui-test-id": "channel.ungrouped"],
                        order: 3
                    ),
                ],
                fetchedAt: now
            )
            let temporaryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("vplayer-ui-fixture-\(UUID().uuidString).xml")
            try Self.epgData(now: now).write(to: temporaryURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            _ = try await repository.installEPG(
                profileID: profile.id,
                fileURL: temporaryURL,
                fetchedAt: now
            )
        } catch {
            throw ErrorDiagnosticSnapshot(error)
        }
    }

    /// Entirely synthetic, offline long-list fixture. Stable URLs and explicit
    /// UI identifiers let the probe distinguish revisiting a card from new data.
    /// Equal content keeps layout height/width independent of channel metadata.
    private func seedFocusDiagnostics(now: Date) async throws {
        let profile = try await repository.createProfile(
            SourceProfileInput(
                name: "焦点滚动诊断",
                m3uURLString: "https://focus-probe.invalid/playlist.m3u",
                epgURLString: "https://focus-probe.invalid/epg.xml",
                m3uRefreshInterval: .manual,
                epgRefreshInterval: .manual
            ).validated(),
            now: now
        )
        let channels = (0..<80).map { index in
            let identifier = String(format: "%03d", index)
            return Channel(
                sourceProfileID: profile.id,
                displayName: "合成频道",
                streamURL: URL(string: "https://focus-probe.invalid/channel/\(identifier)")!,
                tvgID: nil,
                tvgName: nil,
                logoURL: nil,
                groupTitle: "诊断分组 \(index / 20 + 1)",
                attributes: [
                    "ui-test-id": "channel.focus-probe.\(identifier)",
                    "ui-card-focus-probe": "true"
                ],
                order: index
            )
        }
        try await repository.installPlaylist(
            profileID: profile.id, channels: channels, fetchedAt: now
        )
    }

    private static func epgData(now: Date) -> Data {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss Z"
        let currentStart = formatter.string(from: now.addingTimeInterval(-900))
        let currentStop = formatter.string(from: now.addingTimeInterval(900))
        let nextStop = formatter.string(from: now.addingTimeInterval(2_700))
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <tv>
          <channel id="fixture-channel"><display-name>测试频道</display-name></channel>
          <programme channel="fixture-channel" start="\(currentStart)" stop="\(currentStop)">
            <title>正在播出</title>
            <sub-title>合成节目副标题</sub-title>
            <desc>这是一段用于验证节目详情展开与收起的合成简介。</desc>
          </programme>
          <programme channel="fixture-channel" start="\(currentStop)" stop="\(nextStop)">
            <title>接下来</title>
          </programme>
        </tv>
        """.utf8)
    }
}
#endif

private actor UnavailableLibraryRepository: LibraryRepository,
    ConditionalRefreshStatusWriting {
    private let diagnostic: ErrorDiagnosticSnapshot

    init(diagnostic: ErrorDiagnosticSnapshot = .init(ProductionDependencyError.libraryUnavailable)) {
        self.diagnostic = diagnostic
    }

    func profiles() throws -> [SourceProfile] { throw diagnostic }
    func activeProfile() throws -> SourceProfile? { throw diagnostic }
    func createProfile(_ input: ValidatedSourceProfileInput, now: Date) throws -> SourceProfile {
        _ = input
        _ = now
        throw diagnostic
    }
    func updateProfile(id: UUID, input: ValidatedSourceProfileInput, now: Date) throws {
        _ = id
        _ = input
        _ = now
        throw diagnostic
    }
    func deleteProfile(id: UUID) throws { _ = id; throw diagnostic }
    func setActiveProfile(id: UUID) throws { _ = id; throw diagnostic }
    func channels(profileID: UUID) throws -> [Channel] {
        _ = profileID
        throw diagnostic
    }
    func epgChannels(profileID: UUID) throws -> [EPGChannel] {
        _ = profileID
        throw diagnostic
    }
    func epgProgrammeCount(profileID: UUID) async throws -> Int {
        _ = profileID
        throw diagnostic
    }
    func epgCoverageEnd(profileID: UUID) async throws -> Date? {
        _ = profileID
        throw diagnostic
    }
    func programmes(
        profileID: UUID,
        xmltvChannelID: String,
        overlapping: Range<Date>
    ) throws -> [Programme] {
        _ = profileID
        _ = xmltvChannelID
        _ = overlapping
        throw diagnostic
    }
    func manualMapping(profileID: UUID, channelID: String) throws -> ManualEPGMapping? {
        _ = profileID
        _ = channelID
        throw diagnostic
    }
    func manualMappings(profileID: UUID) throws -> [String: String] {
        _ = profileID
        throw diagnostic
    }
    func programmes(
        profileID: UUID,
        xmltvChannelIDs: Set<String>,
        overlapping: Range<Date>
    ) throws -> [String: [Programme]] {
        _ = profileID
        _ = xmltvChannelIDs
        _ = overlapping
        throw diagnostic
    }
    func setManualMapping(profileID: UUID, channelID: String, xmltvChannelID: String?) throws {
        _ = profileID
        _ = channelID
        _ = xmltvChannelID
        throw diagnostic
    }
    func setManualMappingIfCurrentChannel(
        profileID: UUID,
        channelID: String,
        xmltvChannelID: String?
    ) throws -> Bool {
        _ = profileID
        _ = channelID
        _ = xmltvChannelID
        throw diagnostic
    }
    func installPlaylist(profileID: UUID, channels: [Channel], fetchedAt: Date) throws {
        _ = profileID
        _ = channels
        _ = fetchedAt
        throw diagnostic
    }
    func installEPG(profileID: UUID, fileURL: URL, fetchedAt: Date) throws -> XMLTVParseSummary {
        _ = profileID
        _ = fileURL
        _ = fetchedAt
        throw diagnostic
    }
    func recordAttempt(
        profileID: UUID,
        resource: RefreshResource,
        at: Date,
        attemptID: UUID?
    ) throws {
        _ = profileID
        _ = resource
        _ = at
        _ = attemptID
        throw diagnostic
    }
    func beginRefresh(
        profileID: UUID,
        resource: RefreshResource,
        context: RefreshSourceContext,
        at: Date
    ) throws -> Bool {
        _ = profileID
        _ = resource
        _ = context
        _ = at
        throw diagnostic
    }
    func recordSuccess(
        profileID: UUID,
        resource: RefreshResource,
        at: Date,
        attemptID: UUID?
    ) throws {
        _ = profileID
        _ = resource
        _ = at
        _ = attemptID
        throw diagnostic
    }
    func recordFailure(
        profileID: UUID,
        resource: RefreshResource,
        summary: String,
        at: Date,
        attemptID: UUID?
    ) throws {
        _ = profileID
        _ = resource
        _ = summary
        _ = at
        _ = attemptID
        throw diagnostic
    }
    func recordRefreshFailure(
        profileID: UUID,
        resource: RefreshResource,
        context: RefreshSourceContext,
        summary: String,
        at: Date
    ) throws -> Bool {
        _ = profileID
        _ = resource
        _ = context
        _ = summary
        _ = at
        throw diagnostic
    }
    func purgeUnreferencedSnapshots() throws { throw diagnostic }
}
