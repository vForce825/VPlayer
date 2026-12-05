// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

final class FFmpegVideoParserNativeTests: XCTestCase, VideoAssemblerTestSupport {
    func testLiveNativeParserCopiesSynchronousCallbacksAndRoundTripsTimestampPresence() throws {
        let descriptor = try XCTUnwrap(AssemblerTestFixtures.videoTracks().video)
        var received: [FFmpegParsedFrame] = []
        let handle = try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            receiver: { received.append($0) }
        )
        var firstInput = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true,
            nal: Data([0x65, 0x88, 0x84])
        )
        var secondInput = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false,
            nal: Data([0x41, 0x9A, 0x22])
        )

        try handle.push(firstInput, pts: -90_000, dts: nil, duration: nil)
        firstInput.resetBytes(in: firstInput.indices)
        try handle.push(secondInput, pts: nil, dts: nil, duration: nil)
        XCTAssertEqual(received.count, 1, "the second push must synchronously emit the first AU")
        let copiedBeforeNativeReuse = try XCTUnwrap(received.first).withBorrowedBytes(copiedData)
        secondInput.resetBytes(in: secondInput.indices)
        try handle.drain()

        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received.map(\.pts), [-90_000, nil])
        XCTAssertEqual(received.map(\.dts), [nil, nil])
        let firstCopiedBytes = received[0].withBorrowedBytes(copiedData)
        XCTAssertEqual(firstCopiedBytes, copiedBeforeNativeReuse)
        XCTAssertFalse(firstCopiedBytes.allSatisfy { $0 == 0 })

        let collisionHandle = try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            receiver: { _ in }
        )
        XCTAssertThrowsError(try collisionHandle.push(
            AssemblerTestFixtures.h264ParserAccessUnit(
                includeParameterSets: false,
                nal: Data([0x41, 0x9B, 0x23])
            ),
            pts: Int64.min,
            dts: nil,
            duration: nil
        )) { error in
            XCTAssertEqual(
                error as? PlaybackCoreError,
                .videoDecode(LiveFFmpegParserHandle.malformedFrameErrorCode)
            )
        }
    }

    func testAdmittedNativeParserChargesBorrowedFrameBeforeCopyAndReleasesAtLastFrameAlias() throws {
        let descriptor = try XCTUnwrap(AssemblerTestFixtures.videoTracks(
            extradata: AssemblerTestFixtures.annexBParameterSets([
                AssemblerTestFixtures.h264SPS,
                AssemblerTestFixtures.h264PPS,
            ])
        ).video)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let copyAdmission = FFmpegParserCopyAdmission(
            capacity: 3,
            maximumBytes: 4_096,
            applicationLedger: ledger
        )
        let padding = Int(vp_ffmpeg_parser_input_padding_bytes())
        let extraCharge = descriptor.extradata.count + padding
            + HLSDataPlaneAdmission.applicationLeaseOverheadBytes
        let rejectedLedger = HLSDeliveryApplicationChargeLedger()
        let rejectedAdmission = FFmpegParserCopyAdmission(
            capacity: 1,
            maximumBytes: extraCharge - HLSDataPlaneAdmission.applicationLeaseOverheadBytes - 1,
            applicationLedger: rejectedLedger
        )
        XCTAssertThrowsError(try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            copyAdmission: rejectedAdmission
        ) { _ in }) { error in
            XCTAssertEqual(error as? PlaybackCoreError,
                           .videoDecode(LiveFFmpegParserHandle.malformedFrameErrorCode))
        }
        XCTAssertEqual(rejectedLedger.chargedBytes, 0,
                       "永久放不下 extradata+padded tail 时必须在 native 分配前拒绝")
        let first = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true, nal: Data([0x65, 0x88, 0x84])
        )
        let second = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9A, 0x22])
        )
        var retained: [FFmpegParsedFrame] = []
        let handle = try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            copyAdmission: copyAdmission
        ) { frame in
            let frameCharge = frame.withBorrowedBytes { $0.count }
                + HLSDataPlaneAdmission.applicationLeaseOverheadBytes
            XCTAssertEqual(
                ledger.chargedBytes,
                extraCharge + second.count + padding
                    + HLSDataPlaneAdmission.applicationLeaseOverheadBytes + frameCharge,
                "callback 进入时必须同时持有 extradata、native padded input 和 copied frame"
            )
            retained.append(frame)
        }
        try handle.push(first, pts: 90_000, dts: nil, duration: nil)
        XCTAssertEqual(ledger.chargedBytes, extraCharge)
        try handle.push(second, pts: 93_000, dts: nil, duration: nil)
        XCTAssertEqual(retained.count, 1)
        let retainedCharge = try XCTUnwrap(retained.first).withBorrowedBytes { $0.count }
            + HLSDataPlaneAdmission.applicationLeaseOverheadBytes
        XCTAssertEqual(ledger.chargedBytes, extraCharge + retainedCharge,
                       "native push 返回后 padded input 必须已归还，frame reservation 仍在")
        retained.removeAll()
        XCTAssertEqual(ledger.chargedBytes, extraCharge,
                       "最后 frame alias 释放后仅 native extradata 可留存")
        handle.destroy()
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testAdmittedNativeParserCopiesThreeSynchronousFramesFromOnePushAndDrain() throws {
        let descriptor = try XCTUnwrap(AssemblerTestFixtures.videoTracks().video)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let copyAdmission = FFmpegParserCopyAdmission(
            capacity: 3,
            maximumBytes: 16_384,
            applicationLedger: ledger
        )
        var received: [Data] = []
        let handle = try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            copyAdmission: copyAdmission
        ) { frame in
            received.append(frame.withBorrowedBytes(copiedData))
        }
        let first = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true, nal: Data([0x65, 0x88, 0x84])
        )
        let second = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9A, 0x22])
        )
        let third = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9B, 0x23])
        )

        try handle.push(first + second + third, pts: 90_000, dts: nil, duration: nil)
        try handle.drain()

        XCTAssertEqual(received.count, 3)
        XCTAssertEqual(received.map(\.last), [0x84, 0x22, 0x23])
        XCTAssertEqual(ledger.chargedBytes, 0,
                       "同步 receiver 返回后，input 和每个 borrowed frame reservation 均须归还")
    }

    func testAdmittedNativeParserDefersReceiverDestroyUntilNativeReturnAndKeepsVideoBackingCharge() throws {
        let descriptor = try XCTUnwrap(AssemblerTestFixtures.videoTracks(
            extradata: AssemblerTestFixtures.annexBParameterSets([
                AssemblerTestFixtures.h264SPS,
                AssemblerTestFixtures.h264PPS,
            ])
        ).video)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let copyAdmission = FFmpegParserCopyAdmission(
            capacity: 4,
            maximumBytes: 16_384,
            applicationLedger: ledger
        )
        let first = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true, nal: Data([0x65, 0x88, 0x84])
        )
        let second = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9A, 0x22])
        )
        let third = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9B, 0x23])
        )
        var handle: LiveFFmpegParserHandle?
        var retainedBacking: VideoAccessUnitBacking?
        var callbackCount = 0
        handle = try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            copyAdmission: copyAdmission
        ) { frame in
            callbackCount += 1
            retainedBacking = try frame.makeVideoBacking(identity: .init(
                generation: MediaGeneration(rawValue: 1), accessUnitID: 1
            ))
            XCTAssertThrowsError(try XCTUnwrap(handle).push(
                Data([0x00]), pts: 96_000, dts: nil, duration: nil
            )) { error in
                XCTAssertEqual(error as? PlaybackCoreError,
                               .videoDecode(LiveFFmpegParserHandle.malformedFrameErrorCode))
            }
            XCTAssertThrowsError(try XCTUnwrap(handle).drain()) { error in
                XCTAssertEqual(error as? PlaybackCoreError,
                               .videoDecode(LiveFFmpegParserHandle.malformedFrameErrorCode))
            }
            handle?.destroy()
        }
        try handle?.push(first, pts: 90_000, dts: nil, duration: nil)
        try handle?.push(second + third, pts: 93_000, dts: nil, duration: nil)

        XCTAssertNotNil(retainedBacking)
        XCTAssertEqual(callbackCount, 1)
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "parser native allocation 已归还后，VideoAccessUnitBacking 仍须强持 frame 费用")
        retainedBacking = nil
        handle = nil
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

    func testAdmittedNativeParserFactoryCreatesFreshCancelDomainAfterDestroy() throws {
        let descriptor = try XCTUnwrap(AssemblerTestFixtures.videoTracks().video)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let factory = LiveFFmpegParserFactory(copyAdmissionConfiguration: .init(
            capacity: 3, maximumBytes: 16_384, applicationLedger: ledger
        ))
        let first = try factory.makeParser(configuration: .init(video: descriptor)) { _ in }
        first.destroy()
        let received = ParserReceivedCount()
        let second = try factory.makeParser(configuration: .init(video: descriptor)) { _ in
            received.increment()
        }
        try second.push(AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true, nal: Data([0x65, 0x88, 0x84])
        ), pts: 90_000, dts: nil, duration: nil)
        try second.push(AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9A, 0x22])
        ), pts: 93_000, dts: nil, duration: nil)
        try second.drain()
        XCTAssertEqual(received.value, 2)
        second.destroy()
        XCTAssertEqual(ledger.chargedBytes, 0)
    }

#if DEBUG
    func testAdmittedNativeParserCancelsRealBorrowedCallbackWaitWithoutCancellingSiblingAdmission() throws {
        let descriptor = try XCTUnwrap(AssemblerTestFixtures.videoTracks().video)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let copyAdmission = FFmpegParserCopyAdmission(
            capacity: 1, maximumBytes: 16_384, applicationLedger: ledger
        )
        let siblingAdmission = HLSDataPlaneAdmission(
            capacity: 1, maximumBytes: 16_384, applicationLedger: ledger
        )
        let received = ParserReceivedCount()
        let handle = try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            copyAdmission: copyAdmission
        ) { _ in
            received.increment()
        }
        let first = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true, nal: Data([0x65, 0x88, 0x84])
        )
        let second = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9A, 0x22])
        )
        try handle.push(first, pts: 90_000, dts: nil, duration: nil)

        let returned = DispatchSemaphore(value: 0)
        let pushResult = ParserPushResult()
        let pushBox = NativeParserPushBox(handle: handle)
        DispatchQueue.global().async {
            do { try pushBox.push(second, pts: 93_000, dts: nil, duration: nil) }
            catch { pushResult.record(error) }
            returned.signal()
        }
        let deadline = Date(timeIntervalSinceNow: 2)
        while copyAdmission.waitingCount == 0, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertEqual(copyAdmission.waitingCount, 1,
                       "计数仅在真实 temporarilyUnavailable 的 condition.wait 前递增")
        let siblingLease = try XCTUnwrap(siblingAdmission.acquire(bytes: 1))
        handle.destroy()
        XCTAssertEqual(returned.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(pushResult.error as? PlaybackCoreError,
                       .videoDecode(LiveFFmpegParserHandle.malformedFrameErrorCode))
        XCTAssertEqual(received.value, 0)
        siblingLease.release()
        XCTAssertEqual(ledger.chargedBytes, 0)
    }
#endif

#if DEBUG
    func testAdmittedNativeParserResumesSamePushAfterSharedLedgerHeadroomReleases() throws {
        let descriptor = try XCTUnwrap(AssemblerTestFixtures.videoTracks().video)
        let fixedBytes = HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes - 512
        let ledger = HLSDeliveryApplicationChargeLedger(fixedBookkeepingChargeBytes: fixedBytes)
        let heldAdmission = HLSDataPlaneAdmission(
            capacity: 1, maximumBytes: 512, applicationLedger: ledger
        )
        let copyAdmission = FFmpegParserCopyAdmission(
            capacity: 3, maximumBytes: 16_384, applicationLedger: ledger
        )
        let received = ParserReceivedData()
        let handle = try LiveFFmpegParserHandle(
            configuration: FFmpegParserConfiguration(video: descriptor),
            copyAdmission: copyAdmission
        ) { frame in
            received.append(frame.withBorrowedBytes(copiedData))
        }
        let first = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: true, nal: Data([0x65, 0x88, 0x84])
        )
        let second = AssemblerTestFixtures.h264ParserAccessUnit(
            includeParameterSets: false, nal: Data([0x41, 0x9A, 0x22])
        )
        try handle.push(first, pts: 90_000, dts: nil, duration: nil)
        let heldLease = try XCTUnwrap(heldAdmission.acquire(bytes: 512))
        let returned = DispatchSemaphore(value: 0)
        let pushResult = ParserPushResult()
        let pushBox = NativeParserPushBox(handle: handle)
        DispatchQueue.global().async {
            do { try pushBox.push(second, pts: 93_000, dts: nil, duration: nil) }
            catch { pushResult.record(error) }
            returned.signal()
        }
        let deadline = Date(timeIntervalSinceNow: 2)
        while copyAdmission.waitingCount == 0, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertEqual(copyAdmission.waitingCount, 1)
        heldLease.release()
        XCTAssertEqual(returned.wait(timeout: .now() + 2), .success)
        XCTAssertNil(pushResult.error)
        XCTAssertEqual(received.values.count, 1)
        XCTAssertEqual(try XCTUnwrap(received.values.first).last, 0x84,
                       "释放 headroom 后必须完成同一次 native push，不能重推原 packet")
        handle.destroy()
        XCTAssertEqual(ledger.chargedBytes, fixedBytes)
    }
#endif

#if DEBUG
    func testNativeParserTopFieldFirstUsesDisplayedFieldOrder() {
        let frame = Int32(VPFF_PICTURE_STRUCTURE_FRAME.rawValue)

        XCTAssertEqual(vp_ffmpeg_parser_debug_top_field_first(
            Int32(VPFF_FIELD_ORDER_TT.rawValue),
            frame
        ), 1)
        XCTAssertEqual(vp_ffmpeg_parser_debug_top_field_first(
            Int32(VPFF_FIELD_ORDER_BB.rawValue),
            frame
        ), 0)
        XCTAssertEqual(vp_ffmpeg_parser_debug_top_field_first(
            Int32(VPFF_FIELD_ORDER_TB.rawValue),
            frame
        ), 0)
        XCTAssertEqual(vp_ffmpeg_parser_debug_top_field_first(
            Int32(VPFF_FIELD_ORDER_BT.rawValue),
            frame
        ), 1)
    }
#endif

    func testDrainRebindDiscardsOldStateAndIDsContinueUntilDeterministicExhaustion() throws {
        let delayedAU = AssemblerTestFixtures.h264AccessUnit()
        let factory = ScriptedFFmpegParserFactory(
            pushScript: { handle, _, _, _, _, _ in
                try handle.emit(AssemblerTestFixtures.parsedVideoFrame(bytes: delayedAU))
            },
            drainScript: { handle, drainIndex in
                if handle.handleIndex == 0, drainIndex == 0 {
                    try handle.emit(AssemblerTestFixtures.parsedVideoFrame(
                        bytes: delayedAU,
                        pts: 93_000,
                        dts: 90_000
                    ))
                }
            }
        )
        var events: [VideoAssemblerEvent] = []
        let tracks = try AssemblerTestFixtures.videoTracks()
        let binding = AssemblyEpochBinding(epochID: AssemblyEpochID(
            timelineEpoch: TimelineEpochID(rawValue: 8),
            instanceToken: 1
        ))
        let subject = try CompressedVideoAssembler(
            trackSet: tracks,
            generationProvider: { MediaGeneration(rawValue: 8) },
            eventSink: { events.append($0) },
            parserFactory: factory,
            formatState: AssemblyFormatState(trackSet: tracks),
            binding: binding,
            startingID: UInt64.max - 1
        )

        try subject.push(AssemblerTestFixtures.videoPacket())
        try subject.drain()
        try subject.drain()
        _ = binding.rebind()
        XCTAssertEqual(events.compactMap(\.accessUnit).map(\.id), [UInt64.max - 1, UInt64.max])

        XCTAssertThrowsError(try subject.push(AssemblerTestFixtures.videoPacket())) { error in
            XCTAssertEqual(
                error as? PlaybackCoreError,
                .videoDecode(CompressedVideoAssembler.idExhaustedErrorCode)
            )
        }
        XCTAssertEqual(factory.handles[0].destroyCount, 1)
        XCTAssertEqual(factory.handles.count, 2)
    }
}
