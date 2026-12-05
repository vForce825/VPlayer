// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CoreMedia
import Foundation
@testable import VPlayerPlayback

final class FakeAudioRenderer: AudioRenderer, @unchecked Sendable {
    struct Snapshot: Sendable {
        let operations: [String]
        let enqueuedFormatIDs: [AudioFormatID]
        let enqueuedPTS: [CMTime]
        let pendingPTS: [CMTime]
        let requestCount: Int
        let stopRequestCount: Int
        let observationStartCount: Int
        let observationStopCount: Int
        let readinessCheckCount: Int
        let maximumEnqueueCallDepth: Int
    }

    let identity: AudioRendererIdentity
    let mediaKind: AudioRendererMediaKind
    let canObserveConsumption: Bool

    private let lock = NSLock()
    private var ready = false
    private var sufficient = false
    private var maximumEnqueuesPerReadyCallback = Int.max
    private var enqueuesSinceReadyCallback = 0
    private var enqueueResults: [AudioRendererEnqueueResult] = []
    private var nextEnqueueError: (any Error)?
    private var readyHandler: (@Sendable () -> Void)?
    private var eventHandler: (@Sendable (AudioRendererEvent) -> Void)?
    private var operations: [String] = []
    private var enqueuedFormatIDs: [AudioFormatID] = []
    private var enqueuedPTS: [CMTime] = []
    private var pendingPTS: [CMTime] = []
    private var requestCount = 0
    private var stopRequestCount = 0
    private var observationStartCount = 0
    private var observationStopCount = 0
    private var readinessCheckCount = 0
    private var attached = false
    private var enqueueCallDepth = 0
    private var maximumEnqueueCallDepth = 0

    init(identity: UInt64, mediaKind: AudioRendererMediaKind, canObserveConsumption: Bool = true) {
        self.canObserveConsumption = canObserveConsumption
        self.identity = AudioRendererIdentity(rawValue: identity)
        self.mediaKind = mediaKind
    }

    var isReadyForMoreMediaData: Bool {
        withLock {
            readinessCheckCount += 1
            return ready && enqueuesSinceReadyCallback < maximumEnqueuesPerReadyCallback
        }
    }

    var hasSufficientMediaDataForReliablePlaybackStart: Bool {
        withLock { sufficient }
    }

    func configureReadiness(
        ready: Bool,
        sufficient: Bool = false,
        maximumEnqueuesPerCallback: Int = .max
    ) {
        withLock {
            self.ready = ready
            self.sufficient = sufficient
            maximumEnqueuesPerReadyCallback = maximumEnqueuesPerCallback
            enqueuesSinceReadyCallback = 0
        }
    }

    func configureEnqueueResults(_ results: [AudioRendererEnqueueResult]) {
        withLock { enqueueResults = results }
    }

    func configureNextEnqueueError(_ error: any Error) {
        withLock { nextEnqueueError = error }
    }

    var holdEnqueueCompletions = false
    private var heldEnqueues: [@Sendable (Result<AudioRendererEnqueueResult, any Error>) -> Void] = []
    var heldEnqueueCount: Int { withLock { heldEnqueues.count } }

    func enqueue(_ sampleBuffer: CMSampleBuffer,
        completion: @escaping @Sendable (Result<AudioRendererEnqueueResult, any Error>) -> Void) {
        withLock {
            enqueueCallDepth += 1
            maximumEnqueueCallDepth = max(maximumEnqueueCallDepth, enqueueCallDepth)
        }
        defer { withLock { enqueueCallDepth -= 1 } }
        if withLock({ holdEnqueueCompletions }) {
            withLock { heldEnqueues.append(completion) }
        } else {
            completion(Result { try enqueue(sampleBuffer) })
        }
    }

    func completeEnqueue(_ result: AudioRendererEnqueueResult) {
        let completion = withLock { heldEnqueues.isEmpty ? nil : heldEnqueues.removeFirst() }
        completion?(.success(result))
    }

    func failEnqueue(_ error: any Error) {
        let completion = withLock { heldEnqueues.isEmpty ? nil : heldEnqueues.removeFirst() }
        completion?(.failure(error))
    }

    func cancelPendingEnqueue() {}
    private(set) var finishedEnqueuingCount = 0
    func finishedEnqueuing() { withLock { finishedEnqueuingCount += 1 } }

    func enqueue(_ sampleBuffer: CMSampleBuffer) throws -> AudioRendererEnqueueResult {
        let formatID = CMSampleBufferGetFormatDescription(sampleBuffer)
            .map(CMFormatDescriptionGetMediaSubType) ?? 0
        return try withLock {
            guard attached else {
                throw PlaybackCoreError.audioRendererFailed("fake.not-attached")
            }
            let expectedPCM = mediaKind == .linearPCM
            guard (formatID == kAudioFormatLinearPCM) == expectedPCM else {
                throw PlaybackCoreError.audioRendererFailed("fake.mixed-media")
            }
            if let error = nextEnqueueError {
                nextEnqueueError = nil
                throw error
            }
            let scriptedResult = enqueueResults.isEmpty ? nil : enqueueResults.removeFirst()
            guard scriptedResult != .backpressured,
                  ready,
                  enqueuesSinceReadyCallback < maximumEnqueuesPerReadyCallback else {
                return .backpressured
            }
            operations.append("enqueue")
            enqueuedFormatIDs.append(formatID)
            enqueuedPTS.append(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            pendingPTS.append(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            enqueuesSinceReadyCallback += 1
            return scriptedResult ?? .accepted
        }
    }

    func flush() {
        withLock {
            operations.append("flush")
            pendingPTS.removeAll(keepingCapacity: true)
        }
    }

    func requestMediaDataWhenReady(_ handler: @escaping @Sendable () -> Void) {
        withLock {
            operations.append("request")
            requestCount += 1
            readyHandler = handler
        }
    }

    func stopRequestingMediaData() {
        withLock {
            operations.append("stopRequest")
            stopRequestCount += 1
            readyHandler = nil
        }
    }

    func startObserving(_ handler: @escaping @Sendable (AudioRendererEvent) -> Void) {
        withLock {
            operations.append("observe")
            observationStartCount += 1
            eventHandler = handler
        }
    }

    func stopObserving() {
        withLock {
            operations.append("stopObserve")
            observationStopCount += 1
            eventHandler = nil
        }
    }

    func fireReady() {
        let handler = withLock { () -> (@Sendable () -> Void)? in
            enqueuesSinceReadyCallback = 0
            return readyHandler
        }
        handler?()
    }

    func markAttached() {
        withLock { attached = true }
    }

    func emit(_ event: AudioRendererEvent) {
        let handler = withLock { () -> (@Sendable (AudioRendererEvent) -> Void)? in
            if case .automaticFlush = event {
                pendingPTS.removeAll(keepingCapacity: true)
            }
            return eventHandler
        }
        handler?(event)
    }

    func captureEventHandler() -> (@Sendable (AudioRendererEvent) -> Void)? {
        withLock { eventHandler }
    }

    func captureReadyHandler() -> (@Sendable () -> Void)? {
        withLock { readyHandler }
    }

    var snapshot: Snapshot {
        withLock {
            Snapshot(
                operations: operations,
                enqueuedFormatIDs: enqueuedFormatIDs,
                enqueuedPTS: enqueuedPTS,
                pendingPTS: pendingPTS,
                requestCount: requestCount,
                stopRequestCount: stopRequestCount,
                observationStartCount: observationStartCount,
                observationStopCount: observationStopCount,
                readinessCheckCount: readinessCheckCount,
                maximumEnqueueCallDepth: maximumEnqueueCallDepth
            )
        }
    }

    @discardableResult
    private func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

final class FakeAudioRendererFactory: AudioRendererFactory, @unchecked Sendable {
    var canObserveConsumption = true
    private let lock = NSLock()
    private var nextIdentity: UInt64 = 1
    private var renderers: [FakeAudioRenderer] = []
    private var createError: PlaybackCoreError?
    private var nextCreateErrors: [(AudioRendererMediaKind, PlaybackCoreError)] = []

    func makeRenderer(mediaKind: AudioRendererMediaKind) throws -> any AudioRenderer {
        lock.lock()
        defer { lock.unlock() }
        if let index = nextCreateErrors.firstIndex(where: { $0.0 == mediaKind }) {
            throw nextCreateErrors.remove(at: index).1
        }
        if let createError { throw createError }
        let renderer = FakeAudioRenderer(identity: nextIdentity, mediaKind: mediaKind,
            canObserveConsumption: canObserveConsumption)
        nextIdentity += 1
        renderers.append(renderer)
        return renderer
    }

    func configureCreateError(_ error: PlaybackCoreError?) {
        lock.withLock { createError = error }
    }

    func configureNextCreateError(
        _ error: PlaybackCoreError,
        for mediaKind: AudioRendererMediaKind
    ) {
        lock.withLock { nextCreateErrors.append((mediaKind, error)) }
    }

    var snapshot: [FakeAudioRenderer] {
        lock.lock()
        defer { lock.unlock() }
        return renderers
    }
}

final class FakeAudioSynchronizer: AudioRenderSynchronizing, @unchecked Sendable {
    struct Removal: @unchecked Sendable {
        let renderer: any AudioRenderer
        let time: CMTime
        let completion: @Sendable (Bool) -> Void
    }

    private let lock = NSLock()
    private var clockTime = CMTime.zero
    private var currentTimeReads = 0
    private var currentRate: Float = 0
    private var attached: [AudioRendererIdentity] = []
    private var operations: [String] = []
    private var rateChanges: [(Float, CMTime)] = []
    private var removals: [Removal] = []
    private var attachError: PlaybackCoreError?
    private var nextAttachError: PlaybackCoreError?

    func currentTime() -> CMTime {
        withLock {
            currentTimeReads += 1
            return clockTime
        }
    }
    var rate: Float { withLock { currentRate } }

    func setCurrentTime(_ value: CMTime) {
        withLock { clockTime = value }
    }

    func attach(_ renderer: any AudioRenderer) throws {
        try withLock {
            if let nextAttachError {
                self.nextAttachError = nil
                throw nextAttachError
            }
            if let attachError { throw attachError }
            operations.append("attach:\(renderer.identity.rawValue)")
            attached.append(renderer.identity)
        }
        (renderer as? FakeAudioRenderer)?.markAttached()
    }

    func configureAttachError(_ error: PlaybackCoreError?) {
        withLock { attachError = error }
    }

    func configureNextAttachError(_ error: PlaybackCoreError) {
        withLock { nextAttachError = error }
    }

    func remove(
        _ renderer: any AudioRenderer,
        at time: CMTime,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        withLock {
            operations.append("remove:\(renderer.identity.rawValue)")
            removals.append(Removal(renderer: renderer, time: time, completion: completion))
        }
    }

    func setRate(_ rate: Float, time: CMTime) {
        withLock {
            operations.append("rate:\(rate)")
            currentRate = rate
            clockTime = time
            rateChanges.append((rate, time))
        }
    }

    func completeRemoval(index: Int = 0, didRemove: Bool = true) {
        let completion = withLock { removals[index].completion }
        completion(didRemove)
    }

    func releaseRemoval(index: Int = 0) {
        withLock { removals.remove(at: index) }
    }

    var operationSnapshot: [String] { withLock { operations } }
    var attachedSnapshot: [AudioRendererIdentity] { withLock { attached } }
    var rateSnapshot: [(Float, CMTime)] { withLock { rateChanges } }
    var removalCount: Int { withLock { removals.count } }
    var currentTimeReadCount: Int { withLock { currentTimeReads } }

    @discardableResult
    private func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

final class FakeAudioRouteMonitor: AudioRouteMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (AudioOutputRouteSnapshot) -> Void)?
    private var startCount = 0
    private var stopCount = 0
    private var resampleCount = 0
    private var nextResampleSnapshot: AudioOutputRouteSnapshot?
    private let initialCategory: AudioOutputRouteCategory

    init(initialCategory: AudioOutputRouteCategory = .other) {
        self.initialCategory = initialCategory
    }

    func start(_ handler: @escaping @Sendable (AudioOutputRouteSnapshot) -> Void) {
        lock.lock()
        self.handler = handler
        startCount += 1
        lock.unlock()
        handler(AudioOutputRouteSnapshot(
            category: initialCategory,
            reason: .initial,
            revision: 0
        ))
    }

    func stop() {
        lock.lock()
        handler = nil
        stopCount += 1
        lock.unlock()
    }

    func emit(_ snapshot: AudioOutputRouteSnapshot) {
        lock.lock()
        let copied = handler
        lock.unlock()
        copied?(snapshot)
    }

    func setNextResampleSnapshot(_ snapshot: AudioOutputRouteSnapshot) {
        lock.withLock { nextResampleSnapshot = snapshot }
    }

    func resample(reason _: AudioRouteChangeReason) {
        let delivery = lock.withLock { () -> (
            (@Sendable (AudioOutputRouteSnapshot) -> Void)?,
            AudioOutputRouteSnapshot?
        ) in
            resampleCount += 1
            defer { nextResampleSnapshot = nil }
            return (handler, nextResampleSnapshot)
        }
        if let snapshot = delivery.1 { delivery.0?(snapshot) }
    }

    var resampleCountSnapshot: Int { lock.withLock { resampleCount } }
    var stopCountSnapshot: Int { lock.withLock { stopCount } }
}

final class FakeAudioFormatSupportChecker:
    SystemAudioDecodeCapabilityChecking,
    PCMOutputFormatValidating,
    @unchecked Sendable
{
    private let lock = NSLock()
    var compressedSupported = true
    var pcmSupported = true
    var requireRouteMatchingFormat = false
    private var checks: [(AudioRoute, AudioOutputCategory)] = []
    private var formatIDs: [AudioFormatID] = []

    func supportsDecoding(formatID: AudioFormatID) -> Bool {
        lock.withLock { compressedSupported }
    }

    func isValidPCMOutput(_ format: CMAudioFormatDescription) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        checks.append((.ffmpegPCM, .none))
        let formatID = CMFormatDescriptionGetMediaSubType(format)
        formatIDs.append(formatID)
        if requireRouteMatchingFormat {
            guard formatID == kAudioFormatLinearPCM else { return false }
        }
        return pcmSupported
    }

    var checkSnapshot: [(AudioRoute, AudioOutputCategory)] {
        lock.lock()
        defer { lock.unlock() }
        return checks
    }

    var formatIDSnapshot: [AudioFormatID] {
        lock.lock()
        defer { lock.unlock() }
        return formatIDs
    }
}

final class FakeCoreAudioDecodeCapabilityChecker:
    SystemAudioDecodeCapabilityChecking,
    @unchecked Sendable
{
    private let lock = NSLock()
    var supported = true
    private var formatIDs: [AudioFormatID] = []

    func supportsDecoding(formatID: AudioFormatID) -> Bool {
        lock.withLock {
            formatIDs.append(formatID)
            return supported
        }
    }

    var formatIDSnapshot: [AudioFormatID] {
        lock.withLock { formatIDs }
    }
}

final class FakePCMOutputFormatValidator: PCMOutputFormatValidating, @unchecked Sendable {
    private let lock = NSLock()
    var supported = true
    private var formatIDs: [AudioFormatID] = []

    func isValidPCMOutput(_ format: CMAudioFormatDescription) -> Bool {
        lock.withLock {
            formatIDs.append(CMFormatDescriptionGetMediaSubType(format))
            return supported
        }
    }

    var formatIDSnapshot: [AudioFormatID] {
        lock.withLock { formatIDs }
    }
}
