// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import Observation
import XCTest
#if !VPLAYER_MACOS_HEADLESS_TESTS
@testable import VPlayer
#endif
@testable import VPlayerCore
@testable import VPlayerPlayback

@MainActor
final class AppModelMutationLaneTests: XCTestCase, AppModelTestHelpers {
    func testGenericReloadWaitsForGatedActivationReconciliation() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "First",
            now: now
        )
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let secondChannel = makeChannel(
            profileID: second.id,
            url: "https://example.test/second",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id,
            channels: [second.id: [secondChannel]]
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextActivation()
        let activation = Task { await model.activate(profileID: second.id) }
        let acquiredActivationEvent = await laneEventIterator.next()
        XCTAssertEqual(
            acquiredActivationEvent,
            .acquired(.activate(second.id))
        )
        await repository.waitUntilActivationIsBlocked()

        let reload = Task { await model.reload() }
        let reloadWaitingEvent = await laneEventIterator.next()
        XCTAssertEqual(reloadWaitingEvent, .reloadWaiting)

        await repository.releaseActivation()
        let activationSucceeded = await activation.value
        let reloadApplied = await reload.value
        XCTAssertTrue(activationSucceeded)
        XCTAssertTrue(reloadApplied)

        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.activeProfileID, second.id)
        XCTAssertEqual(model.activeProfile, second)
        XCTAssertEqual(model.channels, [secondChannel])
    }

    func testGenericReloadWaitsForGatedActiveDeletionReconciliation() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "First",
            now: now
        )
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let secondChannel = makeChannel(
            profileID: second.id,
            url: "https://example.test/second",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id,
            channels: [second.id: [secondChannel]]
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextDeletion()
        let deletion = Task { await model.delete(profileID: first.id) }
        let acquiredDeletionEvent = await laneEventIterator.next()
        XCTAssertEqual(
            acquiredDeletionEvent,
            .acquired(.delete(first.id))
        )
        await repository.waitUntilDeletionIsBlocked()

        let reload = Task { await model.reload() }
        let reloadWaitingEvent = await laneEventIterator.next()
        XCTAssertEqual(reloadWaitingEvent, .reloadWaiting)

        await repository.releaseDeletion()
        let deletionSucceeded = await deletion.value
        let reloadApplied = await reload.value
        XCTAssertTrue(deletionSucceeded)
        XCTAssertTrue(reloadApplied)

        let snapshot = await repository.snapshot()
        XCTAssertFalse(snapshot.profiles.contains { $0.id == first.id })
        XCTAssertEqual(snapshot.activeProfileID, second.id)
        XCTAssertFalse(model.profiles.contains { $0.id == first.id })
        XCTAssertEqual(model.activeProfile, second)
        XCTAssertEqual(model.channels, [secondChannel])
    }

    func testSuccessfulActivationsPersistAndReconcileInInvocationOrder() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let third = makeProfile(id: "00000000-0000-0000-0000-000000000003", name: "Third", now: now)
        let thirdChannel = makeChannel(
            profileID: third.id,
            url: "https://example.test/third",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [first, second, third],
            activeProfileID: first.id,
            channels: [third.id: [thirdChannel]]
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextActivation()
        let firstActivation = Task { await model.activate(profileID: second.id) }
        let acquiredFirstActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredFirstActivation, .acquired(.activate(second.id)))
        await repository.waitUntilActivationIsBlocked()

        let secondActivation = Task { await model.activate(profileID: third.id) }
        let queuedSecondActivation = await laneEventIterator.next()
        XCTAssertEqual(queuedSecondActivation, .queued(.activate(third.id)))
        await repository.releaseActivation()

        let firstActivationSucceeded = await firstActivation.value
        let secondActivationSucceeded = await secondActivation.value
        XCTAssertTrue(firstActivationSucceeded)
        XCTAssertTrue(secondActivationSucceeded)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.operationEvents, [
            .activationStarted(second.id),
            .activationStarted(third.id),
        ])
        XCTAssertEqual(snapshot.activeProfileID, third.id)
        XCTAssertEqual(model.activeProfile, third)
        XCTAssertEqual(model.channels, [thirdChannel])
    }

    func testActivationThenDeletionPersistAndReconcileInInvocationOrder() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextActivation()
        let activation = Task { await model.activate(profileID: second.id) }
        let acquiredActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredActivation, .acquired(.activate(second.id)))
        await repository.waitUntilActivationIsBlocked()

        let deletion = Task { await model.delete(profileID: second.id) }
        let queuedDeletion = await laneEventIterator.next()
        XCTAssertEqual(queuedDeletion, .queued(.delete(second.id)))
        await repository.releaseActivation()

        let activationSucceeded = await activation.value
        let deletionSucceeded = await deletion.value
        XCTAssertTrue(activationSucceeded)
        XCTAssertTrue(deletionSucceeded)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.operationEvents, [
            .activationStarted(second.id),
            .deletionStarted(second.id),
        ])
        XCTAssertFalse(snapshot.profiles.contains { $0.id == second.id })
        XCTAssertEqual(snapshot.activeProfileID, first.id)
        XCTAssertFalse(model.profiles.contains { $0.id == second.id })
        XCTAssertEqual(model.activeProfile, first)
    }

    func testInactiveDeletionAlsoQueuesBehindActivation() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let inactive = makeProfile(id: "00000000-0000-0000-0000-000000000003", name: "Inactive", now: now)
        let secondChannel = makeChannel(
            profileID: second.id,
            url: "https://example.test/second",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [first, second, inactive],
            activeProfileID: first.id,
            channels: [second.id: [secondChannel]]
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextActivation()
        let activation = Task { await model.activate(profileID: second.id) }
        let acquiredActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredActivation, .acquired(.activate(second.id)))
        await repository.waitUntilActivationIsBlocked()

        let deletion = Task { await model.delete(profileID: inactive.id) }
        let queuedDeletion = await laneEventIterator.next()
        XCTAssertEqual(queuedDeletion, .queued(.delete(inactive.id)))
        await repository.releaseActivation()

        let activationSucceeded = await activation.value
        let deletionSucceeded = await deletion.value
        XCTAssertTrue(activationSucceeded)
        XCTAssertTrue(deletionSucceeded)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.operationEvents, [
            .activationStarted(second.id),
            .deletionStarted(inactive.id),
        ])
        XCTAssertFalse(snapshot.profiles.contains { $0.id == inactive.id })
        XCTAssertEqual(snapshot.activeProfileID, second.id)
        XCTAssertEqual(model.activeProfile, second)
        XCTAssertEqual(model.channels, [secondChannel])
    }

    func testCancellingQueuedActivationSkipsItsWriteAndGrantsFollowingMutation() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let third = makeProfile(id: "00000000-0000-0000-0000-000000000003", name: "Third", now: now)
        let repository = RepositorySpy(
            profiles: [first, second, third],
            activeProfileID: first.id
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextActivation()
        let firstActivation = Task { await model.activate(profileID: second.id) }
        let acquiredFirstActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredFirstActivation, .acquired(.activate(second.id)))
        await repository.waitUntilActivationIsBlocked()

        let cancelledActivation = Task { await model.activate(profileID: third.id) }
        let queuedCancelledActivation = await laneEventIterator.next()
        XCTAssertEqual(queuedCancelledActivation, .queued(.activate(third.id)))
        let finalActivation = Task { await model.activate(profileID: first.id) }
        let queuedFinalActivation = await laneEventIterator.next()
        XCTAssertEqual(queuedFinalActivation, .queued(.activate(first.id)))

        cancelledActivation.cancel()
        let cancelledEvent = await laneEventIterator.next()
        XCTAssertEqual(cancelledEvent, .cancelled(.activate(third.id)))
        let cancelledActivationSucceeded = await cancelledActivation.value
        XCTAssertFalse(cancelledActivationSucceeded)
        await repository.releaseActivation()

        let firstActivationSucceeded = await firstActivation.value
        let finalActivationSucceeded = await finalActivation.value
        XCTAssertTrue(firstActivationSucceeded)
        XCTAssertTrue(finalActivationSucceeded)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.operationEvents, [
            .activationStarted(second.id),
            .activationStarted(first.id),
        ])
        XCTAssertEqual(snapshot.activeProfileID, first.id)
        XCTAssertEqual(model.activeProfile, first)
    }

    func testActivationCancelledBeforeEnqueueNeverWrites() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        let activation = Task { await model.activate(profileID: second.id) }
        activation.cancel()

        let cancelledEvent = await laneEventIterator.next()
        XCTAssertEqual(cancelledEvent, .cancelled(.activate(second.id)))
        let activationSucceeded = await activation.value
        XCTAssertFalse(activationSucceeded)
        let snapshot = await repository.snapshot()
        XCTAssertTrue(snapshot.operationEvents.isEmpty)
        XCTAssertEqual(snapshot.activeProfileID, first.id)
    }

    func testActivationCancelledAsItIsGrantedSkipsWriteAndReleasesFollowingMutation() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let third = makeProfile(id: "00000000-0000-0000-0000-000000000003", name: "Third", now: now)
        let repository = RepositorySpy(
            profiles: [first, second, third],
            activeProfileID: first.id
        )
        let grantCanceller = MutationGrantCanceller(
            target: .activate(third.id)
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: {
                laneEventContinuation.yield($0)
                grantCanceller.observe($0)
            },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextActivation()
        let firstActivation = Task { await model.activate(profileID: second.id) }
        let acquiredFirstActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredFirstActivation, .acquired(.activate(second.id)))
        await repository.waitUntilActivationIsBlocked()

        let cancelledActivation = Task { await model.activate(profileID: third.id) }
        grantCanceller.task = cancelledActivation
        let queuedCancelledActivation = await laneEventIterator.next()
        XCTAssertEqual(queuedCancelledActivation, .queued(.activate(third.id)))
        let finalActivation = Task { await model.activate(profileID: first.id) }
        let queuedFinalActivation = await laneEventIterator.next()
        XCTAssertEqual(queuedFinalActivation, .queued(.activate(first.id)))

        await repository.releaseActivation()
        let firstActivationSucceeded = await firstActivation.value
        let cancelledActivationSucceeded = await cancelledActivation.value
        let finalActivationSucceeded = await finalActivation.value

        XCTAssertTrue(firstActivationSucceeded)
        XCTAssertFalse(cancelledActivationSucceeded)
        XCTAssertTrue(finalActivationSucceeded)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.operationEvents, [
            .activationStarted(second.id),
            .activationStarted(first.id),
        ])
        XCTAssertEqual(snapshot.activeProfileID, first.id)
        XCTAssertEqual(model.activeProfile, first)
    }

    func testCancelledReloadWaitingForMutationLeavesNoIdleWaiterLeak() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextActivation()
        let activation = Task { await model.activate(profileID: second.id) }
        let acquiredActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredActivation, .acquired(.activate(second.id)))
        await repository.waitUntilActivationIsBlocked()

        let cancelledReload = Task { await model.reload() }
        let reloadWaitingEvent = await laneEventIterator.next()
        XCTAssertEqual(reloadWaitingEvent, .reloadWaiting)
        cancelledReload.cancel()
        let cancelledReloadApplied = await cancelledReload.value
        XCTAssertFalse(cancelledReloadApplied)

        await repository.releaseActivation()
        let activationSucceeded = await activation.value
        XCTAssertTrue(activationSucceeded)
        let finalReloadApplied = await model.reload()
        XCTAssertTrue(finalReloadApplied)
        XCTAssertEqual(model.activeProfile, second)
    }

    func testCancellationAfterActivationWriteStillCompletesReconciliationBeforeRelease() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let secondChannel = makeChannel(
            profileID: second.id,
            url: "https://example.test/second",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id,
            channels: [second.id: [secondChannel]]
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let model = AppModel(
            repository: repository,
            refresh: { _, _, _ in [] },
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: { now }
        )
        let initialReloadApplied = await model.reload()
        XCTAssertTrue(initialReloadApplied)

        await repository.gateNextChannelRead()
        let activation = Task { await model.activate(profileID: second.id) }
        let acquiredActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredActivation, .acquired(.activate(second.id)))
        await repository.waitUntilChannelReadIsBlocked()
        activation.cancel()

        let reload = Task { await model.reload() }
        let reloadWaitingEvent = await laneEventIterator.next()
        XCTAssertEqual(reloadWaitingEvent, .reloadWaiting)
        await repository.releaseChannelRead()

        let activationSucceeded = await activation.value
        let reloadApplied = await reload.value
        XCTAssertTrue(activationSucceeded)
        XCTAssertTrue(reloadApplied)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.activeProfileID, second.id)
        XCTAssertEqual(model.activeProfile, second)
        XCTAssertEqual(model.channels, [secondChannel])
    }

    func testActivationWriteFailureRestoresCompleteActiveBoundState() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [second],
            now: now
        )

        await fixture.repository.failNextActivation()
        let activationSucceeded = await fixture.model.activate(profileID: second.id)

        XCTAssertFalse(activationSucceeded)
        assertCompleteActiveBoundState(fixture)
        XCTAssertEqual(fixture.model.profiles, [fixture.activeProfile, second])
        XCTAssertEqual(fixture.model.alertTitle, "操作失败")
        XCTAssertNotNil(fixture.model.alertMessage)
        XCTAssertTrue(fixture.model.alertMessage?.contains("InjectedError") == true)
        XCTAssertTrue(fixture.model.alertMessage?.contains("setActiveProfile") == true)
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, fixture.activeProfile.id)
        XCTAssertEqual(repositorySnapshot.profiles, [fixture.activeProfile, second])
        XCTAssertEqual(repositorySnapshot.channels[fixture.activeProfile.id], fixture.channels)
        XCTAssertEqual(repositorySnapshot.epgChannels[fixture.activeProfile.id], fixture.epgChannels)
        XCTAssertEqual(repositorySnapshot.programmes[fixture.activeProfile.id], fixture.programmes)
        XCTAssertEqual(
            repositorySnapshot.manualMappings[fixture.activeProfile.id],
            [fixture.manualChannel.id: "manual"]
        )
    }

    func testActiveDeletionWriteFailureRestoresCompleteActiveBoundStateAndProfiles() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [second],
            now: now
        )

        await fixture.repository.failNextDeletion()
        let deletionSucceeded = await fixture.model.delete(profileID: fixture.activeProfile.id)

        XCTAssertFalse(deletionSucceeded)
        assertCompleteActiveBoundState(fixture)
        XCTAssertEqual(fixture.model.profiles, [fixture.activeProfile, second])
        XCTAssertEqual(fixture.model.alertTitle, "操作失败")
        XCTAssertNotNil(fixture.model.alertMessage)
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, fixture.activeProfile.id)
        XCTAssertEqual(repositorySnapshot.profiles, [fixture.activeProfile, second])
        XCTAssertEqual(repositorySnapshot.channels[fixture.activeProfile.id], fixture.channels)
        XCTAssertEqual(repositorySnapshot.epgChannels[fixture.activeProfile.id], fixture.epgChannels)
        XCTAssertEqual(repositorySnapshot.programmes[fixture.activeProfile.id], fixture.programmes)
        XCTAssertEqual(
            repositorySnapshot.manualMappings[fixture.activeProfile.id],
            [fixture.manualChannel.id: "manual"]
        )
    }

    func testFailedActivationThenSuccessfulActivationUsesFIFOAndClearsOlderError() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let third = makeProfile(
            id: "00000000-0000-0000-0000-000000000003",
            name: "Third",
            now: now
        )
        let thirdChannel = makeChannel(
            profileID: third.id,
            url: "https://example.test/third",
            tvgID: nil,
            order: 0
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [second, third],
            additionalChannels: [third.id: [thirdChannel]],
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: now
        )

        await fixture.repository.failNextActivation()
        await fixture.repository.gateNextActivation()
        let firstActivation = Task {
            await fixture.model.activate(profileID: second.id)
        }
        let acquiredFirstActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredFirstActivation, .acquired(.activate(second.id)))
        await fixture.repository.waitUntilActivationIsBlocked()

        let secondActivation = Task {
            await fixture.model.activate(profileID: third.id)
        }
        let queuedSecondActivation = await laneEventIterator.next()
        XCTAssertEqual(queuedSecondActivation, .queued(.activate(third.id)))

        await fixture.repository.releaseActivation()
        let firstActivationSucceeded = await firstActivation.value
        let secondActivationSucceeded = await secondActivation.value

        XCTAssertFalse(firstActivationSucceeded)
        XCTAssertTrue(secondActivationSucceeded)
        XCTAssertEqual(fixture.model.activeProfile, third)
        XCTAssertEqual(fixture.model.channels, [thirdChannel])
        XCTAssertTrue(fixture.model.epgChannels.isEmpty)
        XCTAssertTrue(fixture.model.programmesByChannelID.isEmpty)
        XCTAssertNil(fixture.model.matchedEPGChannelID(for: thirdChannel))
        XCTAssertNil(fixture.model.manualEPGChannelID(for: thirdChannel))
        XCTAssertNil(fixture.model.presentedPlaybackRequest)
        XCTAssertFalse(fixture.model.isLoading)
        XCTAssertNil(fixture.model.alertMessage)
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, third.id)
        XCTAssertEqual(repositorySnapshot.profiles, [fixture.activeProfile, second, third])
    }

    func testGenericReloadWaitsForPostWriteActivationReloadBeforeApplyingNewerTruth() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let third = makeProfile(
            id: "00000000-0000-0000-0000-000000000003",
            name: "Third",
            now: now
        )
        let thirdChannel = makeChannel(
            profileID: third.id,
            url: "https://example.test/third",
            tvgID: nil,
            order: 0
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [second, third],
            additionalChannels: [third.id: [thirdChannel]],
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: now
        )

        await fixture.repository.gateNextChannelRead()
        let activation = Task {
            await fixture.model.activate(profileID: second.id)
        }
        let acquiredActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredActivation, .acquired(.activate(second.id)))
        await fixture.repository.waitUntilChannelReadIsBlocked()

        await fixture.repository.replaceProfiles(
            [fixture.activeProfile, second, third],
            activeProfileID: third.id
        )
        let reload = Task { await fixture.model.reload() }
        let reloadWaitingEvent = await laneEventIterator.next()
        XCTAssertEqual(reloadWaitingEvent, .reloadWaiting)

        await fixture.repository.releaseChannelRead()
        let activationSucceeded = await activation.value
        let reloadApplied = await reload.value

        XCTAssertTrue(activationSucceeded)
        XCTAssertTrue(reloadApplied)
        XCTAssertEqual(fixture.model.activeProfile, third)
        XCTAssertEqual(fixture.model.channels, [thirdChannel])
        XCTAssertFalse(fixture.model.isLoading)
        XCTAssertNil(fixture.model.alertMessage)
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, third.id)
    }

    func testGenericReloadWaitsForPostWriteDeletionReloadBeforeApplyingRepositoryTruth() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let secondChannel = makeChannel(
            profileID: second.id,
            url: "https://example.test/second",
            tvgID: nil,
            order: 0
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [second],
            additionalChannels: [second.id: [secondChannel]],
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: now
        )

        await fixture.repository.gateNextChannelRead()
        let deletion = Task {
            await fixture.model.delete(profileID: fixture.activeProfile.id)
        }
        let acquiredDeletion = await laneEventIterator.next()
        XCTAssertEqual(acquiredDeletion, .acquired(.delete(fixture.activeProfile.id)))
        await fixture.repository.waitUntilChannelReadIsBlocked()

        let reload = Task { await fixture.model.reload() }
        let reloadWaitingEvent = await laneEventIterator.next()
        XCTAssertEqual(reloadWaitingEvent, .reloadWaiting)

        await fixture.repository.releaseChannelRead()
        let deletionSucceeded = await deletion.value
        let reloadApplied = await reload.value

        XCTAssertTrue(deletionSucceeded)
        XCTAssertTrue(reloadApplied)
        XCTAssertEqual(fixture.model.profiles, [second])
        XCTAssertEqual(fixture.model.activeProfile, second)
        XCTAssertEqual(fixture.model.channels, [secondChannel])
        XCTAssertFalse(fixture.model.isLoading)
        XCTAssertNil(fixture.model.alertMessage)
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, second.id)
    }

    func testActivationWaitsForMaskedReloadBeforeCapturingFailureSnapshot() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [second],
            now: now
        )
        let (activationStarts, activationStartContinuation) = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        defer { activationStartContinuation.finish() }
        var activationStartIterator = activationStarts.makeAsyncIterator()

        await fixture.repository.gateNextChannelRead()
        let reload = Task { await fixture.model.reload() }
        await fixture.repository.waitUntilChannelReadIsBlocked()
        assertCompleteActiveBoundState(fixture)

        await fixture.repository.failNextActivation()
        await fixture.repository.gateNextActivation()
        let activation = Task {
            activationStartContinuation.yield()
            return await fixture.model.activate(profileID: second.id)
        }
        _ = await activationStartIterator.next()

        await fixture.repository.releaseChannelRead()
        let reloadApplied = await reload.value
        XCTAssertTrue(reloadApplied)
        await fixture.repository.waitUntilActivationIsBlocked()
        let blockedSnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(
            blockedSnapshot.operationEvents,
            [.channelReadReleased, .activationStarted(second.id)]
        )

        await fixture.repository.releaseActivation()
        let activationSucceeded = await activation.value

        XCTAssertFalse(activationSucceeded)
        assertCompleteActiveBoundState(fixture)
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, fixture.activeProfile.id)
    }

    func testConsecutiveActivationFailuresUseFIFOAndPresentLatestError() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let second = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Second",
            now: now
        )
        let third = makeProfile(
            id: "00000000-0000-0000-0000-000000000003",
            name: "Third",
            now: now
        )
        let (laneEvents, laneEventContinuation) = AsyncStream.makeStream(
            of: AppModel.ActiveMutationLaneEvent.self,
            bufferingPolicy: .unbounded
        )
        defer { laneEventContinuation.finish() }
        var laneEventIterator = laneEvents.makeAsyncIterator()
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [second, third],
            mutationLaneEvent: { laneEventContinuation.yield($0) },
            now: now
        )

        await fixture.repository.failNextActivation()
        await fixture.repository.gateNextActivation()
        let firstActivation = Task {
            await fixture.model.activate(profileID: second.id)
        }
        let acquiredFirstActivation = await laneEventIterator.next()
        XCTAssertEqual(acquiredFirstActivation, .acquired(.activate(second.id)))
        await fixture.repository.waitUntilActivationIsBlocked()

        await fixture.repository.failNextActivation()
        let secondActivation = Task {
            await fixture.model.activate(profileID: third.id)
        }
        let queuedSecondActivation = await laneEventIterator.next()
        XCTAssertEqual(queuedSecondActivation, .queued(.activate(third.id)))

        await fixture.repository.releaseActivation()
        let firstActivationSucceeded = await firstActivation.value
        let secondActivationSucceeded = await secondActivation.value

        XCTAssertFalse(firstActivationSucceeded)
        XCTAssertFalse(secondActivationSucceeded)
        assertCompleteActiveBoundState(fixture)
        XCTAssertNotNil(fixture.model.alertMessage)
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, fixture.activeProfile.id)
    }

    func testInactiveDeletionWriteFailureDoesNotDisturbActiveBoundState() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let inactive = makeProfile(
            id: "00000000-0000-0000-0000-000000000002",
            name: "Inactive",
            now: now
        )
        let fixture = try await makeLoadedActiveBoundFixture(
            additionalProfiles: [inactive],
            now: now
        )

        await fixture.repository.failNextDeletion()
        let deletionSucceeded = await fixture.model.delete(profileID: inactive.id)

        XCTAssertFalse(deletionSucceeded)
        assertCompleteActiveBoundState(fixture)
        XCTAssertEqual(fixture.model.profiles, [fixture.activeProfile, inactive])
        let repositorySnapshot = await fixture.repository.snapshot()
        XCTAssertEqual(repositorySnapshot.activeProfileID, fixture.activeProfile.id)
        XCTAssertEqual(repositorySnapshot.profiles, [fixture.activeProfile, inactive])
    }

    func testDeleteAndActivateClearUnsafeActiveStateWhenReloadFails() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let first = makeProfile(id: "00000000-0000-0000-0000-000000000001", name: "First", now: now)
        let second = makeProfile(id: "00000000-0000-0000-0000-000000000002", name: "Second", now: now)
        let firstChannel = makeChannel(profileID: first.id, url: "https://example.test/first", tvgID: nil, order: 0)
        let repository = RepositorySpy(
            profiles: [first, second],
            activeProfileID: first.id,
            channels: [first.id: [firstChannel]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()
        model.select(channel: firstChannel)
        await repository.setReadFailure(true)
        let activationSucceeded = await model.activate(profileID: second.id)
        XCTAssertFalse(activationSucceeded)
        XCTAssertEqual(model.activeProfile?.id, second.id)
        XCTAssertTrue(model.channels.isEmpty)
        XCTAssertNil(model.presentedPlaybackRequest)

        let deletionSucceeded = await model.delete(profileID: second.id)
        XCTAssertFalse(deletionSucceeded)
        XCTAssertFalse(model.profiles.contains { $0.id == second.id })
        XCTAssertNil(model.activeProfile)
        XCTAssertTrue(model.channels.isEmpty)
        XCTAssertNil(model.presentedPlaybackRequest)
    }

    func testActivatingAlreadyActiveHealthyProfileIsNoOpAndPreservesPlayback() async {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let profile = makeProfile(
            id: "00000000-0000-0000-0000-000000000001",
            name: "Active",
            now: now
        )
        let channel = makeChannel(
            profileID: profile.id,
            url: "https://example.test/live",
            tvgID: nil,
            order: 0
        )
        let repository = RepositorySpy(
            profiles: [profile],
            activeProfileID: profile.id,
            channels: [profile.id: [channel]]
        )
        let model = AppModel(repository: repository, refresh: { _, _, _ in [] }, now: { now })

        await model.reload()
        model.select(channel: channel)
        let playbackRequest = model.presentedPlaybackRequest
        XCTAssertNotNil(playbackRequest)
        let baseline = await repository.snapshot()

        let activated = await model.activate(profileID: profile.id)
        XCTAssertTrue(activated)
        XCTAssertEqual(model.channels, [channel])
        XCTAssertEqual(model.presentedPlaybackRequest, playbackRequest)
        let after = await repository.snapshot()
        XCTAssertEqual(after.profileLookupCount, baseline.profileLookupCount)
        XCTAssertEqual(after.channelLookupCount, baseline.channelLookupCount)
        XCTAssertTrue(after.operationEvents.isEmpty)
    }
}
