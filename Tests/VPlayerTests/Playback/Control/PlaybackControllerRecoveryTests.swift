// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import VPlayerCore
import XCTest
@testable import VPlayerPlayback

final class PlaybackControllerRecoveryTests: XCTestCase {
    func testHLSResumeDoesNotInventProgressAndArmCompatibilityWatchdog() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        await harness.controller.setPaused(true)
        await harness.controller.setPaused(false)
        let armed = await harness.controller.watchdog.isArmed
        XCTAssertFalse(armed, "Resume admission is not an observed AVPlayer clock advance")
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
    }

    func testRouteCommitAlreadyOwnedByPreparingSuccessorDoesNotStartAnotherHandoff() async throws {
        let harness = BackendOwnershipTestHarness()
        await harness.playLocal()
        let predecessorCommit = try XCTUnwrap(harness.registry.stableRouteCommitSnapshot())
        let prepareEntered = expectation(description: "The successor owns the new route and is preparing")
        let prepareGate = DispatchSemaphore(value: 0)
        defer { prepareGate.signal() }
        harness.factory.configureBackend = { [weak factory = harness.factory] backend in
            guard backend.kind == .hlsAVPlayer else { return }
            factory?.configureBackend = nil
            backend.observePreparation { _ in
                prepareEntered.fulfill()
                prepareGate.wait()
            }
        }
        harness.setRoute(.hlsAVPlayer)
        let handoff = Task { await harness.controller.requestRouteHandoff(to: .hlsAVPlayer) }
        await fulfillment(of: [prepareEntered], timeout: 2)
        do {
            let preparing = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
            let prepare = try XCTUnwrap(preparing.prepareTicket)
            let commit = try XCTUnwrap(harness.registry.stableRouteCommitSnapshot())
            let backend = try XCTUnwrap(harness.factory.createdBackends.last)
            XCTAssertEqual(preparing.phase, .installed)
            XCTAssertFalse(preparing.prepared,
                "A new backend cannot inherit the predecessor's completed preparation")
            XCTAssertNil(preparing.owner)
            XCTAssertNil(preparing.activation)
            XCTAssertNil(preparing.interval)
            XCTAssertEqual(preparing.sourceTask.flatMap { harness.registry.phase(of: $0) }, .running)
            XCTAssertEqual(prepare.stableRouteCommitEpoch, commit.epoch)
            XCTAssertEqual(prepare.backendIdentity, backend.identity)
            XCTAssertNotEqual(predecessorCommit, commit)

            // Deliver both a late predecessor notification and the exact commit
            // consumed by this prepare while its actual Task is still held.
            // Neither notification may take ownership or wait for that Task.
            let delivered = expectation(description: "Route notifications leave the original prepare in charge")
            let delivery = Task {
                await harness.controller.handleRouteCommit(predecessorCommit)
                await harness.controller.handleRouteCommit(commit)
                delivered.fulfill()
            }
            await fulfillment(of: [delivered], timeout: 2)
            XCTAssertNil(harness.registry.outputResourceContextSnapshot()?.owner)
            XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.prepareTicket, prepare)
            XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.sourceTask, preparing.sourceTask)
            XCTAssertEqual(backend.retirementSnapshot.count, 0)
            prepareGate.signal()
            await delivery.value
            await handoff.value
            // The route service can own the handoff before the explicit request
            // enters the controller. Join the exact successor's terminal activation.
            try await eventually {
                guard let current = harness.registry.outputResourceContextSnapshot(),
                      current.prepareTicket == prepare, let activation = current.sourceTask else { return false }
                return current.prepared && current.owner == nil
                    && harness.registry.phase(of: activation) == .terminal(.completed)
            }
            XCTAssertEqual(harness.registry.stableRouteCommitSnapshot(), commit)
            XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.prepareTicket, prepare)
            XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.desiredBackendKind, .hlsAVPlayer)
            XCTAssertEqual(backend.positiveWorkSnapshot.prepared, 1)
            XCTAssertEqual(backend.positiveWorkSnapshot.activated, 1)
            XCTAssertEqual(backend.retirementSnapshot.count, 0)
            XCTAssertEqual(harness.backendCreationCount, 2)
            XCTAssertEqual(harness.currentAudibleOutputs, 1)
            XCTAssertEqual(harness.registry.occupancy.ordinarySlots, 4,
                "A fresh successor retains exactly factory, relay, prepare, and activation")
        } catch {
            prepareGate.signal()
            await handoff.value
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
        XCTAssertEqual(harness.registry.occupancy.groups, 0)
    }

    func testRepeatedHLSRouteReplacementReclaimsDestroyedRelayChildren() async throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        try await exerciseRepeatedHLSRouteReplacement()
        try await eventually { PlaybackResourceContextLedger.shared.chargedBytes == baseline }
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline)
    }

    private func exerciseRepeatedHLSRouteReplacement() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        do {
            // Compare complete route cycles. Every newly created backend keeps
            // its factory record; a delayed notification for the route already
            // owned by prepare must not cause an extra same-backend reprepare.
            for kind in [PlaybackBackendKind.sampleBuffer, .hlsAVPlayer] {
                harness.setRoute(kind)
                await harness.controller.requestRouteHandoff(to: kind)
                try await eventually {
                    guard let context = harness.registry.outputResourceContextSnapshot(),
                          let activation = context.sourceTask else { return false }
                    return context.owner == nil && context.prepared && context.desiredBackendKind == kind
                        && harness.registry.phase(of: activation) == .terminal(.completed)
                        && harness.currentAudibleOutputs == 1
                }
            }
            let initial = harness.registry.occupancy
            let initialCommands = ordinaryCommandDiagnostics(harness.registry)
            XCTAssertEqual(initial.ordinarySlots, 4, "The baseline must be a complete fresh-backend cycle")
            for _ in 0..<36 {
                for kind in [PlaybackBackendKind.sampleBuffer, .hlsAVPlayer] {
                    harness.setRoute(kind)
                    await harness.controller.requestRouteHandoff(to: kind)
                    try await eventually {
                        guard let context = harness.registry.outputResourceContextSnapshot(),
                              let activation = context.sourceTask else { return false }
                        return context.owner == nil && context.prepared && context.desiredBackendKind == kind
                            && harness.registry.phase(of: activation) == .terminal(.completed)
                            && harness.currentAudibleOutputs == 1
                    }
                    if kind == .hlsAVPlayer {
                        let settled = harness.registry.occupancy
                        XCTAssertEqual(settled.groups, initial.groups,
                            "Destroyed backend relay groups cannot accumulate outside the renewable work cycle")
                        XCTAssertEqual(settled.ordinarySlots, initial.ordinarySlots,
                            "initial=\(initialCommands) current=\(ordinaryCommandDiagnostics(harness.registry)) "
                                + "context=\(String(describing: harness.registry.outputResourceContextSnapshot()))")
                        let currentBackend = try XCTUnwrap(harness.factory.createdBackends.last)
                        let cycle = await harness.controller.readinessCycleForTesting
                        harness.factory.emit(.phase(.buffering, readinessCycle: cycle),
                            from: currentBackend.identity)
                        try await eventually {
                            if case .buffering = await harness.controller.currentStateForTesting { return true }
                            return false
                        }
                    }
                    XCTAssertEqual(harness.maximumPotentiallyAudibleOutputs, 1)
                }
            }
        } catch {
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
        XCTAssertEqual(harness.registry.occupancy.groups, 0)
        XCTAssertEqual(harness.registry.occupancy.ordinarySlots, 0)
        XCTAssertEqual(harness.currentAudibleOutputs, 0)
    }

    func testPublicationReplacementRetiresExactlyOnceWhenSuspendRequiresRetirement() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        do {
            let backend = try XCTUnwrap(harness.factory.createdBackends.first)
            let prior = try XCTUnwrap(harness.registry.outputResourceContextSnapshot()?.prepareTicket)
            backend.configureRetirement(required: true, result: .confirmedLocalOutputStopped)
            XCTAssertTrue(backend.backendPublicationReplacementAuthoritySlot.requestReplacement())
            try await eventually {
                guard let context = harness.registry.outputResourceContextSnapshot(),
                      let activation = context.sourceTask else { return false }
                return context.owner == nil && context.prepared && context.prepareTicket != prior
                    && harness.registry.phase(of: activation) == .terminal(.completed)
                    && harness.currentAudibleOutputs == 1
            }
            XCTAssertEqual(backend.retirementSnapshot.count, 1,
                "A successful suspend fallback already retired this exact lifecycle")
            XCTAssertEqual(harness.backendCreationCount, 1)
            XCTAssertNotEqual(harness.registry.outputResourceContextSnapshot()?.prepareTicket, prior)
            XCTAssertEqual(harness.maximumPotentiallyAudibleOutputs, 1)
        } catch {
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
    }

    func testHLSWatchdogRecoveryBudgetSurvivesFreshPrepareAndActivation() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        do {
            let session = try XCTUnwrap(harness.registry.outputResourceContextSnapshot()?.sessionIdentity)
            let oldActivation = try XCTUnwrap(harness.registry.outputResourceContextSnapshot()?.activation)
            let oldAuthority = try XCTUnwrap(harness.factory.createdBackends.first?
                .backendPublicationReplacementAuthoritySlot.currentAuthority())
            for attempt in 1...2 {
                print("WATCHDOG_REQUEST_BUDGET stage=begin-attempt attempt=\(attempt)")
                let old = try XCTUnwrap(harness.registry.outputResourceContextSnapshot()?.prepareTicket)
                await harness.controller.handleWatchdogRecovery(reason: .playbackStalled)
                try await eventually {
                    guard let context = harness.registry.outputResourceContextSnapshot() else { return false }
                    return context.owner == nil && context.prepared && context.prepareTicket != old
                        && harness.currentAudibleOutputs == 1
                }
                print("WATCHDOG_REQUEST_BUDGET stage=completed-attempt attempt=\(attempt) "
                    + "state=\(await harness.controller.currentStateForTesting) "
                    + "context=\(String(describing: harness.registry.outputResourceContextSnapshot()))")
                XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.sessionIdentity, session)
                XCTAssertEqual(harness.factory.createdBackends.first?.retirementSnapshot.count, attempt)
            }
            let priorOrdinary = harness.registry.outputResourceContextSnapshot()?.prepareTicket
            XCTAssertTrue(harness.factory.createdBackends.first?
                .backendPublicationReplacementAuthoritySlot.requestReplacement() == true,
                "Legitimate publication replacements do not consume the watchdog-only budget")
            try await eventually {
                guard let context = harness.registry.outputResourceContextSnapshot() else { return false }
                return context.owner == nil && context.prepared && context.prepareTicket != priorOrdinary
                    && harness.currentAudibleOutputs == 1
            }
            // Explicit route changes may create new backend objects within the
            // same source request; neither transition replenishes stall retries.
            for kind in [PlaybackBackendKind.sampleBuffer, .hlsAVPlayer] {
                harness.setRoute(kind)
                await harness.controller.requestRouteHandoff(to: kind)
                try await eventually {
                    guard let context = harness.registry.outputResourceContextSnapshot() else { return false }
                    return context.desiredBackendKind == kind && context.owner == nil
                        && context.prepared && harness.currentAudibleOutputs == 1
                }
                XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.sessionIdentity, session)
            }
            XCTAssertEqual(harness.backendCreationCount, 3)
            XCTAssertFalse(oldAuthority.requestWatchdogRecovery(activation: oldActivation),
                "A queued old backend/activation cannot control the route successor or its budget")
            await harness.controller.handleWatchdogRecovery(reason: .playbackStalled)
            try await eventually {
                if case .failed(let failure) = await harness.controller.currentStateForTesting {
                    return failure.code == "hls.watchdog.recovery-exhausted"
                }
                return false
            }
            await harness.registry.joinOwnedTerminalCleanup()
            XCTAssertNil(harness.registry.ownedResourceSnapshot())
            XCTAssertEqual(harness.currentAudibleOutputs, 0)
            XCTAssertEqual(harness.maximumPotentiallyAudibleOutputs, 1)
        } catch {
            print("WATCHDOG_REQUEST_BUDGET_FAILURE state=\(await harness.controller.currentStateForTesting) "
                + "context=\(String(describing: harness.registry.outputResourceContextSnapshot())) "
                + "history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
    }

    func testHLSWatchdogRecoveryCannotOverrideIntentionalPause() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        await harness.controller.setPaused(true)
        let before = harness.registry.outputResourceContextSnapshot()
        await harness.controller.handleWatchdogRecovery(reason: .playbackStalled)
        XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.prepareTicket, before?.prepareTicket)
        XCTAssertEqual(harness.factory.createdBackends.first?.retirementSnapshot.count, 0)
        let state = await harness.controller.currentStateForTesting
        guard case .paused = state else {
            await harness.controller.stop()
            return XCTFail("Stale watchdog delivery must preserve explicit pause")
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
    }

    func testHLSActivationAloneDoesNotArmWatchdogBeforeMediaProgress() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.prepared)
        XCTAssertNotNil(context.activation, "Exercise a genuinely committed Registry activation")
        let armed = await harness.controller.watchdog.isArmed
        XCTAssertFalse(armed,
            "Positive-rate admission and a playing UI state are not observed AVPlayer media progress")
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
    }

    func testHLSWatchdogRecoveryRetainsCurrentRelayAndRejectsOldPrepareFailure() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        do {
            let before = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
            let oldPrepare = try XCTUnwrap(before.prepareTicket)
            let backend = try XCTUnwrap(harness.factory.createdBackends.first)
            await harness.controller.handleWatchdogRecovery(reason: .playbackStalled)
            try await eventually {
                guard let context = harness.registry.outputResourceContextSnapshot() else { return false }
                return context.owner == nil && context.prepared
                    && context.prepareTicket != oldPrepare && harness.currentAudibleOutputs == 1
            }
            let after = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
            let currentPrepare = try XCTUnwrap(after.prepareTicket)
            XCTAssertEqual(after.sessionIdentity, before.sessionIdentity,
                "Recovery must preserve the user's intended source and request")
            XCTAssertNotEqual(currentPrepare, oldPrepare,
                "The retained backend must actually receive a new prepare attempt")
            XCTAssertEqual(harness.backendCreationCount, 1)
            XCTAssertEqual(harness.currentAudibleOutputs, 1)
            XCTAssertEqual(harness.maximumPotentiallyAudibleOutputs, 1)
            let cycle = await harness.controller.readinessCycleForTesting
            harness.factory.emit(.backendFailed(
                ErrorDiagnosticSnapshot(typeName: "HLS.RetiredAttempt", message: "retired attempt"),
                prepareScope: .init(ticket: oldPrepare),
                metadataOwner: try HLSRuntimeFailureMetadataOwner.reserve(in: .shared)),
                from: backend.identity)
            // A current-cycle FIFO sentinel proves that the retained real relay
            // survived cleanup and consumed the preceding stale failure safely.
            harness.factory.emit(.phase(.buffering, readinessCycle: cycle), from: backend.identity)
            try await eventually {
                if case .buffering = await harness.controller.currentStateForTesting { return true }
                return false
            }
            XCTAssertEqual(harness.registry.outputResourceContextSnapshot()?.prepareTicket, currentPrepare)
            harness.factory.emit(.backendFailed(
                ErrorDiagnosticSnapshot(typeName: "HLS.CurrentAttempt", message: "current attempt"),
                prepareScope: .init(ticket: currentPrepare),
                metadataOwner: try HLSRuntimeFailureMetadataOwner.reserve(in: .shared)),
                from: backend.identity)
            try await eventually {
                if case .failed = await harness.controller.currentStateForTesting { return true }
                return false
            }
        } catch {
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
        XCTAssertEqual(harness.currentAudibleOutputs, 0)
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
    }

    func testHLSAutomaticReplacementAuthorityWithRealRelayRepreparesAndReactivates() async throws {
        let harness = BackendOwnershipTestHarness()
        harness.setRoute(.hlsAVPlayer)
        await harness.playLocal()
        do {
            let before = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
            let oldPrepare = try XCTUnwrap(before.prepareTicket)
            let backend = try XCTUnwrap(harness.factory.createdBackends.first)
            XCTAssertTrue(backend.backendPublicationReplacementAuthoritySlot.requestReplacement(),
                "Use the same scoped, single-use admission the native coordinator uses")
            try await eventually {
                guard let context = harness.registry.outputResourceContextSnapshot() else { return false }
                return context.owner == nil && context.prepared
                    && context.prepareTicket != oldPrepare && harness.currentAudibleOutputs == 1
            }
            let after = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
            XCTAssertTrue(after.prepared)
            XCTAssertNil(after.owner)
            XCTAssertNotEqual(after.prepareTicket, oldPrepare,
                "A retained real event-drain payload must not prevent the owned runner's handoff")
            XCTAssertEqual(after.sessionIdentity, before.sessionIdentity)
            XCTAssertEqual(harness.backendCreationCount, 1)
            XCTAssertEqual(harness.currentAudibleOutputs, 1)
            XCTAssertEqual(harness.maximumPotentiallyAudibleOutputs, 1)
            let cycle = await harness.controller.readinessCycleForTesting
            harness.factory.emit(.phase(.buffering, readinessCycle: cycle), from: backend.identity)
            try await eventually {
                if case .buffering = await harness.controller.currentStateForTesting { return true }
                return false
            }
        } catch {
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
        XCTAssertEqual(harness.currentAudibleOutputs, 0)
        XCTAssertNil(harness.registry.ownedResourceSnapshot())
    }

    func testRecoveryFailureTeardownBlocksReplacementFactoryAndStart() async throws {
        let first = FakeControllerPipeline()
        first.stopAutomaticallyCompletes = false
        let second = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([first, second])
        let owner = await MainActor.run { RecordingPlaybackAudioSessionOwner() }
        let controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        await controller.play(makeRequest(channelID: "first"))

        await MainActor.run {
            _ = owner.monitor.emit(.recoveryFailed(stage: .mediaServicesResetActivation))
        }
        try await eventually { first.snapshot().isStopWaiting }
        let replacementRequest = makeRequest(channelID: "replacement")
        let replacement = Task {
            await controller.play(replacementRequest)
        }
        for _ in 0..<100 { await Task.yield() }

        XCTAssertEqual(factory.makeCountSnapshot, 1)
        XCTAssertTrue(second.snapshot().starts.isEmpty)
        first.completeStop()
        await replacement.value

        XCTAssertEqual(factory.makeCountSnapshot, 2)
        XCTAssertEqual(second.snapshot().starts.count, 1)
        let state = await controller.currentStateForTesting
        guard case .preparing = state else {
            return XCTFail("旧恢复失败不得覆盖新播放状态")
        }
    }

    func testPendingPrepareInterruptionRetiresOriginalBeforeResumingSuccessor() async throws {
        let factory = SuspendedControllerPipelineFactory()
        let first = FakeControllerPipeline()
        let successor = FakeControllerPipeline()
        let owner = RecordingPlaybackAudioSessionOwner()
        let controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        let request = makeRequest(channelID: "pending-prepare")
        let play = Task { await controller.play(request) }
        try await eventually { factory.isPending(callID: 1) }
        _ = owner.monitor.emit(.interruptionBegan)
        try await eventually { await controller.currentStateForTesting == .recovering(request) }
        factory.succeed(callID: 1, with: first)
        await play.value
        try await eventually { first.snapshot().completedStopCount == 1 }
        XCTAssertTrue(first.snapshot().starts.isEmpty)
        XCTAssertFalse(factory.isPending(callID: 2))
        XCTAssertEqual(owner.sdk.activateCallCount, 1)
        _ = owner.monitor.emit(.interruptionEnded(shouldResume: true))
        try await eventually { factory.isPending(callID: 2) }
        factory.succeed(callID: 2, with: successor)
        try await eventually { successor.snapshot().starts.count == 1 }
        XCTAssertEqual(successor.snapshot().startReadinessCycles, [1])
        await controller.stop()
    }

    func testPendingPrepareBeganEndedWaitsForOriginalDrainBeforeSuccessor() async throws {
        let factory = SuspendedControllerPipelineFactory()
        let first = FakeControllerPipeline()
        let successor = FakeControllerPipeline()
        let owner = RecordingPlaybackAudioSessionOwner()
        let controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        let request = makeRequest(channelID: "pending-prepare")
        let play = Task { await controller.play(request) }
        try await eventually { factory.isPending(callID: 1) }
        _ = owner.monitor.emit(.interruptionBegan)
        _ = owner.monitor.emit(.interruptionEnded(shouldResume: true))
        factory.succeed(callID: 1, with: first)
        await play.value
        try await eventually { first.snapshot().completedStopCount == 1 }
        try await eventually { factory.isPending(callID: 2) }
        factory.succeed(callID: 2, with: successor)
        try await eventually { successor.snapshot().starts.count == 1 }
        XCTAssertTrue(first.snapshot().starts.isEmpty)
        XCTAssertEqual(successor.snapshot().startReadinessCycles, [1])
        successor.emit(.ready(readinessCycle: 1))
        try await eventually { await controller.currentStateForTesting == .playing(request) }
        await controller.stop()
    }

    func testPendingPrepareTerminalFailureWaitsForLatePipelineCleanup() async throws {
        let factory = SuspendedControllerPipelineFactory()
        let first = FakeControllerPipeline()
        let owner = RecordingPlaybackAudioSessionOwner()
        let controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        let request = makeRequest(channelID: "pending-prepare")
        let play = Task { await controller.play(request) }
        try await eventually { factory.isPending(callID: 1) }
        _ = owner.monitor.emit(.recoveryFailed(stage: .mediaServicesResetConfiguration))
        try await eventually { owner.registry.outputResourceContextSnapshot()?.disposition == .releaseAfterTeardown }
        factory.succeed(callID: 1, with: first)
        await play.value
        try await eventually {
            guard case let .failed(failure) = await controller.currentStateForTesting else { return false }
            return failure.code == "audio.session.recovery.configuration" && first.snapshot().completedStopCount == 1
        }
        // 首错先于清理完成发布；资源释放须独立等待准确原 cleanup runner。
        try await eventually { owner.registry.outputResourceContextSnapshot() == nil }
        XCTAssertTrue(first.snapshot().starts.isEmpty)
        XCTAssertFalse(factory.isPending(callID: 2))
        XCTAssertNil(owner.registry.outputResourceContextSnapshot())
        await controller.stop()
        XCTAssertNil(owner.registry.cleanupReservationSnapshot(), "原terminal runner必须由外部stop准确join后退休")
    }

    func testPendingPrepareResetRebuildsOnlyAfterOriginalPipelineRetires() async throws {
        let factory = SuspendedControllerPipelineFactory()
        let first = FakeControllerPipeline()
        let successor = FakeControllerPipeline()
        let owner = RecordingPlaybackAudioSessionOwner()
        let controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        let request = makeRequest(channelID: "pending-prepare")
        let play = Task { await controller.play(request) }
        try await eventually { factory.isPending(callID: 1) }
        _ = owner.monitor.emit(.mediaServicesWereReset)
        try await eventually { await controller.currentStateForTesting == .paused(request) }
        XCTAssertEqual(owner.sdk.categoryCallCount, 1)
        factory.succeed(callID: 1, with: first)
        await play.value
        try await eventually { first.snapshot().completedStopCount == 1 }
        try await resumeResetAfterReconfiguration(controller, owner: owner)
        try await eventually { factory.isPending(callID: 2) }
        factory.succeed(callID: 2, with: successor)
        try await eventually { successor.snapshot().starts.count == 1 }
        XCTAssertTrue(first.snapshot().starts.isEmpty)
        XCTAssertEqual(owner.sdk.categoryCallCount, 2)
        XCTAssertEqual(owner.sdk.activateCallCount, 2)
        XCTAssertEqual(successor.snapshot().startReadinessCycles, [1])
        first.emit(.ready(readinessCycle: 0))
        successor.emit(.ready(readinessCycle: 1))
        try await eventually { await controller.currentStateForTesting == .playing(request) }
        await controller.stop()
    }

    func testPendingPrepareVetoResetRetiresOriginalAndKeepsSystemPause() async throws {
        let factory = SuspendedControllerPipelineFactory()
        let first = FakeControllerPipeline()
        let successor = FakeControllerPipeline()
        let owner = RecordingPlaybackAudioSessionOwner()
        let controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        let request = makeRequest(channelID: "pending-prepare")
        let play = Task { await controller.play(request) }
        try await eventually { factory.isPending(callID: 1) }
        _ = owner.monitor.emit(.interruptionBegan)
        _ = owner.monitor.emit(.interruptionEnded(shouldResume: false))
        _ = owner.monitor.emit(.mediaServicesWereReset)
        factory.succeed(callID: 1, with: first)
        await play.value
        try await eventually { first.snapshot().completedStopCount == 1 }
        try await eventually { owner.sdk.categoryCallCount == 2 }
        XCTAssertTrue(first.snapshot().starts.isEmpty)
        XCTAssertTrue(successor.snapshot().starts.isEmpty)
        XCTAssertFalse(factory.isPending(callID: 2))
        XCTAssertEqual(owner.sdk.activateCallCount, 1)
        let state = await controller.currentStateForTesting
        XCTAssertEqual(state, .paused(request))
        await controller.stop()
    }

    func testOwnerResumeAndResetEventsDoNotResumeUserPausedPlayback() async throws {
        let f = ControllerRecoveryFixture(channelID: "paused", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        await f.controller.setPaused(true)
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: true))
        _ = f.owner.monitor.emit(.mediaServicesWereReset)
        try await eventually { f.owner.sdk.categoryCallCount == 2 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertTrue(f.successor.snapshot().starts.isEmpty)
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1)
        XCTAssertEqual(f.successor.playbackRate, 0)
        f.successor.emit(.ready(readinessCycle: 2))
        for _ in 0..<100 { await Task.yield() }
        let state = await f.controller.currentStateForTesting
        XCTAssertEqual(state, .paused(f.request))
        await f.controller.setPaused(false)
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        let cycle = await f.controller.readinessCycleForTesting
        f.successor.emit(.ready(readinessCycle: cycle))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testPlayingMediaServicesResetWaitsForUserResumeAndMatchingReadyReturnsToPlaying() async throws {
        let f = ControllerRecoveryFixture(channelID: "reset-recovery", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.mediaServicesWereReset)
        try await resumeResetAfterReconfiguration(f.controller, owner: f.owner)
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        XCTAssertEqual(f.owner.sdk.activateCallCount, 2)
        XCTAssertEqual(f.owner.sdk.categoryCallCount, 2)
        f.first.emit(.ready(readinessCycle: 0))
        f.successor.emit(.ready(readinessCycle: 0))
        for _ in 0..<100 { await Task.yield() }
        let waiting = await f.controller.currentStateForTesting
        XCTAssertEqual(waiting, .preparing(f.request))
        f.successor.emit(.ready(readinessCycle: 1))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testMediaResetAfterInterruptionRecoversThenReleasesSystemPauseOnSameCycle() async throws {
        let f = ControllerRecoveryFixture(channelID: "interruption-reset", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.mediaServicesWereReset)
        try await eventually { f.owner.sdk.categoryCallCount == 2 }
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1, "reset不能越过真实began")
        XCTAssertTrue(f.successor.snapshot().starts.isEmpty)
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: true))
        try await resumeResetAfterReconfiguration(f.controller, owner: f.owner)
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        XCTAssertEqual(f.successor.snapshot().startReadinessCycles, [2])
        f.successor.emit(.ready(readinessCycle: 2))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testNonResumableInterruptionResetConfiguresWithoutReleasingSystemPause() async throws {
        let f = ControllerRecoveryFixture(channelID: "installed-resume-veto", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        _ = f.owner.monitor.emit(.mediaServicesWereReset)
        try await eventually { f.owner.sdk.categoryCallCount == 2 }
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1)
        XCTAssertTrue(f.successor.snapshot().starts.isEmpty)
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        let state = await f.controller.currentStateForTesting
        XCTAssertEqual(state, .paused(f.request))
        await f.controller.stop()
    }

    func testLateTypedInterruptionCannotAutomaticallyReactivateManualResumeVeto() async throws {
        let f = ControllerRecoveryFixture(channelID: "late-typed-manual-veto", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        let automaticActivation = expectation(description: "No SDK activation without explicit user resume")
        automaticActivation.isInverted = true
        f.owner.sdk.lock.withLock { f.owner.sdk.onActivate = { automaticActivation.fulfill() } }

        _ = f.owner.monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        _ = f.owner.monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        let safety = f.owner.registry.executor.safetyIngress.snapshot
        XCTAssertEqual(safety.interruptionState, .ended(shouldResume: false))
        XCTAssertTrue(safety.interruptionVeto)
        await fulfillment(of: [automaticActivation], timeout: 0.2)
        f.owner.sdk.lock.withLock { f.owner.sdk.onActivate = nil }
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1)
        XCTAssertTrue(f.successor.snapshot().starts.isEmpty)

        // A real user action still releases the manual veto and recovers this lease.
        await f.controller.setPaused(false)
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.owner.sdk.activateCallCount, 2)
        let cycle = await f.controller.readinessCycleForTesting
        f.successor.emit(.ready(readinessCycle: cycle))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testExplicitResumeAfterVetoActivatesCurrentLeaseBeforeResuming() async throws {
        let f = ControllerRecoveryFixture(channelID: "explicit-resume", owner: RecordingPlaybackAudioSessionOwner(deferFirstExplicitResume: true))
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        XCTAssertNotNil(f.owner.registry.registeredOutputDrainProof())
        await f.controller.setPaused(false)
        try await eventually { f.owner.sdk.activateCallCount == 2 }
        XCTAssertEqual(f.factory.makeCountSnapshot, 1, "真实SDK返回前不得创建后继")
        XCTAssertNil(f.owner.registry.outputResourceContextSnapshot()?.sessionReceipts?.active)
        f.owner.completeDeferredExplicitResume()
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        let lease = try XCTUnwrap(f.owner.acquiredLeases.first)
        XCTAssertEqual(f.owner.events.filter { $0 == .requestResume(lease) }.count, 1)
        f.successor.emit(.ready(readinessCycle: 1))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testExplicitResumeActivationFailureUsesTerminalRecoveryFailurePath()
        async throws {
        let pipeline = FakeControllerPipeline()
        let owner = await MainActor.run {
            RecordingPlaybackAudioSessionOwner(explicitResumeFails: true)
        }
        let controller = makeRoutedPlaybackController(
            factory: FakeControllerPipelineFactory([pipeline]),
            audioSessionOwner: owner
        )
        let request = makeRequest(channelID: "explicit-resume-failure")
        await controller.play(request)
        pipeline.emit(.ready(readinessCycle: 0))
        try await eventually { await controller.currentStateForTesting == .playing(request) }
        let lease = try await MainActor.run { try XCTUnwrap(owner.acquiredLeases.last) }

        await MainActor.run { _ = owner.monitor.emit(.interruptionBegan) }
        try await eventually { await controller.readinessCycleForTesting == 1 }
        await MainActor.run { _ = owner.monitor.emit(.interruptionEnded(shouldResume: false)) }
        try await eventually {
            let interrupted = await controller.audioSessionInterruptedForTesting
            let state = await controller.currentStateForTesting
            return !interrupted && state == .paused(request)
        }
        await controller.setPaused(false)

        try await eventually {
            guard case let .failed(failure) = await controller.currentStateForTesting else {
                return false
            }
            return failure.code == "audio.session.recovery.reactivation"
                && pipeline.snapshot().completedStopCount == 1
        }
        guard case let .failed(failure) = await controller.currentStateForTesting else {
            return XCTFail("中断后激活失败必须产生终态")
        }
        XCTAssertTrue(failure.userMessage.contains("音频中断结束后"))
        XCTAssertTrue(failure.userMessage.contains("系统返回码 -1"))
        let events = await MainActor.run { owner.events }
        XCTAssertEqual(events.filter { $0 == .requestResume(lease) }.count, 1)
        await owner.registry.joinOwnedTerminalCleanup()
        XCTAssertNil(owner.registry.ownedResourceSnapshot())
        XCTAssertNil(owner.registry.cleanupReservationSnapshot())
        XCTAssertNil(owner.registration(for: try XCTUnwrap(owner.acquisitions.first)))
        XCTAssertEqual(owner.sdk.deactivateCallCount, 0,
            "interruption drain与真实activation失败均证明inactive，不能伪造额外deactivate责任")
        XCTAssertEqual(owner.sdk.activateCallCount, 2)
    }

    func testRepeatedExplicitResumeWhileFirstRequestIsPendingActivatesOnlyOnce() async throws {
        let f = ControllerRecoveryFixture(channelID: "deduplicated-explicit-resume", owner: RecordingPlaybackAudioSessionOwner(deferFirstExplicitResume: true, failAdditionalExplicitResume: true))
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        await f.controller.setPaused(false)
        try await eventually { f.owner.sdk.activateCallCount == 2 }
        await f.controller.setPaused(false)
        XCTAssertEqual(f.owner.sdk.activateCallCount, 2)
        XCTAssertEqual(f.factory.makeCountSnapshot, 1)
        let lease = try XCTUnwrap(f.owner.acquiredLeases.first)
        XCTAssertEqual(f.owner.events.filter { $0 == .requestResume(lease) }.count, 1)
        f.owner.completeDeferredExplicitResume()
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        XCTAssertEqual(f.owner.sdk.activateCallCount, 2)
        f.successor.emit(.ready(readinessCycle: 1))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testExplicitResumeSuccessThenNewInterruptionEndsSystemPausedInSourceOrder() async throws {
        let f = ControllerRecoveryFixture(channelID: "resume-then-interrupt", owner: RecordingPlaybackAudioSessionOwner(deferFirstExplicitResume: true))
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        await f.controller.setPaused(false)
        try await eventually { f.owner.sdk.activateCallCount == 2 }
        f.owner.completeDeferredExplicitResume()
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        // 先观察真实completion已消费并建立后继，再注入新的物理began。
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.successor.snapshot().completedStopCount == 1 }
        f.successor.emit(.ready(readinessCycle: 1))
        for _ in 0..<100 { await Task.yield() }
        let state = await f.controller.currentStateForTesting
        XCTAssertEqual(state, .recovering(f.request))
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        await f.controller.stop()
    }

    func testExplicitResumeDuringNewPhysicalInterruptionDoesNotRequestOwner() async throws {
        let f = ControllerRecoveryFixture(channelID: "resume-during-new-interruption", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { await f.controller.readinessCycleForTesting == 2 }
        await f.controller.setPaused(false)
        let lease = try XCTUnwrap(f.owner.acquiredLeases.first)
        XCTAssertEqual(f.owner.events.filter { $0 == .requestResume(lease) }.count, 0)
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1)
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        await f.controller.setPaused(false)
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        XCTAssertEqual(f.owner.events.filter { $0 == .requestResume(lease) }.count, 1)
        f.successor.emit(.ready(readinessCycle: 2))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testInterruptionEndedWithoutResumeAllowsNextInterruptionToCompleteRecovery() async throws {
        let f = ControllerRecoveryFixture(channelID: "repeated-interruption", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { await f.controller.readinessCycleForTesting == 2 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: true))
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        XCTAssertEqual(f.owner.sdk.activateCallCount, 2)
        f.successor.emit(.ready(readinessCycle: 2))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testRejectedResumeDuringInterruptionPreservesManualPauseAfterItEnds() async throws {
        let f = ControllerRecoveryFixture(channelID: "user-resume-during-interruption", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        await f.controller.setPaused(true)
        let rejected = await f.controller.setPausedAcknowledged(false, requestID: f.request.id)
        XCTAssertEqual(rejected, .rejected(.audioInterruption))
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1)
        XCTAssertTrue(f.successor.snapshot().starts.isEmpty)
        let interrupted = await f.controller.currentStateForTesting
        XCTAssertEqual(interrupted, .paused(f.request),
            "A user resume action cannot cross the still-active physical interruption")
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: true))
        try await eventually { !(await f.controller.audioSessionInterruptedForTesting) }
        XCTAssertTrue(f.successor.snapshot().starts.isEmpty, "未获准的播放不能取消手动暂停")
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1)
        let accepted = await f.controller.setPausedAcknowledged(false, requestID: f.request.id)
        XCTAssertEqual(accepted, .accepted)
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.first.snapshot().completedStopCount, 1)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        XCTAssertEqual(f.outputConcurrency.maximum, 1)
        XCTAssertEqual(f.successor.snapshot().startReadinessCycles, [3])
        f.successor.emit(.ready(readinessCycle: 3))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testCurrentAudioSessionRecoveryFailureStopsOnceReleasesLeaseAndIsRetryable()
        async throws {
        let pipeline = FakeControllerPipeline()
        let owner = await MainActor.run { RecordingPlaybackAudioSessionOwner() }
        let controller = makeRoutedPlaybackController(
            factory: FakeControllerPipelineFactory([pipeline]),
            audioSessionOwner: owner
        )
        await controller.play(makeRequest(channelID: "activation-failure"))
        let lease = try await MainActor.run { try XCTUnwrap(owner.acquiredLeases.last) }

        await MainActor.run {
            _ = owner.monitor.emit(.recoveryFailed(stage: .interruptionReactivation))
            owner.emitEvenIfReleased(
                .recoveryFailed(stage: .mediaServicesResetActivation),
                for: lease
            )
        }

        try await eventually {
            guard case let .failed(failure) = await controller.currentStateForTesting else {
                return false
            }
            return failure.code == "audio.session.recovery.reactivation"
                && pipeline.snapshot().completedStopCount == 1
        }
        await owner.registry.joinOwnedTerminalCleanup()
        XCTAssertNil(owner.registry.ownedResourceSnapshot())
        XCTAssertNil(owner.registry.cleanupReservationSnapshot())
        XCTAssertNil(owner.registration(for: try XCTUnwrap(owner.acquisitions.first)))
        XCTAssertEqual(owner.sdk.deactivateCallCount, 1)
        XCTAssertEqual(pipeline.snapshot().stopCount, 1)
    }

    func testInterruptedAcquisitionWaitsForPhysicalEndBeforeFactoryAndOutput() async throws {
        let pipeline = FakeControllerPipeline()
        let factory = FakeControllerPipelineFactory([pipeline])
        let owner = RecordingPlaybackAudioSessionOwner()
        _ = owner.monitor.emit(.interruptionBegan)
        let controller = makeRoutedPlaybackController(factory: factory, audioSessionOwner: owner)
        let request = makeRequest(channelID: "interrupted-acquisition")
        let play = Task { await controller.play(request) }
        try await eventually { owner.registry.outputResourceContextSnapshot() != nil }
        XCTAssertEqual(owner.sdk.activateCallCount, 0)
        XCTAssertEqual(factory.makeCountSnapshot, 0)
        _ = owner.monitor.emit(.interruptionEnded(shouldResume: true))
        await play.value
        try await eventually { pipeline.snapshot().starts.count == 1 }
        XCTAssertEqual(owner.sdk.activateCallCount, 1)
        pipeline.emit(.ready(readinessCycle: 0))
        try await eventually { await controller.currentStateForTesting == .playing(request) }
        await controller.stop()
    }

    func testExplicitResumeAfterVetoAndResetRequiresOriginalResetProof() async throws {
        let f = ControllerRecoveryFixture(channelID: "veto-reset-resume", owner: RecordingPlaybackAudioSessionOwner())
        try await start(f)
        _ = f.owner.monitor.emit(.interruptionBegan)
        try await eventually { f.first.snapshot().completedStopCount == 1 }
        _ = f.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        try await eventually {
            let interrupted = await f.controller.audioSessionInterruptedForTesting
            let state = await f.controller.currentStateForTesting
            return !interrupted && state == .paused(f.request)
        }
        _ = f.owner.monitor.emit(.mediaServicesWereReset)
        try await eventually { f.owner.sdk.categoryCallCount == 2 }
        XCTAssertEqual(f.owner.sdk.activateCallCount, 1)
        await f.controller.setPaused(false)
        try await eventually { f.successor.snapshot().starts.count == 1 }
        XCTAssertEqual(f.owner.sdk.activateCallCount, 2)
        XCTAssertEqual(f.factory.makeCountSnapshot, 2)
        f.successor.emit(.ready(readinessCycle: 2))
        try await eventually { await f.controller.currentStateForTesting == .playing(f.request) }
        await f.controller.stop()
    }

    func testFirstPlayAudioSessionFailureBeforeLateSubscriptionReplaysTerminalNilThenEOF() async throws {
        let fixture = try PlaybackControllerTestFixture()
        fixture.sdk.activateError = NSError(
            domain: "PlaybackControllerRecoveryTests.AudioSession",
            code: -10
        )

        await fixture.start()
        await requireControlCondition("首次 AudioSession acquisition 失败未发布失败态", registry: fixture.registry) {
            if case .failed = await fixture.controller.currentStateForTesting { return true }
            return false
        }
        await controlExecutorFence(fixture.registry)
        for _ in 0..<20 { await Task.yield() }

        let probe = try await fixture.presentationProbe()
        let sawNil = await probe.waitUntil { $0.replacements.contains { $0.desired == nil } }
        XCTAssertTrue(sawNil, "迟到订阅必须先重放 terminal nil")
        let sawEOF = await probe.waitUntil { $0.reachedEOF }
        XCTAssertTrue(sawEOF, "迟到订阅在 terminal nil 后必须 EOF")

        probe.cancel()
        await fixture.controller.stop()
    }

    func testAutomaticControlTerminalAndAudioSessionFailurePublishNilBeforeTeardownThenEOF() async throws {
        for trigger in ControllerTerminalTrigger.allCases {
            let allocator = trigger == .controlIdentityExhaustion
                ? PlaybackIdentityAllocator(initialIssuedValue: .max, initialNamespace: .systemEvent)
                : PlaybackIdentityAllocator()
            let fixture = try PlaybackControllerTestFixture(allocator: allocator)
            await fixture.start()
            let backend = try XCTUnwrap(fixture.factory.createdBackends.first)
            backend.setHoldStop(true)
            let probe = try await fixture.presentationProbe()
            let sawInitial = await probe.waitUntil { $0.replacements.last?.desired != nil }
            XCTAssertTrue(sawInitial, "初始 presentation 未发布")

            switch trigger {
            case .controlIdentityExhaustion:
                fixture.owner.monitor.emit(.interruptionBegan)
            case .audioSessionRecoveryFailure:
                fixture.owner.monitor.emit(.recoveryFailed(stage: .mediaServicesResetActivation))
            }

            await requireControlCondition("原 backend 未进入退休", registry: fixture.registry) {
                backend.retirementSnapshot.count == 1
            }
            let sawTerminalNil = await probe.waitUntil {
                $0.replacements.dropFirst().contains(where: { $0.desired == nil })
            }
            XCTAssertTrue(sawTerminalNil, "teardown 闸门仍关闭时必须先发布 terminal nil")
            let sawEOFBeforeRetire = await probe.waitUntil { $0.reachedEOF }
            XCTAssertTrue(
                sawEOFBeforeRetire,
                "terminal顺序是nil后EOF，两者都必须早于backend退休确认"
            )

            backend.confirmStop()
            XCTAssertEqual(backend.retirementSnapshot.count, 1)
            probe.cancel()
        }
    }

    func testInterruptionBeganPublishesNilBeforeOwnerRetiresButKeepsStreamForVetoedSuccessor() async throws {
        let fixture = try PlaybackControllerTestFixture()
        await fixture.start()
        let first = try XCTUnwrap(fixture.factory.createdBackends.first)
        first.setHoldStop(true)
        let probe = try await fixture.presentationProbe()
        let sawInitial = await probe.waitUntil { $0.replacements.last?.desired != nil }
        XCTAssertTrue(sawInitial, "初始 presentation 未发布")
        let firstIdentity = try XCTUnwrap(probe.snapshot.replacements.last?.desired?.identity)

        fixture.owner.monitor.emit(.interruptionBegan)
        await requireControlCondition("interruption owner 未开始退休旧 backend", registry: fixture.registry) {
            first.retirementSnapshot.count == 1
        }
        let sawNil = await probe.waitUntil {
            $0.replacements.dropFirst().contains(where: { $0.desired == nil })
        }
        XCTAssertTrue(sawNil, "旧 owner 退休确认前必须发布 nil")
        XCTAssertFalse(probe.snapshot.reachedEOF, "interruption 是 replacement，不是 presentation 终态")

        fixture.owner.monitor.emit(.interruptionEnded(shouldResume: false))
        first.confirmStop()
        await requireControlCondition("shouldResume=false 必须落到暂停态", registry: fixture.registry) {
            await fixture.controller.currentStateForTesting == .paused(fixture.request)
        }
        XCTAssertEqual(fixture.factory.createdBackends.count, 1, "veto 未解除前不得创建后继")
        XCTAssertFalse(probe.snapshot.reachedEOF)

        await fixture.controller.setPaused(false)
        await requireControlCondition("显式 resume 后未创建后继 backend", registry: fixture.registry) {
            fixture.factory.createdBackends.count == 2
        }
        let sawSuccessor = await probe.waitUntil { snap in
            guard let desired = snap.replacements.last?.desired else { return false }
            return desired.identity != firstIdentity
        }
        XCTAssertTrue(sawSuccessor, "同一 stream 未继续发布后继 presentation")
        XCTAssertFalse(probe.snapshot.reachedEOF)

        await fixture.controller.stop()
        probe.cancel()
    }

    func testMediaServicesResetPublishesNilBeforeOwnerRetiresThenPublishesDelayedSuccessor() async throws {
        let fixture = try PlaybackControllerTestFixture()
        await fixture.start()
        let first = try XCTUnwrap(fixture.factory.createdBackends.first)
        first.setHoldStop(true)
        let probe = try await fixture.presentationProbe()
        let sawInitial = await probe.waitUntil { $0.replacements.last?.desired != nil }
        XCTAssertTrue(sawInitial, "初始 presentation 未发布")
        let firstReplacement = try XCTUnwrap(probe.snapshot.replacements.last)
        let firstIdentity = try XCTUnwrap(firstReplacement.desired?.identity)

        fixture.owner.monitor.emit(.mediaServicesWereReset)
        await requireControlCondition("reset owner 未开始退休旧 backend", registry: fixture.registry) {
            first.retirementSnapshot.count == 1
        }
        let sawNil = await probe.waitUntil { snap in
            snap.replacements.contains {
                $0.revision > firstReplacement.revision && $0.desired == nil
            }
        }
        XCTAssertTrue(sawNil, "reset owner 退休确认前必须发布 nil")
        XCTAssertFalse(probe.snapshot.reachedEOF, "reset recovery 必须保留原 subscription")
        XCTAssertEqual(fixture.factory.createdBackends.count, 1, "旧输出未静止前不得创建后继")

        first.confirmStop()
        await requireControlCondition("reset must settle into explicit-user-action wait", registry: fixture.registry) {
            await fixture.controller.currentStateForTesting == .paused(fixture.request)
        }
        XCTAssertEqual(fixture.factory.createdBackends.count, 1)
        XCTAssertNil(probe.snapshot.replacements.last?.desired)
        XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
        await fixture.controller.setPaused(false)
        await requireControlCondition("旧输出确认及显式resume后未创建 reset 后继", registry: fixture.registry) {
            fixture.factory.createdBackends.count == 2
        }
        let sawSuccessor = await probe.waitUntil { snap in
            guard let latest = snap.replacements.last, let desired = latest.desired else { return false }
            return latest.revision > firstReplacement.revision && desired.identity != firstIdentity
        }
        XCTAssertTrue(sawSuccessor, "reset 后继未在原 stream 发布")
        XCTAssertFalse(probe.snapshot.reachedEOF)

        await fixture.controller.stop()
        probe.cancel()
    }

    func testSubscriptionIdentityExhaustionReturnsOnlyAfterSynchronousRevocationAndSingleTerminalOwner() async throws {
        let allocator = PlaybackIdentityAllocator(
            initialIssuedValue: .max,
            initialNamespace: .subscription
        )
        let fixture = try PlaybackControllerTestFixture(allocator: allocator)
        await fixture.start()
        let backend = try XCTUnwrap(fixture.factory.createdBackends.first)
        backend.setHoldStop(true)
        let originalReservation = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.outputPermitPresent)

        do {
            _ = try await fixture.controller.presentations()
            XCTFail("subscription generation 耗尽必须明确失败")
        } catch {
            XCTAssertEqual(error as? PlaybackPresentationRelayError, .identitySpaceExhausted)
        }

        let safety = fixture.registry.executor.safetyIngress.snapshot
        XCTAssertEqual(safety.failure, .identitySpaceExhausted)
        XCTAssertFalse(safety.outputPermitPresent)
        XCTAssertFalse(safety.readinessOpen)
        let terminalContext = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertTrue(terminalContext.poisoned)
        XCTAssertEqual(terminalContext.disposition, .releaseAfterTeardown)
        XCTAssertEqual(terminalContext.owner?.identity, originalReservation.terminalOwner)
        XCTAssertEqual(fixture.registry.cleanupReservationSnapshot()?.ticket, originalReservation.ticket)

        do {
            _ = try await fixture.controller.presentations()
            XCTFail("terminal relay 不得重新开放 subscription")
        } catch {
            XCTAssertEqual(error as? PlaybackPresentationRelayError, .terminal)
        }
        XCTAssertEqual(
            fixture.registry.outputResourceContextSnapshot()?.owner?.identity,
            originalReservation.terminalOwner,
            "重复入口只能 join 原 automatic terminal owner"
        )
        await requireControlCondition("automatic terminal owner 未启动唯一 backend 退休", registry: fixture.registry) {
            backend.retirementSnapshot.count == 1
        }
        XCTAssertEqual(backend.retirementSnapshot.count, 1)

        backend.confirmStop()
        await requireControlCondition("耗尽后的原 terminal owner 未完成清理", registry: fixture.registry) {
            fixture.registry.cleanupReservationSnapshot() == nil
        }
    }

    func testPrepareFinalCommitPreemptedByResetOrInterruptionHandsOffWithoutDemuxTerminal() async throws {
        for scenario in ControllerPreparePreemptionScenario.allCases {
            let fixture = try PlaybackControllerTestFixture()
            let oneShot = ControllerOneShotFlag()
            let monitor = fixture.owner.monitor
            await fixture.controller.setBeforePresentationCommitForTesting {
                guard oneShot.take() else { return }
                monitor.emit(scenario.event)
            }

            await fixture.start()
            switch await fixture.controller.currentStateForTesting {
            case let .failed(failure):
                let diagnostic = failure.diagnosticCode ?? "nil"
                XCTFail("\(scenario)合法抢占被误报终态：\(failure.code)/\(diagnostic)")
            default:
                break
            }

            switch scenario {
            case .reset:
                await requireControlCondition("reset preemption must await explicit user action", registry: fixture.registry) {
                    await fixture.controller.currentStateForTesting == .paused(fixture.request)
                }
                XCTAssertEqual(fixture.factory.createdBackends.count, 1)
                XCTAssertTrue(fixture.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired)
                await fixture.controller.setPaused(false)
                await requireControlCondition("reset recovery owner未继续创建后继backend", registry: fixture.registry) {
                    fixture.factory.createdBackends.count >= 2
                }
            case .interruption:
                fixture.owner.monitor.emit(.interruptionEnded(shouldResume: false))
                await requireControlCondition("interruption veto未落到可恢复暂停态", registry: fixture.registry) {
                    await fixture.controller.currentStateForTesting == .paused(fixture.request)
                }
                await fixture.controller.setPaused(false)
                await requireControlCondition("interruption recovery owner未继续创建后继backend", registry: fixture.registry) {
                    fixture.factory.createdBackends.count >= 2
                }
            }

            if case let .failed(failure) = await fixture.controller.currentStateForTesting {
                XCTFail("recovery后不得产生demux terminal：\(failure)")
            }
            await fixture.controller.stop()
        }
    }

    func testSharedMountNonceExhaustionSynchronouslyFailsClosedAndJoinsOneAutomaticOwner() async throws {
        let fixture = try PlaybackControllerTestFixture()
        await fixture.start()
        let backend = try XCTUnwrap(fixture.factory.createdBackends.first)
        backend.setHoldStop(true)
        let original = try XCTUnwrap(fixture.registry.cleanupReservationSnapshot())
        let probe = try await fixture.presentationProbe()
        let sawInitial = await probe.waitUntil { $0.replacements.last?.desired != nil }
        XCTAssertTrue(sawInitial, "初始presentation未发布")
        let replacement = try XCTUnwrap(probe.snapshot.replacements.last)
        fixture.registry.allocator.setIssuedValueForTesting(.max, in: .nonce)

        let claim = await fixture.controller.claimPresentationMountOwnership(for: replacement)

        XCTAssertEqual(claim, .exhausted)
        let safety = fixture.registry.executor.safetyIngress.snapshot
        XCTAssertEqual(safety.failure, .identitySpaceExhausted)
        XCTAssertFalse(safety.outputPermitPresent)
        XCTAssertFalse(safety.readinessOpen)
        let context = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot())
        XCTAssertTrue(context.poisoned)
        XCTAssertEqual(context.disposition, .releaseAfterTeardown)
        XCTAssertEqual(context.owner?.identity, original.terminalOwner)
        XCTAssertEqual(fixture.registry.cleanupReservationSnapshot()?.ticket, original.ticket)

        _ = await fixture.controller.claimPresentationMountOwnership(for: replacement)
        XCTAssertEqual(
            fixture.registry.outputResourceContextSnapshot()?.owner?.identity,
            original.terminalOwner,
            "重复mount耗尽只能join原automatic terminal owner"
        )
        await requireControlCondition("mount耗尽未启动唯一backend退休", registry: fixture.registry) {
            backend.retirementSnapshot.count == 1
        }
        XCTAssertEqual(backend.retirementSnapshot.count, 1)
        backend.confirmStop()
        probe.cancel()
    }

    func testAutomaticTerminalDeliveryCompletesBeforeBackendRetireEntry() async throws {
        let fixture = try PlaybackControllerTestFixture()
        await fixture.start()
        let backend = try XCTUnwrap(fixture.factory.createdBackends.first)
        backend.setHoldStop(true)
        let probe = try await fixture.presentationProbe()
        let sawInitial = await probe.waitUntil { $0.replacements.last?.desired != nil }
        XCTAssertTrue(sawInitial, "初始presentation未发布")
        let oracle = ControllerTerminalEffectOracle()
        await fixture.controller.setPresentationRelayDeliveryHooksForTesting(after: {
            _, terminal in
            if terminal { oracle.recordTerminalNilAndEOFEffect() }
        })
        backend.setRetireEntryObserver {
            oracle.recordBackendRetireEntry()
        }

        fixture.owner.monitor.emit(.recoveryFailed(stage: .mediaServicesResetActivation))

        await requireControlCondition("backend未进入retire入口", registry: fixture.registry) {
            backend.retirementSnapshot.count == 1
        }
        XCTAssertTrue(oracle.snapshot.retireEntered)
        XCTAssertFalse(
            oracle.snapshot.retireEnteredBeforeTerminalEffect,
            "backend SDK retire入口不得早于terminal nil yield和stream finish"
        )
        backend.confirmStop()
        probe.cancel()
    }

    private func resumeResetAfterReconfiguration(_ controller: PlaybackController,
        owner: RecordingPlaybackAudioSessionOwner) async throws {
        try await eventually {
            guard owner.registry.executor.safetyIngress.snapshot.mediaServicesResumeRequired,
                  case .complete = owner.registry.registeredAudioSessionPhase()?.configurationProgress else {
                return false
            }
            return true
        }
        await controller.setPaused(false)
    }

    private func start(_ fixture: ControllerRecoveryFixture) async throws {
        await fixture.controller.play(fixture.request)
        let cycle = await fixture.controller.readinessCycleForTesting
        fixture.first.emit(.ready(readinessCycle: cycle))
        try await eventually { await fixture.controller.currentStateForTesting == .playing(fixture.request) }
    }

    private func makeRequest(channelID: String) -> PlaybackRequest {
        PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: channelID,
            streamURL: URL(string: "https://example.invalid/stream")!,
            title: channelID
        )
    }

    private func ordinaryCommandDiagnostics(_ registry: ControlTaskRegistry) -> [String] {
        registry.debugCommandSlots.prefix(16).compactMap { record in
            record.map { "\($0.slot):\($0.phase):\($0.controlTaskTicket.nonce)" }
        }
    }

    private func eventually(
        timeout: Duration = .seconds(2),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let satisfied = await waitForControlCondition(timeout: timeout, condition)
        if !satisfied {
            XCTFail("条件在限定调度轮次内未满足", file: file, line: line)
        }
    }

}

private enum ControllerTerminalTrigger: CaseIterable {
    case controlIdentityExhaustion
    case audioSessionRecoveryFailure
}

private enum ControllerPreparePreemptionScenario: CaseIterable, CustomStringConvertible {
    case reset
    case interruption

    var event: PlaybackAudioSessionEvent {
        switch self {
        case .reset: .mediaServicesWereReset
        case .interruption: .interruptionBegan
        }
    }

    var description: String {
        switch self {
        case .reset: "reset"
        case .interruption: "interruption"
        }
    }
}

private final class ControllerOneShotFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var available = true

    func take() -> Bool {
        lock.withLock {
            guard available else { return false }
            available = false
            return true
        }
    }
}

private final class ControllerTerminalEffectOracle: @unchecked Sendable {
    struct Snapshot {
        let retireEntered: Bool
        let retireEnteredBeforeTerminalEffect: Bool
    }

    private let lock = NSLock()
    private var terminalEffectCompleted = false
    private var retireEntered = false
    private var retireEnteredBeforeTerminalEffect = false

    func recordTerminalNilAndEOFEffect() {
        lock.withLock { terminalEffectCompleted = true }
    }

    func recordBackendRetireEntry() {
        lock.withLock {
            retireEntered = true
            if !terminalEffectCompleted { retireEnteredBeforeTerminalEffect = true }
        }
    }

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(
                retireEntered: retireEntered,
                retireEnteredBeforeTerminalEffect: retireEnteredBeforeTerminalEffect
            )
        }
    }
}
