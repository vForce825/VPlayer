// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFAudio
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class ControlEventRingBufferTests: XCTestCase {
    func testPipelineNativePayloadRoundTripsEveryErrorCaseAndRebindsBetweenDifferentTypes() {
        let diagnostic = ErrorDiagnosticSnapshot(typeName: "storage", message: "原始诊断📺")
        var errors: [PlaybackCoreError] = [
            .networkTimeout, .unsupportedVideoCodec, .unsupportedAudioCodec,
            .hardwareDecoderUnavailable, .videoDecoderTransitionTimeout, .renderTextureMapping,
            .cancelled, .controlEventCapacityExceeded, .outputActivationRejected,
            .backendPublicationReplacementRejected,
            .unexpected(stage: "", diagnostic: diagnostic),
            .unexpected(stage: "阶段📺", diagnostic: diagnostic),
            .videoDecoderFailure(.softwareDecoder), .videoDecoderFailure(.backpressureTimeout),
            .videoDecoderFailure(.unexpected(diagnostic))
        ]
        let strings = ["", "ASCII", String(repeating: "长文本📺", count: 100),
            NSString(string: "Foundation 字符串").description]
        for value in strings {
            errors += [.unsupportedProtocol(value), .videoSampleBuffer(value),
                .videoRendererFailed(value), .audioRendererFailed(value), .metalCommand(value)]
            for optional: String? in [nil, "", "诊断📺"] {
                for retry: PlaybackRetryDisposition in [.retrySameRequest, .chooseAnotherChannel, .doNotRetry] {
                    errors.append(.presented(.init(code: value, userMessage: value,
                        diagnosticCode: optional, retryDisposition: retry)))
                }
            }
        }
        let kinds: [FFmpegFailureKind] = [.open, .read, .timeout, .unsupportedVideo, .unsupportedAudio]
        let stages: [FFmpegFailureStage] = [.unspecified, .validation, .open, .streamInfo, .selection,
            .bsfInit, .read, .bsfSend, .bsfReceive]
        for status: Int32 in [.min, 0, .max] {
            errors += [.demuxOpen(status), .demuxRead(status), .videoFormatDescription(status),
                .videoDecode(status), .audioFormatDescription(status), .audioFallbackDecode(status),
                .videoDecoderFailure(.sessionCreate(status)), .videoDecoderFailure(.badData(status)),
                .videoDecoderFailure(.malfunction(status))]
            for kind in kinds {
                for stage in stages { errors.append(.ffmpegFailure(kind: kind, stage: stage, status: status)) }
            }
        }
        let slot = ControlNativePayloadSlot()
        for error in errors {
            let event = PlaybackPipelineEvent.failed(error)
            slot.initialize(event)
            XCTAssertEqual(slot.move(), event)
            XCTAssertEqual(slot.tag.pointee, PlaybackPipelineEventStorage.emptyTag)
            // Rebind the same address from nontrivial payload to scalar and back.
            slot.initialize(.ready(readinessCycle: .max))
            XCTAssertEqual(slot.move(), .ready(readinessCycle: .max))
            slot.initialize(event)
            slot.clear()
            slot.clear() // Empty clearing must neither release again nor read stale bytes.
            slot.initialize(.stopped)
            XCTAssertEqual(slot.move(), .stopped)
        }
    }

    func testPipelineAirPlayOutputMetadataFitsAndRoundTripsInExistingFixedSlot() {
        XCTAssertEqual(PlaybackPipelineEventStorage.payloadStride, 48)
        XCTAssertLessThanOrEqual(MemoryLayout<PlaybackPipelineEventStorage.MediaPayload>.stride, 48)
        let slot = ControlNativePayloadSlot()
        let modes: [PlaybackAirPlayOutputMode] = [.passthrough, .remux, .audioTranscode, .videoTranscode, .mixedTranscode]
        for mode in modes {
            let video = PlaybackMediaInformation(width: 1_920, height: 1_080, scanMode: .progressive,
                sourceFrameRate: .init(num: 25, den: 1), outputFrameRate: 25, isSmoothMotionEnhanced: false)
                .withAirPlayOutputMode(mode).withSourceRouting(category: .hlsMedia, transport: .generated)
            for information in [video, PlaybackMediaInformation(audioOnlyAirPlayOutputMode: mode)] {
                for generation: MediaGeneration? in [nil, .init(rawValue: 0), .init(rawValue: .max)] {
                    let event = PlaybackPipelineEvent.mediaInformation(information, generation: generation)
                    slot.initialize(event)
                    XCTAssertEqual(slot.move(), event)
                }
            }
        }
    }

    func testPipelineNativeMediaPayloadPreservesAllOptionalAndFloatingPointBits() {
        let slot = ControlNativePayloadSlot()
        for cycle: UInt64 in [0, .max] {
            for phase: PlaybackPipelinePhase in [.buffering, .recovering] {
                let event = PlaybackPipelineEvent.phase(phase, readinessCycle: cycle)
                slot.initialize(event)
                XCTAssertEqual(slot.move(), event)
            }
        }
        let outputs: [Double?] = [nil, 0, -Double.zero, .infinity, -.infinity,
            Double(bitPattern: 0x7ff8_0000_0000_0042), Double(bitPattern: 0xfff8_0000_0000_0099)]
        let generations: [MediaGeneration?] = [nil, .init(rawValue: 0), .init(rawValue: .max)]
        for generation in generations {
            slot.initialize(.mediaInformation(nil, generation: generation))
            XCTAssertEqual(slot.move(), .mediaInformation(nil, generation: generation))
            for output in outputs {
                for scan: PlaybackScanMode in [.progressive, .interlaced] {
                    for enhanced in [false, true] {
                        let information = PlaybackMediaInformation(width: .min, height: .max, scanMode: scan,
                            sourceFrameRate: enhanced ? .init(num: .max, den: 1) : nil,
                            outputFrameRate: output, isSmoothMotionEnhanced: enhanced)
                        slot.initialize(.mediaInformation(information, generation: generation))
                        guard case .mediaInformation(let actual, let actualGeneration) = slot.move() else {
                            XCTFail("Media event kind changed"); return
                        }
                        XCTAssertEqual(actualGeneration, generation)
                        XCTAssertEqual(actual?.width, information.width)
                        XCTAssertEqual(actual?.height, information.height)
                        XCTAssertEqual(actual?.scanMode, information.scanMode)
                        XCTAssertEqual(actual?.sourceFrameRate, information.sourceFrameRate)
                        XCTAssertEqual(actual?.outputFrameRate?.bitPattern, output?.bitPattern)
                        XCTAssertEqual(actual?.isSmoothMotionEnhanced, enhanced)
                        XCTAssertEqual(slot.tag.pointee, PlaybackPipelineEventStorage.emptyTag)
                    }
                }
            }
        }
    }

    func testPipelineNativeBackendPayloadPreservesScopeAndReleasesItsChargedOwnerAfterMove() throws {
        let fixture = try OutputGraphFixture()
        let prepare = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(fixture.registry.claimStart(prepare))
        XCTAssertTrue(fixture.registry.completeOutputPrepare(prepare))
        let ticket = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.prepareTicket)
        let scope = PlaybackBackendPrepareFailureScope(ticket: ticket)
        let application = HLSDeliveryApplicationChargeLedger()
        let ledger = PlaybackResourceContextLedger(applicationLedger: application)
        let slot = ControlNativePayloadSlot()
        let ownerProbe = try autoreleasepool { () throws -> ControlWeakObjectProbe in
            let owner = try HLSRuntimeFailureMetadataOwner.reserve(in: ledger)
            let diagnostic = ErrorDiagnosticSnapshot(typeName: "backend", message: "failure📺")
            slot.initialize(.backendFailed(diagnostic, prepareScope: scope, metadataOwner: owner))
            return ControlWeakObjectProbe(owner)
        }
        XCTAssertNotNil(ownerProbe.value)
        XCTAssertEqual(ledger.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
        autoreleasepool {
            let event = slot.move()
            guard case .backendFailed(let diagnostic, let actualScope, let owner) = event else {
                XCTFail("Backend payload kind changed"); return
            }
            XCTAssertEqual(diagnostic, ErrorDiagnosticSnapshot(typeName: "backend", message: "failure📺"))
            XCTAssertTrue(actualScope.matches(ticket))
            XCTAssertTrue(owner === ownerProbe.value)
            slot.clear()
            XCTAssertNotNil(ownerProbe.value, "Moved event owns its metadata until the last alias disappears")
            withExtendedLifetime(event) {}
        }
        XCTAssertNil(ownerProbe.value)
        XCTAssertEqual(ledger.chargedBytes, 0)
        XCTAssertEqual(application.chargedBytes, 0)
        for clearExplicitly in [false, true] {
            var pending: ControlNativePayloadSlot? = ControlNativePayloadSlot()
            let ownerProbe = try autoreleasepool { () throws -> ControlWeakObjectProbe in
                let owner = try HLSRuntimeFailureMetadataOwner.reserve(in: ledger)
                pending?.initialize(.backendFailed(ErrorDiagnosticSnapshot(typeName: "clear", message: "owner"),
                    prepareScope: scope, metadataOwner: owner))
                return ControlWeakObjectProbe(owner)
            }
            XCTAssertNotNil(ownerProbe.value)
            if clearExplicitly {
                pending?.clear()
                XCTAssertNil(ownerProbe.value)
                pending?.clear()
            }
            pending = nil
            XCTAssertNil(ownerProbe.value)
            XCTAssertEqual(ledger.chargedBytes, 0)
            XCTAssertEqual(application.chargedBytes, 0)
        }
    }

    func testPipelineNativePayloadClearAndDeinitReleaseEachDiagnosticExactlyOnce() throws {
        let fixture = try OutputGraphFixture()
        let prepare = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(fixture.registry.claimStart(prepare))
        XCTAssertTrue(fixture.registry.completeOutputPrepare(prepare))
        let ticket = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.prepareTicket)
        let scope = PlaybackBackendPrepareFailureScope(ticket: ticket)
        let application = HLSDeliveryApplicationChargeLedger()
        let ledger = PlaybackResourceContextLedger(applicationLedger: application)
        for nestedDecoder in [false, true] {
            for clearExplicitly in [false, true] {
                var slot: ControlNativePayloadSlot? = ControlNativePayloadSlot()
                let diagnostic = ErrorDiagnosticSnapshot(typeName: "release", message: "owned")
                slot?.initialize(nestedDecoder ? .failed(.videoDecoderFailure(.unexpected(diagnostic))) :
                    .failed(.unexpected(stage: "release", diagnostic: diagnostic)))
                if clearExplicitly {
                    slot?.clear()
                    XCTAssertEqual(slot?.tag.pointee, PlaybackPipelineEventStorage.emptyTag)
                    slot?.clear()
                }
                slot = nil

                var ownedSlot: ControlNativePayloadSlot? = ControlNativePayloadSlot()
                let ownerProbe = try autoreleasepool { () throws -> ControlWeakObjectProbe in
                    let owner = try HLSRuntimeFailureMetadataOwner.reserve(in: ledger)
                    ownedSlot?.initialize(.backendFailed(diagnostic, prepareScope: scope, metadataOwner: owner))
                    return ControlWeakObjectProbe(owner)
                }
                XCTAssertNotNil(ownerProbe.value)
                XCTAssertEqual(ledger.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
                if clearExplicitly {
                    ownedSlot?.clear()
                    XCTAssertNil(ownerProbe.value)
                    XCTAssertEqual(ledger.chargedBytes, 0)
                    ownedSlot?.clear()
                }
                ownedSlot = nil
                XCTAssertNil(ownerProbe.value)
                XCTAssertEqual(ledger.chargedBytes, 0)
                XCTAssertEqual(application.chargedBytes, 0)
            }
        }
    }

    func testPipelinePayloadRingWrapsThirtyOneToZeroWithMixedNativeTypesInFIFOOrder() async throws {
        let identity = PlaybackRunIdentity(sessionID: 102, requestID: UUID())
        let first = ControlOperationGate()
        let middle = ControlOperationGate()
        let lapBoundary = ControlOperationGate()
        let secondMiddle = ControlOperationGate()
        let observed = PlaybackStreamRecorder<PlaybackPipelineEvent>()
        let delivered = expectation(description: "64 events fill two rotated physical ring laps")
        delivered.expectedFulfillmentCount = 64
        let events = (0..<64).map { index -> PlaybackPipelineEvent in
            let physicalSlot = index % 32
            let lap = index / 32
            // Rotate the native type on lap two: all32 physical slots must rebind.
            if (physicalSlot + lap).isMultiple(of: 2) {
                return .failed(.presented(.init(code: "\(index)", userMessage: "长消息📺\(index)",
                    diagnosticCode: index.isMultiple(of: 3) ? nil : "", retryDisposition: .doNotRetry)))
            }
            return .mediaInformation(nil, generation: .init(rawValue: UInt64.max - UInt64(index)))
        }
        let relay = PlaybackSessionEventRelay(identity: identity) { actualIdentity, event in
            XCTAssertEqual(actualIdentity, identity)
            observed.append(event)
            if event == events[0] { await first.enter() }
            if event == events[15] { await middle.enter() }
            if event == events[31] { await lapBoundary.enter() }
            if event == events[47] { await secondMiddle.enter() }
            delivered.fulfill()
        }
        try bindOwnedRelayForTesting(.pipeline(relay), identity: identity)
        relay.send(events[0])
        await first.waitUntilEntered()
        for event in events[1..<32] { relay.send(event) }
        await first.release()
        await middle.waitUntilEntered()
        for event in events[32..<47] { relay.send(event) }
        await middle.release()
        await lapBoundary.waitUntilEntered()
        // Keep the queue nonempty, so the index cannot reset before wrapping31→0.
        for event in events[47..<63] { relay.send(event) }
        await lapBoundary.release()
        await secondMiddle.waitUntilEntered()
        relay.send(events[63])
        await secondMiddle.release()
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(observed.snapshot, events)
        relay.deactivate()
    }

    func testPipelinePayloadOverflowClearsAllReferencesDuringConcurrentProducers() async throws {
        let identity = PlaybackRunIdentity(sessionID: 103, requestID: UUID())
        let gate = ControlOperationGate()
        let failed = expectation(description: "Concurrent overflow yields one terminal")
        failed.assertForOverFulfill = true
        let relay = PlaybackSessionEventRelay(identity: identity) { _, event in
            if event == .ready(readinessCycle: 0) { await gate.enter() }
            if event == .failed(.controlEventCapacityExceeded) { failed.fulfill() }
        }
        try bindOwnedRelayForTesting(.pipeline(relay), identity: identity)
        relay.send(.ready(readinessCycle: 0))
        await gate.waitUntilEntered()
        let fixture = try OutputGraphFixture()
        let prepare = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(fixture.registry.claimStart(prepare))
        XCTAssertTrue(fixture.registry.completeOutputPrepare(prepare))
        let ticket = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.prepareTicket)
        let scope = PlaybackBackendPrepareFailureScope(ticket: ticket)
        let application = HLSDeliveryApplicationChargeLedger()
        let primaryLedger = PlaybackResourceContextLedger(applicationLedger: application)
        let secondaryLedger = PlaybackResourceContextLedger(applicationLedger: application)
        let probes = try autoreleasepool { () throws -> [ControlWeakObjectProbe] in
            try (1...31).map { index in
                let ledger = index <= 16 ? primaryLedger : secondaryLedger
                let owner = try HLSRuntimeFailureMetadataOwner.reserve(in: ledger)
                let diagnostic = ErrorDiagnosticSnapshot(typeName: "overflow", message: "\(index)")
                relay.send(.backendFailed(diagnostic, prepareScope: scope, metadataOwner: owner))
                return ControlWeakObjectProbe(owner)
            }
        }
        XCTAssertTrue(probes.allSatisfy { $0.value != nil })
        XCTAssertEqual(application.chargedBytes, 31 * HLSRuntimeFailureMetadataOwner.reservationBytes)
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            relay.send(.failed(.presented(.init(code: "\(index)", userMessage: "并发📺"))))
        }
        XCTAssertTrue(probes.allSatisfy { $0.value == nil }, "Overflow must clear every initialized reference payload")
        XCTAssertEqual(application.chargedBytes, 0)
        await gate.release()
        await fulfillment(of: [failed], timeout: 3)
        relay.deactivate()
    }


    func testPipelineTypedRingDeliversAllThirtyTwoLargeFailurePayloadsInFIFOOrder() async throws {
        let identity = PlaybackRunIdentity(sessionID: 99, requestID: UUID())
        let gate = ControlOperationGate()
        let observed = PlaybackStreamRecorder<PlaybackPipelineEvent>()
        let delivered = expectation(description: "All 32 original event payloads delivered")
        delivered.expectedFulfillmentCount = 32
        let events = (0..<32).map { index in
            PlaybackPipelineEvent.failed(.presented(.init(code: index == 0 ? "" : "代码-\(index)",
                userMessage: index.isMultiple(of: 2) ? String(repeating: "📺", count: 64) + "-\(index)" : "failure-\(index)",
                diagnosticCode: index % 3 == 0 ? nil : (index % 3 == 1 ? "" : "诊断-\(index)"),
                retryDisposition: index % 3 == 0 ? .retrySameRequest :
                    (index % 3 == 1 ? .chooseAnotherChannel : .doNotRetry))))
        }
        let relay = PlaybackSessionEventRelay(identity: identity) { run, event in
            XCTAssertEqual(run, identity)
            observed.append(event)
            if event == events[0] { await gate.enter() }
            delivered.fulfill()
        }
        try bindOwnedRelayForTesting(.pipeline(relay), identity: identity)
        relay.send(events[0])
        await gate.waitUntilEntered()
        for event in events.dropFirst() { relay.send(event) }
        await gate.release()
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(observed.snapshot, events)
        relay.deactivate()
    }

    func testPipelinePayloadRingPreservesOptionalMediaAndFullWidthGenerationsAcrossAllSlots() async throws {
        let identity = PlaybackRunIdentity(sessionID: 101, requestID: UUID())
        let gate = ControlOperationGate()
        let observed = PlaybackStreamRecorder<PlaybackPipelineEvent>()
        let delivered = expectation(description: "All media bit patterns delivered")
        delivered.expectedFulfillmentCount = 32
        var expected = (0..<32).map { PlaybackPipelineEvent.ready(readinessCycle: UInt64($0)) }
        expected[0] = .ready(readinessCycle: .max)
        expected[14] = .mediaInformation(nil, generation: nil)
        expected[15] = .mediaInformation(nil, generation: .init(rawValue: 0))
        expected[16] = .mediaInformation(nil, generation: .init(rawValue: .max))
        func information(_ output: Double?) -> PlaybackMediaInformation {
            .init(width: .min, height: .max, scanMode: .interlaced,
                sourceFrameRate: .init(num: .max, den: 1), outputFrameRate: output,
                isSmoothMotionEnhanced: true)
        }
        expected[17] = .mediaInformation(information(nil), generation: .init(rawValue: 0))
        expected[18] = .mediaInformation(information(0), generation: nil)
        expected[30] = .mediaInformation(information(-Double.zero), generation: .init(rawValue: .max))
        expected[31] = .mediaInformation(information(Double(bitPattern: 0x7ff8_0000_0000_0042)), generation: nil)
        let relay = PlaybackSessionEventRelay(identity: identity) { _, event in
            observed.append(event)
            if event == .ready(readinessCycle: .max) { await gate.enter() }
            delivered.fulfill()
        }
        try bindOwnedRelayForTesting(.pipeline(relay), identity: identity)
        relay.send(expected[0])
        await gate.waitUntilEntered()
        for event in expected.dropFirst() { relay.send(event) }
        await gate.release()
        await fulfillment(of: [delivered], timeout: 3)
        let actual = observed.snapshot
        XCTAssertEqual(actual.count, expected.count)
        for (actualEvent, expectedEvent) in zip(actual, expected) {
            if case .mediaInformation(let actualInfo, let actualGeneration) = actualEvent,
               case .mediaInformation(let expectedInfo, let expectedGeneration) = expectedEvent {
                XCTAssertEqual(actualGeneration, expectedGeneration)
                XCTAssertEqual(actualInfo?.width, expectedInfo?.width)
                XCTAssertEqual(actualInfo?.height, expectedInfo?.height)
                XCTAssertEqual(actualInfo?.scanMode, expectedInfo?.scanMode)
                XCTAssertEqual(actualInfo?.sourceFrameRate, expectedInfo?.sourceFrameRate)
                XCTAssertEqual(actualInfo?.outputFrameRate?.bitPattern, expectedInfo?.outputFrameRate?.bitPattern)
                XCTAssertEqual(actualInfo?.isSmoothMotionEnhanced, expectedInfo?.isSmoothMotionEnhanced)
            } else {
                XCTAssertEqual(actualEvent, expectedEvent)
            }
        }
        relay.deactivate()
    }

    func testPipelinePayloadRingReleasesQueuedReferencesAndDeinitializesAfterJoin() async throws {
        let identity = PlaybackRunIdentity(sessionID: 100, requestID: UUID())
        let gate = ControlOperationGate()
        let relay = PlaybackSessionEventRelay(identity: identity) { _, _ in await gate.enter() }
        let weakRelay = ControlWeakObjectProbe(relay)
        // XCTest runs teardown blocks in reverse order: the owned-record teardown
        // registered below must physically join and release before this check.
        addTeardownBlock { XCTAssertNil(weakRelay.value, "Relay deinit must run after the original drain joins") }
        try bindOwnedRelayForTesting(.pipeline(relay), identity: identity)
        relay.send(.ready(readinessCycle: 0))
        await gate.waitUntilEntered()
        let fixture = try OutputGraphFixture()
        let prepare = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(fixture.registry.claimStart(prepare))
        XCTAssertTrue(fixture.registry.completeOutputPrepare(prepare))
        let ticket = try XCTUnwrap(fixture.registry.outputResourceContextSnapshot()?.prepareTicket)
        let scope = PlaybackBackendPrepareFailureScope(ticket: ticket)
        let application = HLSDeliveryApplicationChargeLedger()
        let ledger = PlaybackResourceContextLedger(applicationLedger: application)
        let retained = try autoreleasepool { () throws -> [ControlWeakObjectProbe] in
            var retained: [ControlWeakObjectProbe] = []
            for index in 1...31 {
                if index == 15 || index == 16 || index == 31 {
                    let owner = try HLSRuntimeFailureMetadataOwner.reserve(in: ledger)
                    let diagnostic = ErrorDiagnosticSnapshot(typeName: "split-ring", message: "slot-\(index)")
                    retained.append(ControlWeakObjectProbe(owner))
                    relay.send(.backendFailed(diagnostic, prepareScope: scope, metadataOwner: owner))
                } else {
                    relay.send(.ready(readinessCycle: UInt64(index)))
                }
            }
            return retained
        }
        XCTAssertEqual(retained.count, 3)
        XCTAssertTrue(retained.allSatisfy { $0.value != nil }, "Queued slots must own their unchanged payloads")
        XCTAssertEqual(ledger.chargedBytes, 3 * HLSRuntimeFailureMetadataOwner.reservationBytes)
        relay.deactivate()
        XCTAssertTrue(retained.allSatisfy { $0.value == nil },
            "Clearing slots 15, 16, 31 must release references throughout the payload slab")
        XCTAssertEqual(ledger.chargedBytes, 0)
        XCTAssertEqual(application.chargedBytes, 0)
        await gate.release()
    }


    private func settle(_ condition: () async -> Bool) async {
        for _ in 0..<5_000 {
            if await condition() { return }
            await Task.yield()
        }
    }
}
