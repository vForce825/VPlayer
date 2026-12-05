// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import XCTest
@testable import VPlayerPlayback

@MainActor
final class SystemAudioEventMonitorTests: XCTestCase {
    func testTypedInactiveAndLegacyBeganShareTheCurrentSafetyEpoch() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emit(.interruptionBegan)
        let before = registry.executor.safetyIngress.snapshot
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionEpoch, before.interruptionEpoch)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.throughRevision, before.throughRevision)
    }

    func testTypedRecommendationRecoversWhenLegacyEndedNeverArrives() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emit(.interruptionBegan)
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        let safety = registry.executor.safetyIngress.snapshot
        XCTAssertEqual(safety.interruptionState, .ended(shouldResume: true))
        XCTAssertFalse(safety.interruptionVeto)
        XCTAssertFalse(safety.outputPermitPresent, "The recommendation is not an activation receipt")
        XCTAssertFalse(safety.readinessOpen)
        let revision = safety.throughRevision
        monitor.emit(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.throughRevision, revision,
            "A matching delayed legacy end must not invalidate the current typed recovery attempt")
    }

    func testTypedShouldNotResumeCannotBeUpgradedByLegacyResume() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        monitor.emitLifecycle(.resumptionRecommended(shouldResume: false))
        monitor.emit(.interruptionEnded(shouldResume: true))
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionState, .ended(shouldResume: false))
    }

    func testTypedShouldResumeCannotUpgradeLegacyManualResumeDecision() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emit(.interruptionBegan)
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        monitor.emit(.interruptionEnded(shouldResume: false))
        monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
    }

    func testLateTypedInactiveCannotRestartLegacyManualResumeEpisode() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emit(.interruptionBegan)
        monitor.emit(.interruptionEnded(shouldResume: false))
        let manual = registry.executor.safetyIngress.snapshot

        XCTAssertNil(monitor.emitLifecycle(.becameInactive(systemInitiated: true)),
            "A delayed advisory inactive must not manufacture a new interruption")
        XCTAssertNil(monitor.emitLifecycle(.resumptionRecommended(shouldResume: true)),
            "The same episode must not emit a positive automatic-recovery event")

        let after = registry.executor.safetyIngress.snapshot
        XCTAssertEqual(after.interruptionState, .ended(shouldResume: false))
        XCTAssertTrue(after.interruptionVeto)
        XCTAssertEqual(after.interruptionEpoch, manual.interruptionEpoch)
        XCTAssertEqual(after.throughRevision, manual.throughRevision)
        XCTAssertFalse(after.outputPermitPresent)
    }

    func testManualResumeVetoSurvivesEveryTypedLegacyInterleaving() {
        for order in InterruptionDeliveryStep.orderPreservingInterleavings {
            let registry = ControlTaskRegistry()
            let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
            var manualRevision: UInt64?
            for step in order {
                let event = step.deliver(to: monitor)?.event
                if step == .legacyEnded { manualRevision = registry.executor.safetyIngress.snapshot.throughRevision }
                if let manualRevision {
                    XCTAssertNotEqual(event, .interruptionEnded(shouldResume: true), "Order: \(order)")
                    let safety = registry.executor.safetyIngress.snapshot
                    XCTAssertEqual(safety.interruptionState, .ended(shouldResume: false), "Order: \(order)")
                    XCTAssertTrue(safety.interruptionVeto, "Order: \(order)")
                    XCTAssertEqual(safety.throughRevision, manualRevision, "Order: \(order)")
                }
            }
        }
    }

    func testResetVetoSurvivesEveryTypedLegacyInterleaving() {
        for order in InterruptionDeliveryStep.orderPreservingInterleavings {
            let registry = ControlTaskRegistry()
            let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
            var resetEpoch: UInt64?
            for step in order {
                let event = step.deliver(to: monitor)?.event
                if step == .legacyEnded {
                    monitor.emit(.mediaServicesWereReset)
                    resetEpoch = registry.executor.safetyIngress.snapshot.mediaServicesEpoch
                }
                if let resetEpoch {
                    XCTAssertNotEqual(event, .interruptionEnded(shouldResume: true), "Order: \(order)")
                    let safety = registry.executor.safetyIngress.snapshot
                    XCTAssertEqual(safety.mediaServicesEpoch, resetEpoch, "Order: \(order)")
                    XCTAssertTrue(safety.mediaServicesResumeRequired, "Order: \(order)")
                    XCTAssertTrue(safety.interruptionVeto, "Order: \(order)")
                    XCTAssertFalse(safety.outputPermitPresent, "Order: \(order)")
                }
            }
        }
    }

    func testUserPauseSurvivesEveryTypedLegacyInterleaving() async throws {
        for order in InterruptionDeliveryStep.orderPreservingInterleavings {
            let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
            let handoff = try await harness.acquire()
            let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
            let before = harness.registry.executor.safetyIngress.snapshot
            let result = harness.registry.performOutputUserControl(.init(
                kind: .pause,
                sessionIdentity: context.sessionIdentity,
                expectedOwner: context.owner,
                contextNonce: context.contextNonce,
                interruptionEpoch: before.interruptionEpoch,
                mediaServicesEpoch: before.mediaServicesEpoch,
                resetPreRouteBinding: context.resetPreRouteBinding
            ))
            XCTAssertNotEqual(result, .rejected)
            for step in order {
                step.deliver(to: harness.owner.monitor)
                XCTAssertTrue(harness.registry.executor.safetyIngress.snapshot.userPaused, "Order: \(order)")
                XCTAssertFalse(harness.registry.executor.safetyIngress.snapshot.outputPermitPresent, "Order: \(order)")
                XCTAssertFalse(harness.registry.executor.safetyIngress.snapshot.readinessOpen, "Order: \(order)")
            }
            XCTAssertEqual(harness.registry.executor.safetyIngress.snapshot.interruptionState,
                .ended(shouldResume: false), "Order: \(order)")
            XCTAssertTrue(harness.registry.executor.safetyIngress.snapshot.interruptionVeto, "Order: \(order)")
            try await harness.release(handoff)
        }
    }

    func testTypedOnlyInterruptionStillRecommendsResume() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        XCTAssertEqual(monitor.emitLifecycle(.becameInactive(systemInitiated: true))?.event, .interruptionBegan)
        XCTAssertEqual(monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))?.event,
            .interruptionEnded(shouldResume: true))
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.interruptionVeto)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.outputPermitPresent)
    }

    func testNewLegacyBeganPermitsTypedRecoveryAfterManualResumeVeto() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emit(.interruptionBegan)
        monitor.emit(.interruptionEnded(shouldResume: false))
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        monitor.emit(.interruptionBegan)
        let newEpisode = registry.executor.safetyIngress.snapshot.interruptionEpoch
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionEpoch, newEpisode)
        XCTAssertEqual(monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))?.event,
            .interruptionEnded(shouldResume: true))
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.interruptionVeto)
    }

    func testStoppedTypedObserverCannotDeliverIntoRestartedMonitor() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(
            safetyIngress: registry.executor.safetyIngress,
            notificationCenter: NotificationCenter()
        )
        monitor.start()
        monitor.emitLifecycle(.becameInactive(systemInitiated: true), observationGeneration: 1)
        monitor.stop()
        monitor.start()
        defer { monitor.stop() }
        let before = registry.executor.safetyIngress.snapshot
        XCTAssertNil(monitor.emitLifecycle(.becameInactive(systemInitiated: true), observationGeneration: 1))
        XCTAssertNil(monitor.emitLifecycle(.resumptionRecommended(shouldResume: true), observationGeneration: 1))
        XCTAssertNil(monitor.emitLifecycle(.becameActive, observationGeneration: 1))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.throughRevision, before.throughRevision)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
    }

    func testNewLegacyInterruptionInvalidatesOlderTypedRecommendation() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        monitor.emit(.interruptionBegan)
        let epoch = registry.executor.safetyIngress.snapshot.interruptionEpoch
        monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionEpoch, epoch)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionState, .began)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
    }

    func testTypedActiveAndAppInactiveNeverManufacturePhysicalCompletions() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emit(.interruptionBegan)
        let before = registry.executor.safetyIngress.snapshot
        monitor.emitLifecycle(.becameActive)
        monitor.emitLifecycle(.becameInactive(systemInitiated: false))
        let after = registry.executor.safetyIngress.snapshot
        XCTAssertEqual(after.interruptionEpoch, before.interruptionEpoch)
        XCTAssertEqual(after.throughRevision, before.throughRevision)
        XCTAssertEqual(after.interruptionVeto, before.interruptionVeto)
        XCTAssertFalse(after.outputPermitPresent)
        XCTAssertFalse(after.readinessOpen)
    }

    func testMediaResetRejectsLateTypedRecommendationAndActiveMessage() {
        let registry = ControlTaskRegistry()
        let monitor = SystemAudioEventMonitor(safetyIngress: registry.executor.safetyIngress)
        monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        monitor.emit(.mediaServicesWereReset)
        let before = registry.executor.safetyIngress.snapshot
        monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        monitor.emitLifecycle(.becameActive)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.mediaServicesEpoch, before.mediaServicesEpoch)
        XCTAssertEqual(registry.executor.safetyIngress.snapshot.interruptionEpoch, before.interruptionEpoch)
        XCTAssertTrue(registry.executor.safetyIngress.snapshot.interruptionVeto)
        XCTAssertFalse(registry.executor.safetyIngress.snapshot.outputPermitPresent)
    }

    func testLifecycleEpochCASRejectsResetBetweenProjectionAndIngress() {
        let registry = ControlTaskRegistry()
        let ingress = registry.executor.safetyIngress
        ingress.performSyncIngress(.interruptionBegan)
        let old = AudioSessionLifecycleEpoch(ingress.snapshot)
        ingress.performSyncIngress(.mediaServicesReset)
        let before = ingress.snapshot
        XCTAssertNil(ingress.performSyncIngress(.interruptionEnded(shouldResume: true), matching: old))
        XCTAssertEqual(ingress.snapshot.throughRevision, before.throughRevision)
        XCTAssertEqual(ingress.snapshot.mediaServicesEpoch, before.mediaServicesEpoch)
        XCTAssertTrue(ingress.snapshot.interruptionVeto)
    }

    func testNewUserPlaybackRequestMayClearResetGateButNeverANewerInterruption() throws {
        let registry = ControlTaskRegistry()
        let ingress = registry.executor.safetyIngress
        ingress.performSyncIngress(.mediaServicesReset)
        _ = try registry.admitPlaybackRequest(requestID: UUID())
        XCTAssertFalse(ingress.snapshot.mediaServicesResumeRequired)
        XCTAssertFalse(ingress.snapshot.interruptionVeto)
        ingress.performSyncIngress(.mediaServicesReset)
        ingress.performSyncIngress(.interruptionBegan)
        _ = try registry.admitPlaybackRequest(requestID: UUID())
        XCTAssertFalse(ingress.snapshot.mediaServicesResumeRequired)
        XCTAssertTrue(ingress.snapshot.interruptionVeto)
        XCTAssertEqual(ingress.snapshot.interruptionState, .began)
    }

    func testUserPauseSurvivesTypedResumption() async throws {
        let harness = try AudioSessionLifecycleTestHarness(categoryResults: [.success])
        let handoff = try await harness.acquire()
        let context = try XCTUnwrap(harness.registry.outputResourceContextSnapshot())
        let before = harness.registry.executor.safetyIngress.snapshot
        let result = harness.registry.performOutputUserControl(.init(
            kind: .pause,
            sessionIdentity: context.sessionIdentity,
            expectedOwner: context.owner,
            contextNonce: context.contextNonce,
            interruptionEpoch: before.interruptionEpoch,
            mediaServicesEpoch: before.mediaServicesEpoch,
            resetPreRouteBinding: context.resetPreRouteBinding
        ))
        XCTAssertNotEqual(result, .rejected)
        harness.owner.monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        harness.owner.monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        XCTAssertTrue(harness.registry.executor.safetyIngress.snapshot.userPaused)
        XCTAssertFalse(harness.registry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertFalse(harness.registry.executor.safetyIngress.snapshot.readinessOpen)
        try await harness.release(handoff)
    }

    nonisolated func testDestroyedSystemMonitorUnregistersItsOriginalObservers() {
        let center = ObserverLifetimeNotificationCenter()
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        weak var releasedMonitor: SystemAudioEventMonitor?
        autoreleasepool {
            let monitor = SystemAudioEventMonitor(
                safetyIngress: registry.executor.safetyIngress,
                notificationCenter: center
            )
            releasedMonitor = monitor
            monitor.start()
        }
        XCTAssertNil(releasedMonitor)
        // Three typed lifecycle observers plus synchronous interruption/reset ingress.
        XCTAssertEqual(center.installedCount, 5)
        XCTAssertEqual(center.removedCount, 5,
            "runtime析构后NotificationCenter不能永久保留旧monitor的弱引用holder")
        XCTAssertEqual(center.installedIdentities.count, 5)
        XCTAssertEqual(center.legacyInstalledIdentities.count, 2)
        XCTAssertTrue(center.legacyInstalledIdentities.isSubset(of: center.removedIdentities),
            "The two NSObject-based safety ingress tokens must be removed by exact identity")
    }
}

private enum InterruptionDeliveryStep: Sendable, Equatable {
    case legacyBegan, legacyEnded, typedInactive, typedResume

    static let orderPreservingInterleavings: [[Self]] = [
        [.legacyBegan, .legacyEnded, .typedInactive, .typedResume],
        [.legacyBegan, .typedInactive, .legacyEnded, .typedResume],
        [.legacyBegan, .typedInactive, .typedResume, .legacyEnded],
        [.typedInactive, .legacyBegan, .legacyEnded, .typedResume],
        [.typedInactive, .legacyBegan, .typedResume, .legacyEnded],
        [.typedInactive, .typedResume, .legacyBegan, .legacyEnded],
    ]

    @discardableResult
    func deliver(to monitor: SystemAudioEventMonitor) -> PlaybackAudioSessionEventEnvelope? {
        switch self {
        case .legacyBegan: monitor.emit(.interruptionBegan)
        case .legacyEnded: monitor.emit(.interruptionEnded(shouldResume: false))
        case .typedInactive: monitor.emitLifecycle(.becameInactive(systemInitiated: true))
        case .typedResume: monitor.emitLifecycle(.resumptionRecommended(shouldResume: true))
        }
    }
}

private final class ObserverLifetimeNotificationCenter: NotificationCenter, @unchecked Sendable {
    private let observationLock = NSLock()
    private var installed = 0
    private var removed = 0
    private var installedIDs: Set<ObjectIdentifier> = []
    private var removedIDs: Set<ObjectIdentifier> = []
    private var legacyInstalledIDs: Set<ObjectIdentifier> = []

    var legacyInstalledIdentities: Set<ObjectIdentifier> { observationLock.withLock { legacyInstalledIDs } }
    var installedIdentities: Set<ObjectIdentifier> { observationLock.withLock { installedIDs } }
    var removedIdentities: Set<ObjectIdentifier> { observationLock.withLock { removedIDs } }
    var installedCount: Int { observationLock.withLock { installed } }
    var removedCount: Int { observationLock.withLock { removed } }

    override func addObserver(
        forName name: Notification.Name?,
        object: Any?,
        queue: OperationQueue?,
        using block: @Sendable @escaping (Notification) -> Void
    ) -> any NSObjectProtocol {
        let token = super.addObserver(forName: name, object: object, queue: queue, using: block)
        observationLock.withLock {
            installed += 1
            installedIDs.insert(ObjectIdentifier(token))
            if name == Notification.Name("AVAudioSessionInterruptionNotification")
                || name == AVAudioSession.mediaServicesWereResetNotification {
                legacyInstalledIDs.insert(ObjectIdentifier(token))
            }
        }
        return token
    }

    override func removeObserver(_ observer: Any) {
        observationLock.withLock {
            removed += 1
            removedIDs.insert(ObjectIdentifier(observer as AnyObject))
        }
        super.removeObserver(observer)
    }
}
