// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
@testable import VPlayerPlayback

@MainActor
final class NativeHLSObservationTests: XCTestCase {

    func testNotificationsAdvanceSelectionRevisionSynchronouslyAndDeliverTypedSignals() async throws {
        var received: [(failed: Bool, endedItem: ObjectIdentifier?)] = []
        try await withObservation(handler: { failed, ended in
            received.append((failed: failed, endedItem: ended?.physicalItem))
        }) { driver, item, _ in
            let revision = driver.nativeSelectionRevision
            let base = try XCTUnwrap(revision.current)

            NotificationCenter.default.post(name: AVPlayerItem.mediaSelectionDidChangeNotification, object: item)
            XCTAssertEqual(revision.current, base + 1, "Media selection notification must invalidate revision synchronously")
            try await waitUntil { received.count == 1 }
            XCTAssertEqual(received.last?.failed, false)
            XCTAssertNil(received.last?.endedItem)

            NotificationCenter.default.post(name: AVPlayerItem.newAccessLogEntryNotification, object: item)
            XCTAssertEqual(revision.current, base + 2)
            try await waitUntil { received.count == 2 }
            XCTAssertEqual(received.last?.failed, false)
            XCTAssertNil(received.last?.endedItem)

            NotificationCenter.default.post(name: AVPlayerItem.newErrorLogEntryNotification, object: item)
            XCTAssertEqual(revision.current, base + 3)
            try await waitUntil { received.count == 3 }
            XCTAssertEqual(received.last?.failed, false)
            XCTAssertNil(received.last?.endedItem)

            NotificationCenter.default.post(name: AVPlayer.eligibleForHDRPlaybackDidChangeNotification, object: nil)
            XCTAssertEqual(revision.current, base + 4)
            try await waitUntil { received.count == 4 }
            XCTAssertEqual(received.last?.failed, false)
            XCTAssertNil(received.last?.endedItem)

            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            XCTAssertEqual(revision.current, base + 5)
            try await waitUntil { received.count == 5 }
            XCTAssertEqual(received.last?.failed, true)
            XCTAssertNil(received.last?.endedItem)

            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            XCTAssertEqual(revision.current, base + 6)
            try await waitUntil { received.count == 6 }
            XCTAssertEqual(received.last?.failed, false)
            XCTAssertEqual(received.last?.endedItem, ObjectIdentifier(item))

            // Installed end-refresh hook wakes only for the matching endpoint token.
            let token = UUID()
            revision.installEndpoint(token: token)
            defer { revision.clearEndpoint(token: token) }
            revision.receiveNativeEnd(token: UUID())
            XCTAssertEqual(revision.current, base + 6, "Foreign endpoint token must not advance revision")
            revision.receiveNativeEnd(token: token)
            XCTAssertEqual(revision.current, base + 8, "Endpoint notification advances revision and triggers end-refresh offer")
            try await waitUntil { received.count == 7 }
            XCTAssertEqual(received.last?.failed, false)
            XCTAssertNil(received.last?.endedItem)
        }
    }

    func testConcurrentSignalsCoalesceIntoSingleJoinedWorkerPreservingStickyFailedAndEndedFlags() async throws {
        let gate = ObservationGate()
        var activeHandlers = 0
        var maxConcurrentHandlers = 0
        var calls: [(failed: Bool, ended: Bool)] = []

        try await withObservation(handler: { failed, ended in
            activeHandlers += 1
            maxConcurrentHandlers = max(maxConcurrentHandlers, activeHandlers)
            calls.append((failed: failed, ended: ended != nil))
            if calls.count == 1 {
                await gate.wait()
            }
            activeHandlers -= 1
        }) { driver, item, observation in
            let revision = driver.nativeSelectionRevision
            let base = try XCTUnwrap(revision.current)

            // Trigger first worker iteration and hold it at the gate.
            observation.offer(failed: false, reason: .tracks)
            XCTAssertEqual(revision.current, base + 1)
            try await waitUntil { gate.entered }
            XCTAssertEqual(calls.count, 1)

            // Burst concurrent signals while worker #1 is suspended: mix non-failed, failed, and EOS.
            for _ in 0..<5 {
                observation.offer(failed: false, reason: .presentationSize)
            }
            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            for _ in 0..<5 {
                NotificationCenter.default.post(name: AVPlayerItem.newAccessLogEntryNotification, object: item)
            }

            XCTAssertEqual(revision.current, base + 13, "Every coalesced signal must synchronously advance selectionRevision")
            XCTAssertEqual(calls.count, 1, "Coalesced signals must never spawn a second concurrent handler")

            gate.release()
            try await waitUntil { calls.count == 2 && activeHandlers == 0 }
            XCTAssertEqual(maxConcurrentHandlers, 1)
            XCTAssertEqual(calls.count, 2, "All 12 concurrent signals must coalesce into one follow-up pass")
            XCTAssertEqual(calls[1].failed, true, "Sticky failed flag must survive subsequent non-failed offers")
            XCTAssertEqual(calls[1].ended, true, "Sticky observedEnd flag must survive subsequent non-EOS offers")
        }
    }

    func testCloseCancelsInFlightWorkerJoinsAndBlocksPostCloseTriggers() async throws {
        let gate = ObservationGate()
        var handlerCount = 0
        var handlerObservedCancellation = false
        var handlerFinished = false

        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/tmp/vplayer-observation-close.m3u8"))
        let observation = try NativeHLSObservation(item: item, driver: driver) { _, _ in
            handlerCount += 1
            await withTaskCancellationHandler {
                await gate.wait()
            } onCancel: {
                gate.release()
            }
            handlerObservedCancellation = Task.isCancelled
            handlerFinished = true
        }

        observation.offer(failed: false, reason: .status)
        try await waitUntil { gate.entered }
        XCTAssertEqual(handlerCount, 1)
        XCTAssertFalse(handlerFinished)

        // Queue another pending signal right before close so close() must clear pending work too.
        observation.offer(failed: true, reason: .errorLog)
        await observation.close()

        XCTAssertTrue(handlerObservedCancellation, "close() must cancel the in-flight worker task")
        XCTAssertTrue(handlerFinished, "close() must join the worker before returning")
        XCTAssertEqual(handlerCount, 1, "Pending signals must not execute after close()")

        let revisionAfterClose = try XCTUnwrap(driver.nativeSelectionRevision.current)
        let token = UUID()
        driver.nativeSelectionRevision.installEndpoint(token: token)
        defer { driver.nativeSelectionRevision.clearEndpoint(token: token) }

        observation.offer(failed: true, reason: .status)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        NotificationCenter.default.post(name: AVPlayerItem.newAccessLogEntryNotification, object: item)
        NotificationCenter.default.post(name: AVPlayer.eligibleForHDRPlaybackDidChangeNotification, object: nil)
        XCTAssertEqual(driver.nativeSelectionRevision.current, revisionAfterClose,
            "Closed observation must remove all observers and ignore post-close offers")

        // Cleared endRefresh must not wake the closed observation even if endpoint fires.
        driver.nativeSelectionRevision.receiveNativeEnd(token: token)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(handlerCount, 1)
    }

    func testMetadataStoreIsolatesSnapshotsAcrossOutputLifecycles() {
        let store = NativeHLSMetadataStore()
        let session = PlaybackSessionIdentity(sessionID: 42, requestID: UUID())
        let backend1 = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 1)
        let backend2 = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 2)
        let epochA = OutputLifecycleEpoch(backendIdentity: backend1, outputNonce: 1)
        let epochB = OutputLifecycleEpoch(backendIdentity: backend1, outputNonce: 2)
        let epochC = OutputLifecycleEpoch(backendIdentity: backend2, outputNonce: 1)

        XCTAssertNil(store.snapshot(for: epochA))

        let infoA = PlaybackMediaInformation(sourceWidth: 1920, sourceHeight: 1080, scanMode: .progressive, sourceFrameRate: MediaRational(num: 60, den: 1))
        let preparedA = PlaybackPreparedMediaInformation(lifecycle: epochA, information: infoA)
        store.publish(preparedA)

        XCTAssertEqual(store.snapshot(for: epochA), preparedA)
        XCTAssertNil(store.snapshot(for: epochB), "Different outputNonce must not read prior lifecycle metadata")
        XCTAssertNil(store.snapshot(for: epochC), "Different backendGeneration must not read prior lifecycle metadata")

        let infoB = PlaybackMediaInformation(sourceWidth: 3840, sourceHeight: 2160, scanMode: .progressive, sourceFrameRate: MediaRational(num: 30, den: 1))
        let preparedB = PlaybackPreparedMediaInformation(lifecycle: epochB, information: infoB)
        store.publish(preparedB)

        XCTAssertNil(store.snapshot(for: epochA), "Publishing a successor lifecycle must supersede the prior snapshot")
        XCTAssertEqual(store.snapshot(for: epochB), preparedB)

        store.publish(nil)
        XCTAssertNil(store.snapshot(for: epochB))
    }

    // MARK: - Helpers

    private func withObservation(
        handler: @escaping @MainActor @Sendable (Bool, NativeHLSObservedEnd?) async -> Void,
        _ body: (SystemAVPlayerDriver, AVPlayerItem, NativeHLSObservation) async throws -> Void
    ) async throws {
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/tmp/vplayer-observation-\(UUID().uuidString).m3u8"))
        let observation = try NativeHLSObservation(item: item, driver: driver, handler: handler)
        var failure: (any Error)?
        do {
            try await body(driver, item, observation)
        } catch {
            failure = error
        }
        await observation.close()
        if let failure { throw failure }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        guard condition() else { throw HLSSourceError.deadline }
    }
}

private final class ObservationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false, enteredValue = false
    private var continuation: CheckedContinuation<Void, Never>?
    var entered: Bool { lock.withLock { enteredValue } }
    func wait() async {
        await withCheckedContinuation { pending in
            let immediate = lock.withLock { () -> Bool in
                enteredValue = true
                if open { return true }
                continuation = pending
                return false
            }
            if immediate { pending.resume() }
        }
    }
    func release() {
        let pending = lock.withLock { open = true; defer { continuation = nil }; return continuation }
        pending?.resume()
    }
}
