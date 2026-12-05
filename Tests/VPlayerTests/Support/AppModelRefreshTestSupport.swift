// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore
@testable import VPlayerPlayback

struct LoadedActiveBoundFixture {
    let repository: RepositorySpy
    let model: AppModel
    let activeProfile: SourceProfile
    let channels: [Channel]
    let epgChannels: [EPGChannel]
    let programmes: [Programme]
    let programmesByChannelID: [String: [Programme]]
    let automaticChannel: Channel
    let manualChannel: Channel
    let playbackRequest: PlaybackRequest
}

@MainActor
protocol AppModelTestHelpers: AnyObject {}

@MainActor
extension AppModelTestHelpers {
    func eventually(
        _ condition: @escaping @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Condition did not become true", file: file, line: line)
    }

    func boundedEventually(
        _ condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        for _ in 0..<1_000 {
            if await condition() { return true }
            await Task.yield()
        }
        return false
    }

    func makeLoadedActiveBoundFixture(
        additionalProfiles: [SourceProfile],
        additionalChannels: [UUID: [Channel]] = [:],
        mutationLaneEvent: (@MainActor @Sendable (AppModel.ActiveMutationLaneEvent) -> Void)? = nil,
        beforeLibraryPresentationApply: @escaping @Sendable () async -> Void = {},
        now: Date
    ) async throws -> LoadedActiveBoundFixture {
        let active = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Active",
            now: now
        )
        let automaticChannel = makeChannel(
            profileID: active.id,
            url: "https://example.test/automatic",
            tvgID: "automatic",
            order: 0
        )
        let manualChannel = makeChannel(
            profileID: active.id,
            url: "https://example.test/manual",
            tvgID: "unmatched",
            order: 1
        )
        let epgChannels = [
            EPGChannel(id: "automatic", displayNames: ["Automatic"], iconURL: nil),
            EPGChannel(id: "manual", displayNames: ["Manual"], iconURL: nil),
        ]
        let programmes = [
            Programme(
                id: "manual-current",
                xmltvChannelID: "manual",
                start: now.addingTimeInterval(-600),
                stop: now.addingTimeInterval(600),
                title: "Manual Current",
                subtitle: nil,
                summary: nil,
                categories: []
            ),
            Programme(
                id: "manual-next",
                xmltvChannelID: "manual",
                start: now.addingTimeInterval(600),
                stop: now.addingTimeInterval(1_200),
                title: "Manual Next",
                subtitle: nil,
                summary: nil,
                categories: []
            ),
        ]
        var channels = additionalChannels
        channels[active.id] = [automaticChannel, manualChannel]
        let repository = RepositorySpy(
            profiles: [active] + additionalProfiles,
            activeProfileID: active.id,
            channels: channels,
            epgChannels: [active.id: epgChannels],
            programmes: [active.id: programmes],
            manualMappings: [active.id: [manualChannel.id: "manual"]]
        )
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: mutationLaneEvent,
            beforeLibraryPresentationApply: beforeLibraryPresentationApply,
            now: { now }
        )

        let loaded = await model.reload()
        XCTAssertTrue(loaded)
        let programmesByChannelID = [
            automaticChannel.id: [],
            manualChannel.id: programmes,
        ]
        XCTAssertEqual(model.programmesByChannelID, programmesByChannelID)
        model.select(channel: manualChannel)
        let playbackRequest = try XCTUnwrap(model.presentedPlaybackRequest)

        return LoadedActiveBoundFixture(
            repository: repository,
            model: model,
            activeProfile: active,
            channels: [automaticChannel, manualChannel],
            epgChannels: epgChannels,
            programmes: programmes,
            programmesByChannelID: programmesByChannelID,
            automaticChannel: automaticChannel,
            manualChannel: manualChannel,
            playbackRequest: playbackRequest
        )
    }

    func assertCompleteActiveBoundState(
        _ fixture: LoadedActiveBoundFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(fixture.model.activeProfile, fixture.activeProfile, file: file, line: line)
        XCTAssertEqual(fixture.model.channels, fixture.channels, file: file, line: line)
        XCTAssertEqual(fixture.model.epgChannels, fixture.epgChannels, file: file, line: line)
        XCTAssertEqual(
            fixture.model.programmesByChannelID,
            fixture.programmesByChannelID,
            file: file,
            line: line
        )
        XCTAssertEqual(
            fixture.model.matchedEPGChannelID(for: fixture.automaticChannel),
            "automatic",
            file: file,
            line: line
        )
        XCTAssertNil(
            fixture.model.manualEPGChannelID(for: fixture.automaticChannel),
            file: file,
            line: line
        )
        XCTAssertEqual(
            fixture.model.matchedEPGChannelID(for: fixture.manualChannel),
            "manual",
            file: file,
            line: line
        )
        XCTAssertEqual(
            fixture.model.manualEPGChannelID(for: fixture.manualChannel),
            "manual",
            file: file,
            line: line
        )
        XCTAssertEqual(
            fixture.model.presentedPlaybackRequest,
            fixture.playbackRequest,
            file: file,
            line: line
        )
        XCTAssertFalse(fixture.model.isLoading, file: file, line: line)
    }

    func makeProfile(id: String, name: String, now: Date) -> SourceProfile {
        SourceProfile(
            id: UUID(uuidString: id)!,
            name: name,
            m3uURL: URL(string: "https://example.test/playlist.m3u")!,
            epgURL: URL(string: "https://example.test/epg.xml")!,
            m3uRefreshInterval: .manual,
            epgRefreshInterval: .manual,
            m3uStatus: ResourceRefreshStatus(),
            epgStatus: ResourceRefreshStatus(),
            createdAt: now,
            updatedAt: now
        )
    }

    func makeChannel(
        profileID: UUID,
        url: String,
        tvgID: String?,
        order: Int
    ) -> Channel {
        Channel(
            sourceProfileID: profileID,
            displayName: "Channel \(order)",
            streamURL: URL(string: url)!,
            tvgID: tvgID,
            tvgName: nil,
            logoURL: nil,
            groupTitle: "Group",
            attributes: [:],
            order: order
        )
    }
}

actor RefreshCallProbe {
    struct Call: Sendable {
        let profileID: UUID
        let resources: Set<RefreshResource>
        let trigger: RefreshTrigger
    }

    private(set) var calls: [Call] = []
    private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func record(profileID: UUID, resources: Set<RefreshResource>, trigger: RefreshTrigger) {
        calls.append(Call(profileID: profileID, resources: resources, trigger: trigger))
        let satisfied = waiters.filter { $0.count <= calls.count }
        waiters.removeAll { $0.count <= calls.count }
        for waiter in satisfied {
            waiter.continuation.resume()
        }
    }

    /// Join point for refreshes the model starts on its own, which no caller
    /// awaits.
    func waitForCalls(count: Int) async {
        guard calls.count < count else { return }
        await withCheckedContinuation { continuation in
            waiters.append((count: count, continuation: continuation))
        }
    }
}

actor AppModelRefreshBarrier {
    struct Call: Sendable {
        let profileID: UUID
        let resources: Set<RefreshResource>
        let trigger: RefreshTrigger
    }

    private(set) var calls: [Call] = []
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func block(
        profileID: UUID,
        resources: Set<RefreshResource>,
        trigger: RefreshTrigger
    ) async {
        calls.append(Call(profileID: profileID, resources: resources, trigger: trigger))
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func releaseAll() {
        isReleased = true
        for continuation in continuations {
            continuation.resume()
        }
        continuations = []
    }
}

actor AppModelAsyncGate {
    private var isArmed = false
    private var isSuspended = false
    private var suspensionWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func arm() {
        isArmed = true
    }

    func suspendIfArmed() async {
        guard isArmed else { return }
        isArmed = false
        isSuspended = true
        for waiter in suspensionWaiters {
            waiter.resume()
        }
        suspensionWaiters = []
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilSuspended() async {
        guard !isSuspended else { return }
        await withCheckedContinuation { continuation in
            suspensionWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
        isSuspended = false
    }

    func snapshotIsSuspended() -> Bool {
        isSuspended
    }

    func cancel() {
        isArmed = false
        releaseContinuation?.resume()
        releaseContinuation = nil
        isSuspended = false
    }
}

@MainActor
final class MutationGrantCanceller {
    let target: AppModel.ActiveMutationLaneEvent.Operation
    var task: Task<Bool, Never>?

    init(target: AppModel.ActiveMutationLaneEvent.Operation) {
        self.target = target
    }

    func observe(_ event: AppModel.ActiveMutationLaneEvent) {
        guard event == .acquired(target) else { return }
        task?.cancel()
    }
}

final class AppModelTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Date

    init(_ value: Date) {
        storedValue = value
    }

    var value: Date {
        get { lock.withLock { storedValue } }
        set { lock.withLock { storedValue = newValue } }
    }
}

actor AppModelManualRefreshGate {
    private var invocationCount = 0
    private var secondAttemptStarted = false
    private var secondAttemptWaiters: [CheckedContinuation<Void, Never>] = []
    private var secondAttemptRelease: CheckedContinuation<Void, Never>?

    func outcomes(
        repository: RepositorySpy,
        profileID: UUID,
        resources: Set<RefreshResource>,
        now: Date
    ) async -> [RefreshOutcome] {
        invocationCount += 1
        for resource in resources {
            try? await repository.recordAttempt(
                profileID: profileID,
                resource: resource,
                at: now
            )
        }
        guard invocationCount > 1 else {
            return resources.map {
                RefreshOutcome(resource: $0, succeeded: false, message: "first failure")
            }
        }

        secondAttemptStarted = true
        for waiter in secondAttemptWaiters {
            waiter.resume()
        }
        secondAttemptWaiters = []
        await withCheckedContinuation { continuation in
            secondAttemptRelease = continuation
        }
        for resource in resources {
            try? await repository.recordSuccess(
                profileID: profileID,
                resource: resource,
                at: now
            )
        }
        return resources.map {
            RefreshOutcome(resource: $0, succeeded: true, message: nil)
        }
    }

    func waitUntilSecondAttemptStarts() async {
        guard !secondAttemptStarted else { return }
        await withCheckedContinuation { continuation in
            secondAttemptWaiters.append(continuation)
        }
    }

    func releaseSecondAttempt() {
        secondAttemptRelease?.resume()
        secondAttemptRelease = nil
    }
}

actor AppModelConcurrentRefreshGate {
    enum Result: Sendable {
        case success
        case failure(String)
        case cancellation
        case empty
        case wrongResource
    }

    private struct Key: Hashable, Sendable {
        let resource: RefreshResource
        let ordinal: Int
    }

    private var invocationCounts: [RefreshResource: Int] = [:]
    private var started: Set<Key> = []
    private var startWaiters: [Key: [CheckedContinuation<Void, Never>]] = [:]
    private var resultWaiters: [Key: CheckedContinuation<Result, Never>] = [:]
    private var pendingResults: [Key: Result] = [:]

    func outcomes(
        repository: RepositorySpy,
        profileID: UUID,
        resources: Set<RefreshResource>,
        now: Date,
        recordsAttempt: Bool = true
    ) async -> [RefreshOutcome] {
        guard let resource = resources.first else { return [] }
        let ordinal = invocationCounts[resource, default: 0] + 1
        invocationCounts[resource] = ordinal
        let key = Key(resource: resource, ordinal: ordinal)
        let attemptAt = now.addingTimeInterval(TimeInterval(ordinal))
        if recordsAttempt {
            try? await repository.recordAttempt(
                profileID: profileID,
                resource: resource,
                at: attemptAt
            )
        }

        started.insert(key)
        for waiter in startWaiters.removeValue(forKey: key) ?? [] {
            waiter.resume()
        }
        let result = await withCheckedContinuation { continuation in
            if let pendingResult = pendingResults.removeValue(forKey: key) {
                continuation.resume(returning: pendingResult)
            } else {
                resultWaiters[key] = continuation
            }
        }

        switch result {
        case .success:
            try? await repository.recordSuccess(
                profileID: profileID,
                resource: resource,
                at: attemptAt
            )
            return [RefreshOutcome(resource: resource, succeeded: true, message: nil)]
        case let .failure(message):
            return [RefreshOutcome(resource: resource, succeeded: false, message: message)]
        case .cancellation:
            return [RefreshOutcome(resource: resource, succeeded: false, message: "刷新已取消。")]
        case .empty:
            return []
        case .wrongResource:
            let wrongResource: RefreshResource = resource == .playlist ? .epg : .playlist
            return [RefreshOutcome(resource: wrongResource, succeeded: true, message: nil)]
        }
    }

    func waitUntilStarted(resource: RefreshResource, ordinal: Int) async {
        let key = Key(resource: resource, ordinal: ordinal)
        guard !started.contains(key) else { return }
        await withCheckedContinuation { continuation in
            startWaiters[key, default: []].append(continuation)
        }
    }

    func release(resource: RefreshResource, ordinal: Int, result: Result) {
        let key = Key(resource: resource, ordinal: ordinal)
        if let waiter = resultWaiters.removeValue(forKey: key) {
            waiter.resume(returning: result)
        } else {
            pendingResults[key] = result
        }
    }
}

actor AppModelPersistedOutcomeGate {
    private var isSuspended = false
    private var suspensionWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func suspend() async {
        isSuspended = true
        for waiter in suspensionWaiters {
            waiter.resume()
        }
        suspensionWaiters = []
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilSuspended() async {
        guard !isSuspended else { return }
        await withCheckedContinuation { continuation in
            suspensionWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

actor LibraryReloadSettleProbe {
    private(set) var isComplete = false

    func recordCompletion() {
        isComplete = true
    }
}

actor AppModelRefreshDownloader: RemoteResourceDownloading {
    private let payload: Data?
    private let error: URLError.Code?
    private let gatesCancellation: Bool
    private let gatesCompletion: Bool
    private var isStarted = false
    private var isCancellationBlocked = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationBlockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationRelease: CheckedContinuation<Void, Never>?
    private var completionRelease: CheckedContinuation<Void, Never>?

    init(
        payload: Data? = nil,
        error: URLError.Code? = nil,
        gatesCancellation: Bool = false,
        gatesCompletion: Bool = false
    ) {
        self.payload = payload
        self.error = error
        self.gatesCancellation = gatesCancellation
        self.gatesCompletion = gatesCompletion
    }

    func download(_ request: RemoteResourceRequest) async throws -> DownloadedResource {
        isStarted = true
        for waiter in startWaiters {
            waiter.resume()
        }
        startWaiters = []

        if gatesCompletion {
            await withCheckedContinuation { continuation in
                completionRelease = continuation
            }
        }

        if gatesCancellation {
            do {
                try await Task.sleep(for: .seconds(3_600))
            } catch is CancellationError {
                isCancellationBlocked = true
                for waiter in cancellationBlockedWaiters {
                    waiter.resume()
                }
                cancellationBlockedWaiters = []
                await withCheckedContinuation { continuation in
                    cancellationRelease = continuation
                }
                throw CancellationError()
            }
        }
        if let error {
            throw URLError(error)
        }
        guard let payload else {
            throw URLError(.resourceUnavailable)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppModelRefreshDownloader-\(UUID().uuidString)")
        try payload.write(to: url, options: .atomic)
        return DownloadedResource(
            temporaryFileURL: url, byteCount: Int64(payload.count), responseURL: request.url
        )
    }

    func waitUntilStarted() async {
        guard !isStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func waitUntilCancellationIsBlocked() async {
        guard !isCancellationBlocked else { return }
        await withCheckedContinuation { continuation in
            cancellationBlockedWaiters.append(continuation)
        }
    }

    func releaseCancellation() {
        cancellationRelease?.resume()
        cancellationRelease = nil
    }

    func releaseCompletion() {
        completionRelease?.resume()
        completionRelease = nil
    }
}
