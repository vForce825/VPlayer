// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import SwiftData
import XCTest
@testable import VPlayerCore

@MainActor
enum SwiftDataStoreTestHelpers {
    static func makeStore() throws -> (ModelContainer, SwiftDataLibraryStore) {
        let container = try VPlayerModelContainer.make(inMemory: true)
        return (container, SwiftDataLibraryStore(modelContainer: container))
    }

    static func makeMirroringStore(
        defaults: UserDefaults
    ) throws -> (ModelContainer, SwiftDataLibraryStore) {
        let container = try VPlayerModelContainer.make(inMemory: true)
        return (
            container,
            SwiftDataLibraryStore(
                modelContainer: container,
                profileMirror: SourceProfileMirror(defaults: defaults)
            )
        )
    }

    static func makeStore(
        container: ModelContainer,
        failingSave phase: LibraryStoreSavePhase
    ) -> SwiftDataLibraryStore {
        SwiftDataLibraryStore(modelContainer: container) { actualPhase in
            guard actualPhase == phase else { return }
            throw InjectedSaveError.expected
        }
    }

    static func snapshotPointers(
        _ container: ModelContainer,
        profileID: UUID
    ) throws -> (playlist: UUID?, epg: UUID?) {
        let id = profileID
        let record = try XCTUnwrap(try ModelContext(container).fetch(
            FetchDescriptor<SourceProfileRecord>(predicate: #Predicate { $0.id == id })
        ).first)
        return (record.playlistSnapshotID, record.epgSnapshotID)
    }

    static func snapshotInventory(_ container: ModelContainer) throws -> SnapshotInventory {
        let context = ModelContext(container)
        return SnapshotInventory(
            playlistHeaderIDs: try context.fetch(FetchDescriptor<PlaylistSnapshotRecord>())
                .map(\.id).sorted(by: uuidOrder),
            channels: try context.fetch(FetchDescriptor<ChannelRecord>())
                .map { SnapshotChildIdentity(snapshotID: $0.snapshotID, valueID: $0.stableID) }
                .sorted(),
            epgHeaderIDs: try context.fetch(FetchDescriptor<EPGSnapshotRecord>())
                .map(\.id).sorted(by: uuidOrder),
            epgChannels: try context.fetch(FetchDescriptor<EPGChannelRecord>())
                .map { SnapshotChildIdentity(snapshotID: $0.snapshotID, valueID: $0.xmltvID) }
                .sorted(),
            programmes: try context.fetch(FetchDescriptor<ProgrammeRecord>())
                .map { SnapshotChildIdentity(snapshotID: $0.snapshotID, valueID: $0.stableID) }
                .sorted()
        )
    }

    static func assertInventory(
        _ actual: SnapshotInventory,
        equals expected: SnapshotInventory,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.playlistHeaderIDs, expected.playlistHeaderIDs, file: file, line: line)
        XCTAssertEqual(actual.channels, expected.channels, file: file, line: line)
        XCTAssertEqual(actual.epgHeaderIDs, expected.epgHeaderIDs, file: file, line: line)
        XCTAssertEqual(actual.epgChannels, expected.epgChannels, file: file, line: line)
        XCTAssertEqual(actual.programmes, expected.programmes, file: file, line: line)
    }

    static func uuidOrder(_ lhs: UUID, _ rhs: UUID) -> Bool {
        lhs.uuidString < rhs.uuidString
    }

    static func input(name: String) throws -> ValidatedSourceProfileInput {
        try SourceProfileInput(
            name: name,
            m3uURLString: "https://playlist.example/\(name).m3u",
            epgURLString: "https://epg.example/\(name).xml",
            m3uRefreshInterval: .sixHours,
            epgRefreshInterval: .daily
        ).validated()
    }

    static func editedInput(
        _ profile: SourceProfile,
        name: String? = nil,
        m3uURL: URL? = nil,
        epgURL: URL? = nil,
        m3uRefreshInterval: RefreshInterval? = nil,
        epgRefreshInterval: RefreshInterval? = nil
    ) throws -> ValidatedSourceProfileInput {
        try SourceProfileInput(
            name: name ?? profile.name,
            m3uURLString: (m3uURL ?? profile.m3uURL).absoluteString,
            epgURLString: (epgURL ?? profile.epgURL).absoluteString,
            m3uRefreshInterval: m3uRefreshInterval ?? profile.m3uRefreshInterval,
            epgRefreshInterval: epgRefreshInterval ?? profile.epgRefreshInterval
        ).validated()
    }

    static func seededRetargetFixture() async throws -> (
        container: ModelContainer,
        store: SwiftDataLibraryStore,
        profile: SourceProfile,
        playlistChannel: Channel
    ) {
        let (container, store) = try makeStore()
        let profile = try await store.createProfile(input(name: "Home"), now: date(10))
        let playlistChannel = channel(
            profileID: profile.id,
            name: "Stored playlist",
            path: "stored"
        )
        try await store.installPlaylist(
            profileID: profile.id,
            channels: [playlistChannel],
            fetchedAt: date(20)
        )
        let epgURL = try temporaryXML(singleProgrammeXMLTV(
            channelID: "guide",
            title: "Stored programme"
        ))
        defer { try? FileManager.default.removeItem(at: epgURL) }
        _ = try await store.installEPG(
            profileID: profile.id,
            fileURL: epgURL,
            fetchedAt: date(21)
        )
        try await store.setManualMapping(
            profileID: profile.id,
            channelID: playlistChannel.id,
            xmltvChannelID: "manual-guide"
        )
        let playlistAttemptID = UUID()
        try await store.recordAttempt(
            profileID: profile.id,
            resource: .playlist,
            at: date(30),
            attemptID: playlistAttemptID
        )
        try await store.recordSuccess(
            profileID: profile.id,
            resource: .playlist,
            at: date(31),
            attemptID: playlistAttemptID
        )
        let epgAttemptID = UUID()
        try await store.recordAttempt(
            profileID: profile.id,
            resource: .epg,
            at: date(40),
            attemptID: epgAttemptID
        )
        try await store.recordSuccess(
            profileID: profile.id,
            resource: .epg,
            at: date(41),
            attemptID: epgAttemptID
        )
        return (container, store, profile, playlistChannel)
    }

    static func channel(profileID: UUID, name: String, path: String) -> Channel {
        Channel(
            sourceProfileID: profileID,
            displayName: name,
            streamURL: URL(string: "https://stream.example/\(path)")!,
            tvgID: "tvg-\(path)",
            tvgName: name,
            logoURL: URL(string: "https://images.example/\(path).png"),
            groupTitle: "Group",
            attributes: ["unknown": "preserved", "tvg-id": "tvg-\(path)"],
            order: 0
        )
    }

    static func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    static func fixtureURL(_ relativePath: String, bundleClass: AnyClass) -> URL {
        let parts = relativePath.split(separator: "/").map(String.init)
        return Bundle(for: bundleClass).url(
            forResource: parts.last!,
            withExtension: nil,
            subdirectory: parts.dropLast().joined(separator: "/")
        )!
    }

    static func temporaryXML(_ xml: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftDataStoreTests-\(UUID().uuidString).xml")
        try Data(xml.utf8).write(to: url)
        return url
    }

    static func batchedXMLTV(programmeCount: Int) -> String {
        let programmes = (0..<programmeCount).map { index in
            """
            <programme channel="replacement" start="20260718150000 Z" stop="20260718160000 Z">
              <title>Show \(index)</title>
            </programme>
            """
        }.joined()
        return """
        <tv>
          <channel id="replacement"><display-name>Replacement</display-name></channel>
          \(programmes)
        </tv>
        """
    }

    static func singleProgrammeXMLTV(channelID: String, title: String) -> String {
        """
        <tv>
          <channel id="\(channelID)"><display-name>\(channelID)</display-name></channel>
          <programme channel="\(channelID)" start="20260718150000 Z" stop="20260718160000 Z">
            <title>\(title)</title>
          </programme>
        </tv>
        """
    }
}

struct SnapshotInventory: Equatable {
    let playlistHeaderIDs: [UUID]
    let channels: [SnapshotChildIdentity]
    let epgHeaderIDs: [UUID]
    let epgChannels: [SnapshotChildIdentity]
    let programmes: [SnapshotChildIdentity]
}

struct SnapshotChildIdentity: Comparable {
    let snapshotID: UUID
    let valueID: String

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.snapshotID.uuidString, lhs.valueID) < (rhs.snapshotID.uuidString, rhs.valueID)
    }
}

final class SavePhaseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let failingPhase: LibraryStoreSavePhase
    private var phases: [LibraryStoreSavePhase] = []

    init(failingAt phase: LibraryStoreSavePhase) {
        failingPhase = phase
    }

    var recorded: [LibraryStoreSavePhase] {
        lock.withLock { phases }
    }

    func record(_ phase: LibraryStoreSavePhase) throws {
        try lock.withLock {
            phases.append(phase)
            if phase == failingPhase {
                throw InjectedSaveError.expected
            }
        }
    }
}

struct SaveOccurrenceFailure: Sendable {
    let phase: LibraryStoreSavePhase
    let occurrence: Int
    let error: InjectedSaveError
}

final class SaveOccurrenceFaultProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let failures: [SaveOccurrenceFailure]
    private var occurrences: [LibraryStoreSavePhase: Int] = [:]

    init(failures: [SaveOccurrenceFailure] = []) {
        self.failures = failures
    }

    func occurrence(of phase: LibraryStoreSavePhase) -> Int {
        lock.withLock { occurrences[phase, default: 0] }
    }

    func record(_ phase: LibraryStoreSavePhase) throws {
        let failure = lock.withLock { () -> SaveOccurrenceFailure? in
            occurrences[phase, default: 0] += 1
            let occurrence = occurrences[phase, default: 0]
            return failures.first {
                $0.phase == phase && $0.occurrence == occurrence
            }
        }
        if let failure {
            throw failure.error
        }
    }
}

final class CancellationOccurrenceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let failingOccurrence: Int
    private var occurrence = 0

    init(failingAt occurrence: Int) {
        failingOccurrence = occurrence
    }

    func check() throws {
        let shouldFail = lock.withLock {
            occurrence += 1
            return occurrence == failingOccurrence
        }
        if shouldFail {
            throw CancellationError()
        }
    }
}

final class EPGStagingCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let armingCheckpoint: EPGStagingCheckpoint
    private var armed = false
    private var checkpointOccurrences = 0
    private var checkpoints: [EPGStagingCheckpoint] = []
    private var threw = false

    init(armingAt checkpoint: EPGStagingCheckpoint) {
        armingCheckpoint = checkpoint
    }

    var reachedCount: Int {
        lock.withLock { checkpointOccurrences }
    }

    var didThrow: Bool {
        lock.withLock { threw }
    }

    var reachedCheckpoints: [EPGStagingCheckpoint] {
        lock.withLock { checkpoints }
    }

    func reach(_ checkpoint: EPGStagingCheckpoint) {
        lock.withLock {
            checkpoints.append(checkpoint)
            guard checkpoint == armingCheckpoint else { return }
            checkpointOccurrences += 1
            armed = true
        }
    }

    func check() throws {
        let shouldThrow = lock.withLock {
            guard armed else { return false }
            threw = true
            return true
        }
        if shouldThrow {
            throw CancellationError()
        }
    }
}

final class SaveContextObservationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var observations: [LibraryStoreSaveContextObservation] = []

    var recorded: [LibraryStoreSaveContextObservation] {
        lock.withLock { observations }
    }

    func record(_ observation: LibraryStoreSaveContextObservation) {
        lock.withLock { observations.append(observation) }
    }
}

final class EPGBatchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [EPGPersistenceBatch] = []

    var recorded: [EPGPersistenceBatch] {
        lock.withLock { batches }
    }

    func persist(_ batch: EPGPersistenceBatch) {
        lock.withLock { batches.append(batch) }
    }
}

enum InjectedSaveError: Error, Equatable, Sendable {
    case expected
    case staging
    case cleanup
}

final class EPGStagingGate: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var didPause = false
    private var pauseContinuation: CheckedContinuation<Bool, Never>?

    func pauseFirstOccurrence() {
        let state: (shouldPause: Bool, continuation: CheckedContinuation<Bool, Never>?) = lock.withLock {
            guard !didPause else { return (false, nil) }
            didPause = true
            let waiting = pauseContinuation
            pauseContinuation = nil
            return (true, waiting)
        }
        guard state.shouldPause else { return }
        state.continuation?.resume(returning: true)
        _ = releaseSemaphore.wait(timeout: .now() + .seconds(3))
    }

    func waitUntilPaused(timeoutSeconds: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            let alreadyPaused = lock.withLock { () -> Bool in
                if didPause { return true }
                pauseContinuation = continuation
                return false
            }
            if alreadyPaused {
                continuation.resume(returning: true)
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .seconds(timeoutSeconds)
            ) { [self] in
                let timedOut = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    let waiting = pauseContinuation
                    pauseContinuation = nil
                    return waiting
                }
                timedOut?.resume(returning: false)
            }
        }
    }

    func release() {
        releaseSemaphore.signal()
    }
}

final class RunLoopTickCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            count += 1
            var matched: [CheckedContinuation<Void, Never>] = []
            var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            for waiter in waiters {
                if count >= waiter.target {
                    matched.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
            return matched
        }
        for continuation in ready {
            continuation.resume()
        }
    }

    func waitUntilGreaterThan(_ baseline: Int) async {
        await withCheckedContinuation { continuation in
            let alreadySatisfied = lock.withLock { () -> Bool in
                if count > baseline { return true }
                waiters.append((baseline + 1, continuation))
                return false
            }
            if alreadySatisfied {
                continuation.resume()
            }
        }
    }
}

enum AsyncThrowAssertionError: Error {
    case didNotThrow
}

@MainActor
func XCTAssertThrowsErrorAsync(
    _ expression: @MainActor () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async -> any Error {
    do {
        try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
        return AsyncThrowAssertionError.didNotThrow
    } catch {
        return error
    }
}
