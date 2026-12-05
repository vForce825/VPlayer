// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Dispatch
import Foundation
import XCTest
@testable import VPlayerPlayback

final class FFmpegDemuxerAdmissionTests: XCTestCase, FFmpegDemuxerTestSupport {
    func testAdmittedDemuxWaitsBeforeSecondBorrowedCopyUntilLastAliasReleases() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let admission = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: 8,
            applicationLedger: ledger
        )
        let admissionProbe = DemuxAdmissionGateProbe(admission)
        let firstCallbackReturned = DispatchSemaphore(value: 0)
        let secondCallbackReturned = DispatchSemaphore(value: 0)
        let callbackReturnCount = DemuxTestCounter()
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1, 2])))
            callbackReturnCount.increment()
            firstCallbackReturned.signal()
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([3, 4])))
            callbackReturnCount.increment()
            secondCallbackReturned.signal()
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let retained = AdmittedDemuxEventRecorder()
        let firstOwnerReceived = DispatchSemaphore(value: 0)
        let terminal = expectation(description: "admitted demux terminal")
        let subject = FFmpegDemuxer(bridge: bridge, capacity: 4)

        try subject.start(url: try httpURL(), admission: admissionProbe) { envelope in
            if envelope.isTerminal { terminal.fulfill() }
            else {
                retained.append(envelope)
                firstOwnerReceived.signal()
            }
        }

        XCTAssertEqual(firstCallbackReturned.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(admissionProbe.waitUntilAttemptCount(2),
                      "producer must reach the real second admission gate")
        XCTAssertEqual(firstOwnerReceived.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(callbackReturnCount.value, 1,
                       "second borrowed callback cannot return through the occupied gate")
        retained.assertPacketData([Data([1, 2])])
        XCTAssertEqual(admission.usage, .init(count: 1, bytes: 2, cancelled: false))
        XCTAssertGreaterThan(ledger.chargedBytes, 2)

        retained.assertFirstPacketBorrowSupportsSmallDataSliceAndCOW()
        XCTAssertEqual(callbackReturnCount.value, 1)
        XCTAssertEqual(admission.usage.count, 1, "retained owner is the final alias")
        retained.removeFirstOwner()
        XCTAssertEqual(secondCallbackReturned.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(callbackReturnCount.value, 2)
        wait(for: [terminal], timeout: 2)
        retained.assertPacketData([Data([3, 4])])
        XCTAssertEqual(admission.usage.count, 1)
        retained.removeAll()
        XCTAssertEqual(admission.usage, .init(count: 0, bytes: 0, cancelled: false))
        XCTAssertEqual(ledger.chargedBytes, 0)
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
    }

    func testAdmittedDemuxCancelWakesDemandWaitAndReentrantSinkDeliversOneTerminal() throws {
        let admission = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: 8,
            applicationLedger: HLSDeliveryApplicationChargeLedger()
        )
        let secondCallbackEntered = DispatchSemaphore(value: 0)
        let producerReturned = DispatchSemaphore(value: 0)
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1])))
            secondCallbackEntered.signal()
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([2])))
            producerReturned.signal()
            handle.emitTerminal(VPFF_EVENT_CANCELLED)
            return 0
        }
        let retained = AdmittedDemuxEventRecorder()
        let events = DemuxLockedEventList()
        let terminal = expectation(description: "single cancellation terminal")
        let subject = FFmpegDemuxer(bridge: bridge)
        let cancelBox = DemuxerCancelBox(subject)
        try subject.start(url: try httpURL(), admission: admission) { envelope in
            if envelope.isTerminal {
                envelope.withBorrowedEvent(events.append)
                terminal.fulfill()
            } else {
                retained.append(envelope)
                cancelBox.cancel()
            }
        }

        XCTAssertEqual(secondCallbackEntered.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(producerReturned.wait(timeout: .now() + 2), .success)
        wait(for: [terminal], timeout: 2)
        XCTAssertEqual(events.snapshot.filter(\.isTerminal), [.cancelled])
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
        XCTAssertEqual(admission.usage.count, 1, "external alias owns the final charge")
        retained.removeAll()
        XCTAssertEqual(admission.usage.count, 0)
    }

    func testAdmittedDemuxRejectsOversizedBorrowedSpanBeforeApplicationReservation() throws {
        let scripts: [FakeFFmpegDemuxBridge.RunScript] = [
            { handle in handle.emitOversizedPacketSize(); return 0 },
            { handle in handle.emitOversizedTrackExtradata(); return 0 },
        ]
        for script in scripts {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let admission = HLSDataPlaneAdmission(
                capacity: 1,
                maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
                applicationLedger: ledger
            )
            let bridge = FakeFFmpegDemuxBridge(runScript: script)
            let terminal = expectation(description: "oversized terminal")
            let capture = AdmittedDemuxPayloadCapture()
            let subject = FFmpegDemuxer(bridge: bridge)

            try subject.start(url: try httpURL(), admission: admission) { envelope in
                envelope.withBorrowedEvent(capture.record)
                if envelope.isTerminal { terminal.fulfill() }
            }

            wait(for: [terminal], timeout: 2)
            XCTAssertEqual(
                capture.event,
                .failure(.demuxRead(FFmpegDemuxer.malformedEventErrorCode))
            )
            XCTAssertEqual(admission.usage, .init(count: 0, bytes: 0, cancelled: false))
            XCTAssertEqual(
                ledger.maximumChargedBytes,
                0,
                "invalid raw length must fail before reserve/copy"
            )
        }
    }

    func testAdmittedDemuxPermanentlyRejectsLegalPacketAboveAdmissionLimitBeforeCopy() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let admission = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: 1,
            applicationLedger: ledger
        )
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1, 2])))
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let events = DemuxLockedEventList()
        let unexpectedNonterminalCount = DemuxTestCounter()
        let terminal = expectation(description: "permanent admission failure")
        let subject = FFmpegDemuxer(bridge: bridge)

        try subject.start(url: try httpURL(), admission: admission) { envelope in
            if envelope.isTerminal {
                envelope.withBorrowedEvent(events.append)
                terminal.fulfill()
            } else {
                unexpectedNonterminalCount.increment()
            }
        }

        wait(for: [terminal], timeout: 2)
        XCTAssertEqual(
            events.snapshot,
            [.failure(.demuxRead(FFmpegDemuxer.oversizedValueErrorCode))],
            "permanent admission rejection must win over the later native EOS"
        )
        XCTAssertEqual(bridge.handle?.cancelCount, 1)
        XCTAssertEqual(unexpectedNonterminalCount.value, 0,
                       "failure-path test must not retain a naked media payload")
        XCTAssertEqual(admission.usage, .init(count: 0, bytes: 0, cancelled: false))
        XCTAssertEqual(ledger.maximumChargedBytes, 0,
                       "permanent rejection must precede copy and reservation")
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
    }

    func testExternallyCancelledAdmissionConvergesDemuxToSingleCancelledTerminal() throws {
        let admission = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: 8,
            applicationLedger: HLSDeliveryApplicationChargeLedger()
        )
        admission.cancel()
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1, 2])))
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let events = DemuxLockedEventList()
        let unexpectedNonterminalCount = DemuxTestCounter()
        let terminal = expectation(description: "external admission cancellation")
        let subject = FFmpegDemuxer(bridge: bridge)

        try subject.start(url: try httpURL(), admission: admission) { envelope in
            if envelope.isTerminal {
                envelope.withBorrowedEvent(events.append)
                terminal.fulfill()
            } else {
                unexpectedNonterminalCount.increment()
            }
        }

        wait(for: [terminal], timeout: 2)
        XCTAssertEqual(events.snapshot, [.cancelled])
        XCTAssertEqual(unexpectedNonterminalCount.value, 0)
        XCTAssertEqual(bridge.handle?.cancelCount, 1)
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
    }

    func testAdmittedTrackExtradataStayInBorrowScopeUntilOwnerReleases() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let admission = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: 32,
            applicationLedger: ledger
        )
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitTracks(
                video: .h264(extradata: Data([1, 2, 3])),
                audio: .aac(extradata: Data([4, 5]))
            )
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let terminal = expectation(description: "track terminal")
        let retained = AdmittedDemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge)

        try subject.start(url: try httpURL(), admission: admission) { envelope in
            if envelope.isTerminal { terminal.fulfill() }
            else { retained.append(envelope) }
        }

        wait(for: [terminal], timeout: 2)
        retained.assertFirstTrackExtradata(video: Data([1, 2, 3]), audio: Data([4, 5]))
        XCTAssertEqual(admission.usage.count, 1)
        retained.removeAll()
        XCTAssertEqual(admission.usage.count, 0)
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testAdmittedEmptyPacketRemainsBorrowedUntilOwnerReleaseAndChargesTailPeak() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let admission = HLSDataPlaneAdmission(
            capacity: 1,
            maximumBytes: 1,
            applicationLedger: ledger
        )
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data()))
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let terminal = expectation(description: "empty packet terminal")
        let retained = AdmittedDemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge)

        try subject.start(url: try httpURL(), admission: admission) { envelope in
            if envelope.isTerminal { terminal.fulfill() }
            else { retained.append(envelope) }
        }

        wait(for: [terminal], timeout: 2)
        retained.assertFirstPacketData(Data())
        XCTAssertEqual(admission.usage.count, 1, "zero-byte work still has an owner")
        XCTAssertGreaterThan(ledger.maximumChargedBytes, 0, "tail/envelope peak is still charged")
        retained.removeAll()
        XCTAssertEqual(admission.usage.count, 0)
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testCapacityFourBlocksFifthProducerUntilOneEventIsConsumed() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.demux.blocked-drain")
        let unblockDrain = DispatchSemaphore(value: 0)
        let drainBlocked = expectation(description: "executor blocked")
        executor.submit {
            drainBlocked.fulfill()
            unblockDrain.wait()
        }
        wait(for: [drainBlocked], timeout: 2)

        let fifthAttempted = DispatchSemaphore(value: 0)
        let fifthCompleted = DispatchSemaphore(value: 0)
        let bridge = FakeFFmpegDemuxBridge { handle in
            for index in 0..<4 {
                handle.emitPacket(.init(streamIndex: Int32(index), codec: VPFF_CODEC_H264, data: Data([UInt8(index)])))
            }
            fifthAttempted.signal()
            handle.emitPacket(.init(streamIndex: 4, codec: VPFF_CODEC_H264, data: Data([4])))
            fifthCompleted.signal()
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge, executor: executor, capacity: 4)
        try subject.start(url: try httpURL(), sink: recorder.record)

        XCTAssertEqual(fifthAttempted.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(fifthCompleted.wait(timeout: .now() + 0.05), .timedOut)
        unblockDrain.signal()
        XCTAssertEqual(fifthCompleted.wait(timeout: .now() + 2), .success)
        let events = recorder.waitForTerminal()
        XCTAssertEqual(events.compactMap(\.packet).count, 5)
        XCTAssertEqual(events.last, .endOfStream)
    }

    func testAggregateByteBudgetBlocksProducerBeforeEventCapacityIsReached() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.demux.byte-budget")
        let unblockDrain = DispatchSemaphore(value: 0)
        let drainBlocked = expectation(description: "byte-budget drain blocked")
        executor.submit {
            drainBlocked.fulfill()
            unblockDrain.wait()
        }
        wait(for: [drainBlocked], timeout: 2)

        let secondAttempted = DispatchSemaphore(value: 0)
        let secondCompleted = DispatchSemaphore(value: 0)
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1, 2])))
            secondAttempted.signal()
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([3, 4])))
            secondCompleted.signal()
            handle.emitTerminal(VPFF_EVENT_END)
            return 0
        }
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(
            bridge: bridge,
            executor: executor,
            capacity: 4,
            maximumQueuedBytes: 3
        )
        try subject.start(url: try httpURL(), sink: recorder.record)

        XCTAssertEqual(secondAttempted.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(secondCompleted.wait(timeout: .now() + 0.05), .timedOut)
        unblockDrain.signal()
        XCTAssertEqual(secondCompleted.wait(timeout: .now() + 2), .success)
        let events = recorder.waitForTerminal()
        XCTAssertEqual(events.compactMap(\.packet).map(\.data), [Data([1, 2]), Data([3, 4])])
        XCTAssertEqual(events.last, .endOfStream)
    }

    func testLargeReadyQueueYieldsToDecoderAndRendererCallbacksBeforeTerminal() throws {
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.demux.fairness")
        let releaseExecutor = DispatchSemaphore(value: 0)
        let executorBlocked = expectation(description: "fairness executor blocked")
        executor.submit {
            executorBlocked.fulfill()
            releaseExecutor.wait()
        }
        wait(for: [executorBlocked], timeout: 2)

        let producerFinished = DispatchSemaphore(value: 0)
        let bridge = FakeFFmpegDemuxBridge { handle in
            for index in 0..<64 {
                handle.emitPacket(.init(
                    streamIndex: Int32(index),
                    codec: VPFF_CODEC_H264,
                    data: Data([UInt8(index)])
                ))
            }
            handle.emitTerminal(VPFF_EVENT_END)
            producerFinished.signal()
            return 0
        }
        let events = DemuxLockedEventList()
        let callbackObservation = DemuxLockedOptionalInt()
        let terminal = expectation(description: "fairness terminal")
        let subject = FFmpegDemuxer(bridge: bridge, executor: executor)
        try subject.start(url: try httpURL()) { event in
            events.append(event)
            if events.snapshot.count == 1 {
                executor.submit {
                    callbackObservation.store(events.snapshot.count)
                }
            }
            if event.isTerminal { terminal.fulfill() }
        }

        XCTAssertEqual(producerFinished.wait(timeout: .now() + 2), .success)
        releaseExecutor.signal()
        wait(for: [terminal], timeout: 5)
        let drained = expectation(description: "fairness callbacks drained")
        executor.submit { drained.fulfill() }
        wait(for: [drained], timeout: 2)

        let observedCount = try XCTUnwrap(callbackObservation.value)
        XCTAssertGreaterThan(observedCount, 0)
        XCTAssertLessThan(observedCount, 65, "media drain must yield before the terminal")
    }

    func testSingleEventLargerThanInjectedByteBudgetFailsInsteadOfWaitingForever() throws {
        let bridge = FakeFFmpegDemuxBridge { handle in
            handle.emitPacket(.init(codec: VPFF_CODEC_H264, data: Data([1, 2, 3, 4])))
            return 0
        }
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(
            bridge: bridge,
            capacity: 4,
            maximumQueuedBytes: 3
        )

        try subject.start(url: try httpURL(), sink: recorder.record)

        XCTAssertEqual(
            recorder.waitForTerminal().last,
            .failure(.demuxRead(FFmpegDemuxer.oversizedValueErrorCode))
        )
        XCTAssertEqual(waitForDestroy(bridge.handle), 1)
        XCTAssertEqual(bridge.handle?.cancelCount, 1)
    }
}
