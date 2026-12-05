// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Metal
import VideoToolbox
import VPlayerCore
import XCTest
@testable import VPlayerPlayback

final class HLSVideoTranscodeAdmissionAndSurfaceTests: XCTestCase {
    func testPaidPrepaidCapabilityKeepsOriginalChargeAfterSourceLeaseReleases() throws {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let admission = HLSDataPlaneAdmission(
            capacity: 2, maximumBytes: 4_096, applicationLedger: ledger
        )
        guard case let .accepted(paidLease) = admission.admit(
            units: 1, bytes: 1_024, applicationBytes: 1_280
        ) else { return XCTFail("测试前置：真实 application reservation 必须成功") }
        XCTAssertNil(paidLease.makePrepaidCapability(maximumPrepaidBytes: 1_025),
                     "capability 的预付范围不得超过真实 paid lease 的已准入 bytes")
        var capability: HLSDataPlaneAdmission.PrepaidCapability? = paidLease.makePrepaidCapability(
            maximumPrepaidBytes: 1_024
        )
        XCTAssertNotNil(capability, "只有真实已付费 reservation 能签发预付能力")
        let chargedWhilePaid = ledger.chargedBytes
        paidLease.release()
        XCTAssertEqual(ledger.chargedBytes, chargedWhilePaid,
                       "原 lease 提前 release 后，capability 仍须持有真实费用")

        guard case let .accepted(prepaidLease) = admission.admitPrepaid(
            units: 1, bytes: 1_024, capability: try XCTUnwrap(capability)
        ) else { return XCTFail("存活 capability 应可交接已预付的同一 backing") }
        XCTAssertNil(prepaidLease.makePrepaidCapability(maximumPrepaidBytes: 1_024),
                     "无 application reservation 的 local-only 预付 lease 不得重新签发能力")
        prepaidLease.release()
        XCTAssertEqual(ledger.chargedBytes, chargedWhilePaid)
        capability = nil
        XCTAssertEqual(ledger.chargedBytes, 0,
                       "最后一个 capability 释放后才可归还原始 application reservation")
    }

    func testPrepaidCapabilityRejectsDifferentLedgerWithoutCreatingUnchargedLease() throws {
        let paidLedger = HLSDeliveryApplicationChargeLedger()
        let foreignLedger = HLSDeliveryApplicationChargeLedger()
        let paidAdmission = HLSDataPlaneAdmission(
            capacity: 1, maximumBytes: 4_096, applicationLedger: paidLedger
        )
        let foreignAdmission = HLSDataPlaneAdmission(
            capacity: 1, maximumBytes: 4_096, applicationLedger: foreignLedger
        )
        guard case let .accepted(paidLease) = paidAdmission.admit(
            units: 1, bytes: 1_024, applicationBytes: 1_280
        ), let capability = paidLease.makePrepaidCapability(maximumPrepaidBytes: 1_024) else {
            return XCTFail("测试前置：真实 reservation 必须签发 capability")
        }
        paidLease.release()

        guard case .permanentlyRejected = foreignAdmission.admitPrepaid(
            units: 1, bytes: 1_024, capability: capability
        ) else { return XCTFail("跨 ledger capability 不得换取无费用 lease") }
        XCTAssertEqual(foreignAdmission.usage.count, 0)
        XCTAssertGreaterThan(paidLedger.chargedBytes, 0,
                             "拒绝跨账本使用不能偷放原始 reservation")
    }

    func testLocalOnlyPrepaidLeaseCannotIssuePrepaidCapability() {
        let ledger = HLSDeliveryApplicationChargeLedger()
        let admission = HLSDataPlaneAdmission(
            capacity: 2, maximumBytes: 4_096, applicationLedger: ledger
        )
        guard case let .accepted(paidLease) = admission.admit(
            units: 1, bytes: 1_024, applicationBytes: 1_280
        ), let capability = paidLease.makePrepaidCapability(maximumPrepaidBytes: 1_024),
              case let .accepted(localOnlyLease) = admission.admitPrepaid(
                units: 1, bytes: 1_024, capability: capability
              ) else {
            return XCTFail("测试前置：真实 capability 的一次本地预付交接必须成功")
        }
        XCTAssertNil(localOnlyLease.makePrepaidCapability(maximumPrepaidBytes: 1_024),
                     "没有自身真实 application reservation 的 local-only lease 不得再签发 capability")
    }

    func testHLSConversionCreditPrepaysActualInputAndP010PairBeforeOutputAllocation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let admission = HLSDataPlaneAdmission(capacity: 3, maximumBytes: 1_000_000)
        let provider = HLSDecodedSurfaceAdmission(admission: admission)
        var source: CVPixelBuffer? = try VideoTestFactories.pixelBuffer(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, width: 16, height: 16
        )
        var tail: DecodedVideoFrameRetentionTail? = try XCTUnwrap(
            provider.admitSurface(pixelBuffer: try XCTUnwrap(source))
        )
        XCTAssertEqual(admission.usage.count, 1,
                       "60 个既有 conversion credit 的单位语义不因三份 backing 被改成 20")
        XCTAssertGreaterThan(admission.usage.bytes, CVPixelBufferGetDataSize(try XCTUnwrap(source)),
                             "同次 reservation 的 byte 费用必须含 input 及两个 output backing")
        var decoded: DecodedVideoFrame? = DecodedVideoFrame(
            accessUnitID: 1, pixelBuffer: try XCTUnwrap(source),
            presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 25),
            generation: .init(rawValue: 1), parserMetadata: .init(
                fieldOrder: nil, pictureStructure: .frame, isInterlaced: true,
                repeatFirstField: false, topFieldFirst: true, sourcePTS90k: 0
            ),
            formatMetadata: VideoFormatMetadata(
                dimensions: .init(width: 16, height: 16), bitDepth: 10, range: .full,
                matrix: .bt2020, transfer: .pq, primaries: .bt2020, cleanAperture: nil,
                chromaLocation: .init(topField: nil, bottomField: nil),
                hdrStaticMetadata: .init(masteringDisplayColorVolume: Data([1]), contentLightLevelInfo: Data([2]))
            ), retentionTail: tail
        )
        var outputs: YADIFAllocatedOutputs? = try HLSYADIFOutputAllocator().allocate(
            matching: try XCTUnwrap(decoded)
        )
        XCTAssertThrowsError(try HLSYADIFOutputAllocator().allocate(matching: try XCTUnwrap(decoded)),
                             "一个 input credit 不得重复创建第二个未预费 output pair")
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(try XCTUnwrap(outputs).first),
                       kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        XCTAssertNoThrow(try YADIFTextureMapper(device: device).map(try XCTUnwrap(outputs).second))
        decoded = nil; source = nil; tail = nil
        XCTAssertEqual(admission.usage.count, 1,
                       "decoder input 已释放时，GPU/bridge/VT 的 output tail 仍保留同一 reservation")
        outputs = nil
        XCTAssertEqual(admission.usage.count, 0)
    }

    func testHLSOutputBackingCreditFollowsLastRawPixelBufferAliasWithoutPropagation() throws {
        let admission = HLSDataPlaneAdmission(capacity: 3, maximumBytes: 1_000_000)
        let provider = HLSDecodedSurfaceAdmission(admission: admission)
        var source: CVPixelBuffer? = try VideoTestFactories.pixelBuffer(
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 16, height: 16
        )
        var tail: DecodedVideoFrameRetentionTail? = try XCTUnwrap(
            provider.admitSurface(pixelBuffer: try XCTUnwrap(source))
        )
        var decoded: DecodedVideoFrame? = DecodedVideoFrame(
            accessUnitID: 1, pixelBuffer: try XCTUnwrap(source),
            presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 25),
            generation: .init(rawValue: 1), parserMetadata: .init(
                fieldOrder: .tt, pictureStructure: .frame, isInterlaced: true,
                repeatFirstField: false, topFieldFirst: true, sourcePTS90k: 0
            ), formatMetadata: VideoFormatMetadata(
                dimensions: .init(width: 16, height: 16), bitDepth: 8, range: .video,
                matrix: .bt709, transfer: .bt709, primaries: .bt709,
                cleanAperture: nil,
                chromaLocation: .init(topField: nil, bottomField: nil),
                hdrStaticMetadata: .init(masteringDisplayColorVolume: nil, contentLightLevelInfo: nil)
            ),
            retentionTail: tail
        )
        var outputs: YADIFAllocatedOutputs? = try HLSYADIFOutputAllocator().allocate(
            matching: try XCTUnwrap(decoded)
        )
        var mode = CVAttachmentMode.shouldPropagate
        XCTAssertNotNil(CVBufferCopyAttachment(
            try XCTUnwrap(outputs).first,
            VideoOutputBackingRetentionTail.attachmentKey,
            &mode
        ))
        XCTAssertEqual(mode, .shouldNotPropagate,
                       "费用尾是 raw backing 的 owner，不能随图像 metadata 传播")

        var rawAlias: CVPixelBuffer? = try XCTUnwrap(outputs).first
        XCTAssertNotNil(rawAlias)
        decoded = nil; source = nil; tail = nil; outputs = nil
        XCTAssertEqual(admission.usage.count, 1,
                       "不能只靠 frame/tail 局部变量；外部 raw pixel-buffer alias 仍须持费")
        rawAlias = nil
        XCTAssertEqual(admission.usage.count, 0)
    }

    func testHLSSurfaceAdmissionCreatesAlignedVideoAndFullRangeIOSurfacesMappableByYADIF() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        for range in [VideoFormatMetadata.Range.video, .full] {
            let admission = HLSDataPlaneAdmission(capacity: 1, maximumBytes: 1_000_000)
            let provider = HLSDecodedSurfaceAdmission(admission: admission)
            let scope = provider.makeSurfaceSessionScope()
            var surface: (pixelBuffer: CVPixelBuffer, tail: DecodedVideoFrameRetentionTail)? = try XCTUnwrap(scope.allocateAdmittedFFmpegSurface(
                width: 318, height: 242, range: range
            ))
            let buffer = try XCTUnwrap(surface?.pixelBuffer)
            XCTAssertEqual(CVPixelBufferGetPlaneCount(buffer), 2)
            XCTAssertNoThrow(try YADIFSurfaceValidator.validate(YADIFSurfaceDescription(pixelBuffer: buffer)))
            let mapped = try YADIFTextureMapper(device: device).map(buffer)
            XCTAssertEqual(mapped.luma.pixelFormat, .r8Uint)
            XCTAssertEqual(mapped.chroma.pixelFormat, .rg8Uint)
            surface = nil
            XCTAssertEqual(admission.usage.count, 0)
        }
    }

    func testHLSSurfaceAdmissionRejectsIOSurfaceAllocationLargerThanPrepaidLayout() throws {
        let admission = HLSDataPlaneAdmission(capacity: 1, maximumBytes: 1_000_000)
        let provider = HLSDecodedSurfaceAdmission(
            admission: admission,
            surfaceAllocationSize: { _ in Int.max }
        )
        let scope = provider.makeSurfaceSessionScope()
        XCTAssertNil(scope.allocateAdmittedFFmpegSurface(width: 318, height: 242, range: .video))
        XCTAssertEqual(admission.usage.count, 0,
                       "超出声明的实际 backing allocation 必须受控拒绝并归还预费 tail")
    }

    func testRetiredSurfaceScopeSuppressesLateAllocationFailureAfterCancellation() throws {
        let enteredAllocationQuery = DispatchSemaphore(value: 0)
        let releaseAllocationQuery = DispatchSemaphore(value: 0)
        let noFatal = expectation(description: "已退休 scope 的迟到 allocation 失败不得上报 fatal")
        noFatal.isInverted = true
        let provider = HLSDecodedSurfaceAdmission(
            admission: HLSDataPlaneAdmission(capacity: 1, maximumBytes: 1_000_000),
            surfaceAllocationSize: { _ in
                enteredAllocationQuery.signal()
                releaseAllocationQuery.wait()
                return Int.max
            }
        )
        let scope = provider.makeSurfaceSessionScope { noFatal.fulfill() }
        let queue = DispatchQueue(label: "org.vplayer.tests.hls-surface.retired-allocation")
        let returned = expectation(description: "被取消的 allocation callback 返回")
        queue.async {
            XCTAssertNil(scope.allocateAdmittedFFmpegSurface(width: 318, height: 242, range: .video))
            returned.fulfill()
        }
        XCTAssertEqual(enteredAllocationQuery.wait(timeout: .now() + 2), .success)
        scope.cancelSurfaceAdmission()
        releaseAllocationQuery.signal()
        wait(for: [returned, noFatal], timeout: 0.2)
    }

    func testFrozenPreparationRoleSingleClaimSurvivesOnlyThroughLastRawAlias() throws {
        let baseline = PlaybackResourceContextLedger.shared.chargedBytes
        var rawAlias: CVPixelBuffer?
        do {
        var preparation: FrozenPreparationOwner? = try FrozenPreparationOwner.reserve()
        var role: FrozenPreparationVideoRetirementRole? = try XCTUnwrap(
            preparation?.claimVideoRetirementRole()
        )
        XCTAssertNil(preparation?.claimVideoRetirementRole(), "固定图只可领取一个视频角色")
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline + 19 * 1_024)
        let generation = MediaGeneration(rawValue: 48)
        let queue = FakeMetalCommandQueue(); let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder(); let factory = OwnerFactoryProbe()
        var owner: HLSVideoBranch? = HLSVideoBranch(
            executor: PlaybackSerialExecutor(label: "org.vplayer.tests.frozen-role.raw-alias"),
            decoderFactory: { provider, sink in
                let decoder = OwnerVideoDecoder(eventSink: sink, surfaceAdmission: provider)
                decoderBox.decoder = decoder; return decoder
            }, passthrough: PassthroughVideoProcessor(), yadif: OwnerYADIFProcessor(),
            yadifFactory: { allocator in
                let processor = try! YADIFProcessor(commandSubmitter: queue,
                    surfacePool: ProgressiveSurfacePool(),
                    outputAllocator: { try! allocator.allocate(matching: $0) },
                    clock: OwnerYADIFClock(), maximumInFlight: 1, maximumPendingFrames: 4)
                factory.store(processor); return processor
            }, probe: nil, initialGeneration: generation,
            transcodeBranch: HLSVideoTranscodeBranch(generation: generation,
                inputFormat: OwnerVideoTestSupport.inputFormat, maximumPendingFrameCount: 2,
                encoder: encoder, outputSink: { _ in }), preparationRole: role
        )
        owner?.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner?.observeAudioTimelineOrigin(.zero)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner?.hasOpenInputAdmission == true })
        try OwnerVideoTestSupport.submit(try XCTUnwrap(owner), id: 1, generation: generation, expected: true)
        for index in 0..<4 { decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
            id: 1, generation: generation, pts: CMTime(value: Int64(index), timescale: 25), interlaced: true)) }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { queue.pendingSubmissionCount == 1 })
        queue.completeNext(.completed)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.submittedFrames.count == 2 })
        rawAlias = encoder.submittedFrames[0].pixelBuffer
        encoder.clearSubmittedHistory(); decoder.complete(id: 1)
        let retired = expectation(description: "owner 实际退休")
        owner?.retire(emergency: false) { XCTAssertTrue($0); retired.fulfill() }
        wait(for: [retired], timeout: 2)
        owner = nil; preparation = nil; role = nil
        while queue.pendingSubmissionCount > 0 { queue.completeNext(.completed) }
        }
        XCTAssertNotNil(rawAlias, "实际输出 backing 必须作为外部 raw alias 逃出图 scope")
        XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, baseline + 19 * 1_024,
                       "最后 raw alias 只保留原 owner 的单份 19KiB")
        rawAlias = nil
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            PlaybackResourceContextLedger.shared.chargedBytes == baseline
        })
    }

    func testCreditedRawAliasKeepsConversionReservationUntilLastHolderReleases() throws {
        let generation = MediaGeneration(rawValue: 32)
        let accessUnit = try OwnerVideoTestSupport.interlacedAccessUnit(id: 1, generation: generation)
        let source = try VideoTestFactories.pixelBuffer(
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 16, height: 16
        )
        let headroom = try OwnerVideoTestSupport.conversionHighWaterHeadroom(
            source: source, accessUnit: accessUnit
        )
        let ledger = HLSDeliveryApplicationChargeLedger(
            fixedBookkeepingChargeBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes - headroom
        )
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let queue = FakeMetalCommandQueue()
        let decoderBox = OwnerDecoderBox()
        let factory = OwnerFactoryProbe()
        let encoder = BranchFakeVideoEncoder()
        encoder.delaysCancelCompletion = true
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2,
            admission: HLSDataPlaneAdmission(
                capacity: 2,
                maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
                applicationLedger: ledger
            ),
            encoder: encoder, outputSink: { envelope in envelope.withBorrowedOutput { _ in } }
        )
        let owner = HLSVideoBranch(
            executor: PlaybackSerialExecutor(label: "org.vplayer.tests.hls-credit.owner-stop"),
            decoderFactory: { provider, sink in
                let decoder = OwnerVideoDecoder(eventSink: sink, surfaceAdmission: provider)
                decoderBox.decoder = decoder
                return decoder
            }, passthrough: PassthroughVideoProcessor(), yadif: OwnerYADIFProcessor(),
            yadifFactory: { allocator in
                let processor = try! YADIFProcessor(
                    commandSubmitter: queue, surfacePool: ProgressiveSurfacePool(),
                    outputAllocator: { try! allocator.allocate(matching: $0) },
                    clock: OwnerYADIFClock(), maximumInFlight: 1, maximumPendingFrames: 4
                )
                factory.store(processor)
                return processor
            }, probe: nil, initialGeneration: generation, transcodeBranch: branch,
            inputAdmission: inputAdmission, applicationLedger: ledger
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner.observeAudioTimelineOrigin(.zero)
        try OwnerVideoTestSupport.submit(owner, accessUnit: accessUnit, expected: true)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        for index in 0..<4 {
            decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
                id: 1, generation: generation, pts: CMTime(value: Int64(index), timescale: 25), interlaced: true
            ))
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { factory.processor != nil && queue.pendingSubmissionCount == 1 })
        queue.completeNext(.completed)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.submittedFrames.count == 2 })
        var rawAlias: CVPixelBuffer? = encoder.submittedFrames[0].pixelBuffer
        XCTAssertNotNil(rawAlias)
        encoder.clearSubmittedHistory()
        decoder.complete(id: 1)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes > HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes - headroom })

        let started = Date()
        owner.stop(emergency: true)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1,
                          "紧急 stop 只取消 owner 图，不能等待仍持有 surface lease 的原生 encoder")
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.inputCapacityState == .cancelled })
        XCTAssertFalse(OwnerVideoTestSupport.eventually(timeout: 0.1) { branch.terminal == .cancelled },
                       "迟到 native cancel receipt 前不得宣布 branch 已退休")

        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.cancelCallCount == 1 },
                      "必须先确认 owner 已实际发起 native cancel")
        encoder.completeFirstDelayedSuccessfully()
        XCTAssertTrue(OwnerVideoTestSupport.eventually { branch.terminal == .cancelled },
                      "迟到 encoder success 不得复活已取消的 owner 图")
        XCTAssertGreaterThan(ledger.chargedBytes,
                             HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes - headroom,
                             "encoder 迟到完成后，唯一 raw pixel-buffer alias 仍须保留 conversion reservation")
        rawAlias = nil
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            ledger.chargedBytes == HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes - headroom
        })
    }

    func testAtomicBackpressureBridgeChargesAndReplaysWholeYADIFBatch() throws {
        let harness = try BranchHarness(capacity: 2)
        let bridge = HLSVideoAtomicBackpressureBridge(
            branch: harness.branch,
            applicationLedger: harness.applicationLedger
        )
        let capacityReleased = DispatchSemaphore(value: 0)
        harness.branch.installCapacityReleaseSink { bridge.signalCapacityReleased() }
        bridge.installCapacityWakeup { capacityReleased.signal() }
        let workQueueEntered = DispatchSemaphore(value: 0)
        let releaseWorkQueue = DispatchSemaphore(value: 0)
        harness.workQueue.async {
            workQueueEntered.signal()
            releaseWorkQueue.wait()
        }
        XCTAssertEqual(workQueueEntered.wait(timeout: .now() + 2), .success)

        let first = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)
        let retry = try harness.makeYADIFBatch(accessUnitID: 2, firstSequence: 3)
        XCTAssertEqual(bridge.submit(.batch(first), generation: harness.generation), .accepted)
        XCTAssertEqual(bridge.submit(.batch(retry), generation: harness.generation), .retry)
        XCTAssertTrue(bridge.hasPendingBatch)
        XCTAssertGreaterThan(harness.applicationLedger.chargedBytes, 0,
                             "retry 返回前必须先为 bridge 所持原始双场建立 application charge")

        releaseWorkQueue.signal()
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(capacityReleased.wait(timeout: .now() + 2), .success,
                       "必须在最后一个 admission tail owner 释放后通知，而不是 encoder callback 时")
        XCTAssertTrue(bridge.hasPendingBatch,
                      "第一批退费不能连带释放尚未接受的 retry 原始双场")

        XCTAssertEqual(bridge.retryPending(), .accepted)
        XCTAssertFalse(bridge.hasPendingBatch)
        XCTAssertEqual(harness.admission.usage.count, 2)
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.sequenceNumber), [1, 2, 3, 4],
                       "bridge 重试必须复交原子双场，不得丢场或重复消费")

        bridge.cancel()
        harness.drain()
        XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered(),
                      "bridge cancel 必须等同一 encoder 实际 cancel receipt")
        harness.drain()
        XCTAssertEqual(harness.branch.terminal, .cancelled)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testCapacityReleaseWakeupCanImmediatelyReplayWholeYADIFBatch() throws {
        let harness = try BranchHarness(capacity: 2)
        let bridge = HLSVideoAtomicBackpressureBridge(
            branch: harness.branch,
            applicationLedger: harness.applicationLedger
        )
        let retryAttempted = expectation(description: "capacity wakeup retries the retained pair")
        harness.branch.installCapacityReleaseSink { [weak bridge] in
            bridge?.signalCapacityReleased()
        }
        bridge.installCapacityWakeup { [weak bridge, admission = harness.admission] in
            guard let bridge, bridge.hasPendingBatch else { return }
            // Force the consumer to run before the releasing tail's deinit
            // returns. Its lease must already have returned both admission slots.
            XCTAssertEqual(admission.usage.count, 0)
            XCTAssertEqual(admission.availableUnits, 2)
            XCTAssertEqual(bridge.retryPending(), .accepted,
                           "the only wakeup must observe the capacity it announces")
            retryAttempted.fulfill()
        }

        let first = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)
        let retry = try harness.makeYADIFBatch(accessUnitID: 2, firstSequence: 3)
        XCTAssertEqual(bridge.submit(.batch(first), generation: harness.generation), .accepted)
        XCTAssertEqual(bridge.submit(.batch(retry), generation: harness.generation), .retry)
        harness.drain()

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertTrue(bridge.hasPendingBatch)
        XCTAssertEqual(harness.admission.usage.count, 2,
                       "one completed field cannot release half an atomic pair")
        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.accessUnitID), [1, 1])

        harness.encoder.completeFirstSuccessfully()
        wait(for: [retryAttempted], timeout: 2)
        harness.drain()
        XCTAssertFalse(bridge.hasPendingBatch)
        XCTAssertEqual(harness.admission.usage.count, 2)
        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.accessUnitID), [1, 1, 2, 2])

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testProductionInterlacedCadenceEncodesBothProgressiveFieldsAt50p() throws {
        let harness = try BranchHarness(
            capacity: 2,
            cadencePolicy: HLSInterlacedYADIFPolicy.cadence,
            outputFrameRate: MediaRational(num: 50, den: 1)
        )
        let batch = try harness.makeYADIFBatch(
            accessUnitID: 1,
            firstSequence: 10,
            sourceDuration: CMTime(value: 1, timescale: 25)
        )

        XCTAssertEqual(
            harness.branch.receive(.batch(batch), generation: harness.generation),
            .accepted
        )
        harness.drain()

        XCTAssertEqual(
            harness.encoder.submittedFrames.count,
            2,
            "生产分支必须一次把 YADIF 的两个场提交给编码器"
        )
        harness.encoder.completeFirstSuccessfully()
        harness.drain()

        let submitted = harness.encoder.submittedFrames
        guard submitted.count == 2 else {
            return XCTFail("25i 生产链路必须提交两个逐行场，实际为 \(submitted.count)")
        }
        XCTAssertEqual(submitted.map(\.identity.sequenceNumber), [10, 11])
        XCTAssertEqual(CMTimeCompare(submitted[0].presentationTimeStamp, .zero), 0)
        XCTAssertEqual(CMTimeCompare(
            submitted[1].presentationTimeStamp,
            CMTime(value: 1, timescale: 50)
        ), 0)
        for frame in submitted {
            XCTAssertEqual(CMTimeCompare(
                frame.duration,
                CMTime(value: 1, timescale: 50)
            ), 0)
        }
    }

    func testTemporarySubmissionAdmissionRetriesWholeYADIFBatchBeforeBlockedWorkQueueCapture()
        throws {
        let harness = try BranchHarness(capacity: 2)
        let workQueueEntered = DispatchSemaphore(value: 0)
        let releaseWorkQueue = DispatchSemaphore(value: 0)
        harness.workQueue.async {
            workQueueEntered.signal()
            releaseWorkQueue.wait()
        }
        XCTAssertEqual(workQueueEntered.wait(timeout: .now() + 2), .success)
        let first = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)
        let retry = try harness.makeYADIFBatch(accessUnitID: 2, firstSequence: 3)
        let productionSink = harness.branch.admittedAtomicEncodingSink

        XCTAssertEqual(
            productionSink(.batch(first), harness.generation),
            .accepted
        )
        XCTAssertEqual(
            productionSink(.batch(retry), harness.generation),
            .retry(required: 2, available: 0)
        )
        XCTAssertEqual(harness.admission.usage.count, 2)
        XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
        XCTAssertEqual(harness.leaseRecorder.totalAcquisitionCount, 0)

        releaseWorkQueue.signal()
        harness.drain()
        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.sequenceNumber), [1, 2])
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(
            productionSink(.batch(retry), harness.generation),
            .accepted,
            "caller retries the original authoritative batch after capacity returns"
        )
    }

    func testPermanentlyImpossibleAdmissionRejectsBeforeDispatchOrSurfaceLease() throws {
        do {
            let hard = HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes
            let ledger = HLSDeliveryApplicationChargeLedger(
                fixedBookkeepingChargeBytes: hard - 1
            )
            let harness = try BranchHarness(capacity: 1, applicationLedger: ledger)
            let workQueueEntered = DispatchSemaphore(value: 0)
            let releaseWorkQueue = DispatchSemaphore(value: 0)
            harness.workQueue.async {
                workQueueEntered.signal()
                releaseWorkQueue.wait()
            }
            XCTAssertEqual(workQueueEntered.wait(timeout: .now() + 2), .success)

            let batch = try harness.makeRawBatch(accessUnitID: 2, sequence: 3)
            let result = harness.branch.receive(
                .batch(batch),
                generation: harness.generation
            )

            guard case let .rejected(failure) = result,
                  case let .dataPlaneAdmissionRejected(rejection) = failure,
                  case let .invalidApplicationCharge(required, minimum, maximum) = rejection else {
                releaseWorkQueue.signal()
                harness.drain()
                return XCTFail("single reservation above the immutable ledger limit must reject")
            }
            XCTAssertGreaterThan(required, minimum)
            XCTAssertEqual(maximum, 0,
                           "fixed usage at/above soft cap makes every new allocation permanent")
            XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
            XCTAssertEqual(harness.leaseRecorder.totalAcquisitionCount, 0)
            XCTAssertEqual(harness.admission.usage.count, 0)
            XCTAssertEqual(ledger.maximumChargedBytes, hard - 1)
            releaseWorkQueue.signal()
            harness.drain()
            XCTAssertEqual(harness.branch.terminal, .failed(failure))
        }

        do {
            let ledger = HLSDeliveryApplicationChargeLedger()
            let blocker = try ledger.reserve(
                allocationIdentity: UUID(),
                bytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes
            )
            let harness = try BranchHarness(capacity: 1, applicationLedger: ledger)
            let batch = try harness.makeRawBatch(accessUnitID: 3, sequence: 4)

            XCTAssertEqual(
                harness.branch.receive(.batch(batch), generation: harness.generation),
                .retry(required: 1, available: 1),
                "dynamic reservations are temporary even when they currently fill the hard cap"
            )
            XCTAssertNil(harness.branch.terminal)
            XCTAssertEqual(harness.leaseRecorder.totalAcquisitionCount, 0)
            ledger.release(blocker)
            XCTAssertEqual(
                harness.branch.receive(.batch(batch), generation: harness.generation),
                .accepted,
                "caller retries the same authoritative batch after dynamic charge release"
            )
            harness.drain()
            harness.branch.cancel()
            XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
            harness.drain()
            XCTAssertEqual(harness.admission.usage.count, 0)
        }
    }

    func testEncodedOutputAliasRetainsBatchAdmissionUntilDownstreamReleases() throws {
        let harness = try BranchHarness(capacity: 1, retainOutputEnvelopes: true)
        let first = try harness.makeRawBatch(accessUnitID: 1, sequence: 1)
        let second = try harness.makeRawBatch(accessUnitID: 2, sequence: 2)

        XCTAssertEqual(
            harness.branch.receive(.batch(first), generation: harness.generation),
            .accepted
        )
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()

        XCTAssertEqual(harness.outputs.map(\.sequenceNumber), [1])
        XCTAssertEqual(harness.admission.usage.count, 1)
        XCTAssertEqual(
            harness.branch.receive(.batch(second), generation: harness.generation),
            .retry(required: 1, available: 0)
        )
        harness.branch.cancel()
        harness.drain()
        XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered(),
                      "外部 alias 场景也必须等待 encoder 实际 cancel receipt")
        harness.drain()
        XCTAssertEqual(harness.branch.terminal, .cancelled)
        XCTAssertEqual(harness.admission.usage.count, 1,
                       "cancel cannot retire an externally retained output owner")
        harness.releaseOutputEnvelopes()
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testExternallyCancelledAdmissionConvergesVideoAndRejectsLaterFinish() throws {
        let harness = try BranchHarness(capacity: 1)
        harness.encoder.delaysCancelCompletion = true
        harness.admission.cancel()
        let finishRecorder = BranchFinishRecorder()

        XCTAssertEqual(
            harness.branch.receive(
                .batch(try harness.makeRawBatch(accessUnitID: 1, sequence: 1)),
                generation: harness.generation
            ),
            .rejected(.cancelled)
        )
        harness.branch.finish(completion: finishRecorder.record)
        harness.drain()

        XCTAssertNil(harness.branch.terminal,
                     "cancelled admission cannot replace the encoder's actual cancel receipt")
        XCTAssertEqual(finishRecorder.failures, [.cancelled],
                       "later finish must reject while native cancellation is still pending")

        // One queue drain only observes the cancel request. Hold the receipt to
        // force that ordering, then join its callback and the branch's next hop.
        harness.encoder.completeFirstDelayedSuccessfully()
        XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
        harness.drain()

        XCTAssertEqual(harness.branch.terminal, .cancelled)
        XCTAssertEqual(harness.encoder.cancelCallCount, 1)
        XCTAssertEqual(harness.encoder.finishCallCount, 0,
                       "finish cannot reopen a cancellation observed at admission")
        XCTAssertEqual(finishRecorder.failures, [.cancelled])
        XCTAssertEqual(harness.admission.usage.count, 0)
    }

    func testEncoderFailureAndCancelReleaseBatchAdmissionToBaseline() throws {
        do {
            let harness = try BranchHarness(capacity: 2)
            XCTAssertEqual(
                harness.branch.receive(
                    .batch(try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)),
                    generation: harness.generation
                ),
                .accepted
            )
            harness.drain()
            harness.encoder.completeFirst(with: .failure(.callback(-22)))
            harness.drain()
            XCTAssertEqual(harness.branch.terminal, .failed(.encoder(.callback(-22))))
            XCTAssertEqual(harness.admission.usage.count, 0)
            XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
        }

        do {
            let harness = try BranchHarness(capacity: 2)
            XCTAssertEqual(
                harness.branch.receive(
                    .batch(try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)),
                    generation: harness.generation
                ),
                .accepted
            )
            harness.drain()
            harness.branch.cancel()
            XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
            harness.drain()
            XCTAssertEqual(harness.branch.terminal, .cancelled)
            XCTAssertEqual(harness.admission.usage.count, 0)
            XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
        }
    }

    func testAtomicYADIFBatchPreservesFieldTimingIdentityOriginAndFormat() throws {
        let harness = try BranchHarness(capacity: 4)
        let batch = try harness.makeYADIFBatch(
            accessUnitID: 41,
            firstSequence: 80,
            presentationTimeStamp: CMTime(value: 7, timescale: 25),
            sourceDuration: CMTime(value: 1, timescale: 25),
            firstParity: .top
        )

        harness.branch.receive(.batch(batch), generation: harness.generation)
        harness.drain()

        XCTAssertEqual(harness.encoder.submittedFrames.count, 2)
        let first = try XCTUnwrap(harness.encoder.submittedFrames.first)
        XCTAssertEqual(first.identity, VideoEncodingFrameIdentity(
            generation: harness.generation,
            accessUnitID: 41,
            sequenceNumber: 80
        ))
        XCTAssertEqual(first.presentationTimeStamp, CMTime(value: 7, timescale: 25))
        XCTAssertEqual(first.duration, CMTime(value: 1, timescale: 50))
        XCTAssertEqual(first.presentationOrigin, .metalYADIF(field: .top))
        XCTAssertEqual(first.reliableFieldOrder, harness.reliableTopFirst)
        XCTAssertEqual(first.inputFormatSignature, harness.format)

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        let second = try XCTUnwrap(harness.encoder.submittedFrames.last)
        XCTAssertEqual(second.identity.sequenceNumber, 81)
        XCTAssertEqual(second.presentationTimeStamp, CMTime(value: 3, timescale: 10))
        XCTAssertEqual(second.duration, CMTime(value: 1, timescale: 50))
        XCTAssertEqual(second.presentationOrigin, .metalYADIF(field: .bottom))
        XCTAssertEqual(second.reliableFieldOrder, harness.reliableTopFirst)
        XCTAssertEqual(harness.outputs.map(\.sequenceNumber), [80])

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.outputs.map(\.sequenceNumber), [80, 81])
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 80), 1)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 81), 1)
    }

    func testYADIFGapFillSynthesizesContinuousFramesFromLastSurface() throws {
        let harness = try BranchHarness(
            capacity: 4,
            gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
            outputFrameRate: MediaRational(num: 50, den: 1)
        )
        XCTAssertEqual(harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 1,
                firstSequence: 1,
                presentationTimeStamp: .zero
            )),
            generation: harness.generation
        ), .accepted)
        XCTAssertEqual(harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 2,
                firstSequence: 3,
                presentationTimeStamp: CMTime(value: 228, timescale: 50)
            )),
            generation: harness.generation
        ), .accepted)

        for _ in 0..<230 {
            harness.drain()
            harness.encoder.completeFirstSuccessfully()
        }
        harness.drain()

        let submitted = harness.encoder.submittedFrames
        XCTAssertEqual(submitted.count, 230)
        XCTAssertEqual(submitted.map(\.presentationTimeStamp), (0..<230).map {
            CMTime(value: Int64($0), timescale: 50)
        })
        XCTAssertEqual(submitted.filter { $0.identity.gapFillOrdinal > 0 }.count, 226)
        XCTAssertTrue(submitted[2..<228].allSatisfy {
            $0.pixelBuffer === submitted[1].pixelBuffer
        }, "4.52 秒 GOP 恢复空洞必须复用上一场画面，不能提前显示未来帧")
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 2), 1)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 2), 1,
            "所有合成帧完成后才归还上一场的唯一 surface lease")
    }

    func testYADIFGapFillSnapsTransportClockJitterToFieldCadence() throws {
        let harness = try BranchHarness(
            capacity: 6,
            gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
            outputFrameRate: MediaRational(num: 50, den: 1)
        )
        XCTAssertEqual(harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 1,
                firstSequence: 1,
                presentationTimeStamp: .zero
            )),
            generation: harness.generation
        ), .accepted)
        XCTAssertEqual(harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 2,
                firstSequence: 3,
                presentationTimeStamp: CMTime(value: 7_201, timescale: 90_000)
            )),
            generation: harness.generation
        ), .accepted)

        for _ in 0..<6 {
            harness.drain()
            harness.encoder.completeFirstSuccessfully()
        }
        harness.drain()

        XCTAssertNil(harness.branch.terminal)
        XCTAssertEqual(harness.encoder.submittedFrames.map(\.presentationTimeStamp), (0..<6).map {
            CMTime(value: Int64($0) * 1_800, timescale: 90_000)
        })
        XCTAssertEqual(
            harness.encoder.submittedFrames.filter { $0.identity.gapFillOrdinal > 0 }.count,
            2,
            "广播时钟的 1 tick 抖动不能被误判成非法时间；真正缺少的两场仍须补齐"
        )
    }

    func testFrozen50pCadenceCorrectsLogged3510DurationAndBothFieldTimestamps() throws {
        let harness = try BranchHarness(capacity: 6,
            gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
            outputFrameRate: MediaRational(num: 50, den: 1))
        let first = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1,
            presentationTimeStamp: CMTime(value: 11_815_200, timescale: 180_000))
        let short = try harness.makeYADIFBatch(accessUnitID: 2, firstSequence: 3,
            presentationTimeStamp: CMTime(value: 11_822_400, timescale: 180_000),
            sourceDuration: CMTime(value: 3_510, timescale: 90_000))
        let recovery = try harness.makeYADIFBatch(accessUnitID: 3, firstSequence: 5,
            presentationTimeStamp: CMTime(value: 11_829_420, timescale: 180_000),
            sourceDuration: CMTime(value: 3_690, timescale: 90_000))
        for batch in [first, short, recovery] {
            XCTAssertEqual(harness.branch.receive(.batch(batch), generation: harness.generation), .accepted)
        }
        for _ in 0..<6 {
            harness.drain()
            harness.encoder.completeFirstSuccessfully()
        }
        harness.drain()
        XCTAssertNil(harness.branch.terminal)
        let frames = harness.encoder.submittedFrames
        XCTAssertEqual(frames.count, 6)
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(CMTimeCompare(frame.duration, CMTime(value: 3_600, timescale: 180_000)), 0)
            XCTAssertEqual(CMTimeCompare(frame.presentationTimeStamp,
                CMTime(value: 11_815_200 + Int64(index) * 3_600, timescale: 180_000)), 0)
        }
        XCTAssertTrue(frames.allSatisfy { $0.identity.gapFillOrdinal == 0 })
        harness.branch.cancel()
        XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
        harness.drain()
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testFrozenCadenceBoundsPerFieldDurationCorrectionBeforeSurfaceLease() throws {
        for sourceTicks in [3_419, 3_420, 3_780, 3_781] {
            let harness = try BranchHarness(capacity: 2,
                gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
                outputFrameRate: MediaRational(num: 50, den: 1))
            let batch = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1,
                sourceDuration: CMTime(value: Int64(sourceTicks), timescale: 90_000))
            XCTAssertEqual(harness.branch.receive(.batch(batch), generation: harness.generation), .accepted)
            harness.drain()
            if (3_420...3_780).contains(sourceTicks) {
                XCTAssertEqual(harness.encoder.submittedFrames.count, 2)
                XCTAssertNil(harness.branch.terminal)
                XCTAssertTrue(harness.encoder.submittedFrames.allSatisfy {
                    CMTimeCompare($0.duration, CMTime(value: 1, timescale: 50)) == 0
                })
            } else {
                XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
                XCTAssertEqual(harness.branch.terminal, .failed(.invalidFrame(.invalidTime)))
                XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 1), 0)
                XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 2), 0)
            }
            harness.branch.cancel()
            XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
            harness.drain()
            XCTAssertEqual(harness.admission.usage.count, 0)
            XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
        }
    }

    func testFrozenCadenceRejectsCumulativePositiveAndNegativeDurationDrift() throws {
        for sourceTicks in [3_510, 3_690] {
            let harness = try BranchHarness(capacity: 4,
                gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
                outputFrameRate: MediaRational(num: 50, den: 1))
            let first = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)
            XCTAssertEqual(harness.branch.receive(.batch(first), generation: harness.generation), .accepted)
            for _ in 0..<2 {
                harness.drain()
                harness.encoder.completeFirstSuccessfully()
            }
            for index in 0..<11 {
                let batch = try harness.makeYADIFBatch(accessUnitID: UInt64(index + 2),
                    firstSequence: UInt64(index * 2 + 3),
                    presentationTimeStamp: CMTime(value: 7_200 + Int64(index * sourceTicks * 2), timescale: 180_000),
                    sourceDuration: CMTime(value: Int64(sourceTicks), timescale: 90_000),
                    reusingSurfacesFrom: first)
                XCTAssertEqual(harness.branch.receive(.batch(batch), generation: harness.generation), .accepted)
                harness.drain()
                if index < 10 {
                    XCTAssertNil(harness.branch.terminal, "第 \(index + 1) 批仍在半场累计修正界限内")
                    for _ in 0..<2 {
                        harness.encoder.completeFirstSuccessfully()
                        harness.drain()
                    }
                }
            }
            XCTAssertEqual(harness.branch.terminal, .failed(.invalidFrame(.invalidTime)))
            XCTAssertEqual(harness.encoder.submittedFrames.count, 22,
                "第十一批必须整批拒绝，不能通过重复补帧掩盖持续的帧率变化")
            XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 23), 0)
            XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 24), 0)
            XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
            harness.drain()
            XCTAssertEqual(harness.admission.usage.count, 0)
            XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
        }
    }

    func testFrozen5994pCadenceKeepsExactRationalGridAcrossBalancedJitter() throws {
        let harness = try BranchHarness(capacity: 4,
            gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
            outputFrameRate: MediaRational(num: 60_000, den: 1_001))
        let sourceDuration = CMTime(value: 1_001, timescale: 30_000)
        let first = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1,
            sourceDuration: sourceDuration)
        for index in 0..<120 {
            let jitter = CMTime(value: index.isMultiple(of: 2) ? 2 : -2, timescale: 90_000)
            let batch = try harness.makeYADIFBatch(accessUnitID: UInt64(index + 1),
                firstSequence: UInt64(index * 2 + 1),
                presentationTimeStamp: CMTime(value: Int64(index) * 2_002, timescale: 60_000),
                sourceDuration: CMTimeAdd(sourceDuration, jitter), reusingSurfacesFrom: first)
            XCTAssertEqual(harness.branch.receive(.batch(batch), generation: harness.generation), .accepted)
            for _ in 0..<2 {
                harness.drain()
                harness.encoder.completeFirstSuccessfully()
            }
            harness.drain()
            XCTAssertNil(harness.branch.terminal)
        }
        let frames = harness.encoder.submittedFrames
        XCTAssertEqual(frames.count, 240)
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(CMTimeCompare(frame.duration, CMTime(value: 1_001, timescale: 60_000)), 0)
            XCTAssertEqual(CMTimeCompare(frame.presentationTimeStamp,
                CMTime(value: Int64(index) * 1_001, timescale: 60_000)), 0)
            XCTAssertFalse(frame.presentationTimeStamp.flags.contains(.hasBeenRounded))
            XCTAssertFalse(frame.duration.flags.contains(.hasBeenRounded))
            XCTAssertEqual(frame.identity.gapFillOrdinal, 0)
        }
        harness.branch.cancel()
        XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
        harness.drain()
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testFrozenCadenceAcceptsHistoricalRoundedFlagsAt50pAnd5994p() throws {
        for (numerator, denominator) in [(Int32(50), Int32(1)), (60_000, 1_001)] {
            let harness = try BranchHarness(capacity: 4,
                gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
                outputFrameRate: MediaRational(num: numerator, den: denominator))
            let sourceDuration = CMTime(value: Int64(denominator) * 2, timescale: numerator,
                flags: [.valid, .hasBeenRounded], epoch: 0)
            for index in 0..<2 {
                let numericPTS = CMTimeAdd(CMTime(
                    value: Int64(numerator) * 10 + Int64(index * 2) * Int64(denominator),
                    timescale: numerator), CMTime(value: index == 0 ? 0 : 1, timescale: 90_000))
                let sourcePTS = CMTime(value: numericPTS.value, timescale: numericPTS.timescale,
                    flags: [.valid, .hasBeenRounded], epoch: numericPTS.epoch)
                let batch = try harness.makeYADIFBatch(accessUnitID: UInt64(index + 1),
                    firstSequence: UInt64(index * 2 + 1), presentationTimeStamp: sourcePTS,
                    sourceDuration: sourceDuration)
                XCTAssertTrue(batch.outputs[0].frame.presentationTimeStamp.flags.contains(.hasBeenRounded))
                XCTAssertEqual(harness.branch.receive(.batch(batch), generation: harness.generation), .accepted)
                for _ in 0..<2 {
                    harness.drain()
                    harness.encoder.completeFirstSuccessfully()
                }
                harness.drain()
                XCTAssertNil(harness.branch.terminal)
            }
            XCTAssertEqual(harness.encoder.submittedFrames.count, 4)
            for (index, frame) in harness.encoder.submittedFrames.enumerated() {
                XCTAssertEqual(CMTimeCompare(frame.presentationTimeStamp,
                    CMTime(value: Int64(numerator) * 10 + Int64(index) * Int64(denominator), timescale: numerator)), 0)
                XCTAssertEqual(CMTimeCompare(frame.duration,
                    CMTime(value: Int64(denominator), timescale: numerator)), 0)
                XCTAssertFalse(frame.presentationTimeStamp.flags.contains(.hasBeenRounded))
                XCTAssertFalse(frame.duration.flags.contains(.hasBeenRounded))
            }
            harness.branch.cancel()
            XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
            harness.drain()
            XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
        }
    }

    func testFrozenCadenceRejectsNewUnrepresentableTimingArithmetic() throws {
        let harness = try BranchHarness(capacity: 2,
            gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
            outputFrameRate: MediaRational(num: 50, den: 1))
        // 该精确起点再加 1/50 需要大于 Int32.max 的分母，不能无损写回 CMTime。
        let sourcePTS = CMTime(value: Int64(Int32.max) * 10 + 1, timescale: Int32.max)
        XCTAssertTrue(CMTimeAdd(sourcePTS, CMTime(value: 1, timescale: 50))
            .flags.contains(.hasBeenRounded))
        let batch = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1,
            presentationTimeStamp: sourcePTS)
        XCTAssertEqual(harness.branch.receive(.batch(batch), generation: harness.generation), .accepted)
        harness.drain()
        XCTAssertEqual(harness.branch.terminal, .failed(.invalidFrame(.arithmeticOverflow)))
        XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 1), 0)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 2), 0)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testFrozenCadenceRejectsReversedFieldsBeforeEitherSurfaceLease() throws {
        let harness = try BranchHarness(capacity: 2,
            gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
            outputFrameRate: MediaRational(num: 50, den: 1))
        let batch = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)
        let reversed = VideoProcessingFrameBatch(first: batch.outputs[1], remaining: [batch.outputs[0]])
        XCTAssertEqual(harness.branch.receive(.batch(reversed), generation: harness.generation), .accepted)
        harness.drain()
        XCTAssertEqual(harness.branch.terminal, .failed(.invalidFrame(.nonIncreasingPresentationTimestamp)))
        XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 1), 0)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 2), 0)
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testFrozenCadenceRejectsNonzeroInitialTimestampEpochBeforeAdmission() throws {
        let harness = try BranchHarness(capacity: 2,
            gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
            outputFrameRate: MediaRational(num: 50, den: 1))
        let batch = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1,
            presentationTimeStamp: CMTime(value: 10, timescale: 1, flags: .valid, epoch: 1))
        XCTAssertEqual(harness.branch.receive(.batch(batch), generation: harness.generation),
            .rejected(.invalidFrame(.invalidTime)))
        harness.drain()
        XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 1), 0)
        XCTAssertEqual(harness.admission.usage.count, 0)
        XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
    }

    func testFrozenCadenceStillRejectsRepeatedBackwardAndExcessiveForwardPTS() throws {
        for nextPTS in [CMTime(value: 1, timescale: 50),
                        CMTime(value: 3_599, timescale: 180_000),
                        CMTime(value: 503, timescale: 50)] {
            let harness = try BranchHarness(capacity: 4,
                gapPolicy: .fillForwardGaps(maximumSyntheticFrameCount: 500),
                outputFrameRate: MediaRational(num: 50, den: 1))
            let first = try harness.makeYADIFBatch(accessUnitID: 1, firstSequence: 1)
            XCTAssertEqual(harness.branch.receive(.batch(first), generation: harness.generation), .accepted)
            for _ in 0..<2 {
                harness.drain()
                harness.encoder.completeFirstSuccessfully()
            }
            let invalid = try harness.makeYADIFBatch(accessUnitID: 2, firstSequence: 3,
                presentationTimeStamp: nextPTS, reusingSurfacesFrom: first)
            XCTAssertEqual(harness.branch.receive(.batch(invalid), generation: harness.generation), .accepted)
            harness.drain()
            let expected: VTVideoEncoderFailure = CMTimeCompare(nextPTS, CMTime(value: 1, timescale: 50)) <= 0
                ? .nonIncreasingPresentationTimestamp : .invalidTime
            XCTAssertEqual(harness.branch.terminal, .failed(.invalidFrame(expected)))
            XCTAssertEqual(harness.encoder.submittedFrames.count, 2)
            XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 3), 0)
            XCTAssertTrue(harness.encoder.waitUntilCancelCallbackDelivered())
            harness.drain()
            XCTAssertEqual(harness.applicationLedger.chargedBytes, 0)
        }
    }

    func testPermanentBatchCapacityRejectsWithoutAcquiringEitherFieldLease() throws {
        let harness = try BranchHarness(capacity: 1)
        let batch = try harness.makeYADIFBatch(
            accessUnitID: 1,
            firstSequence: 10
        )

        let result = harness.branch.receive(.batch(batch), generation: harness.generation)
        harness.drain()

        XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 10), 0)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 11), 0)
        XCTAssertEqual(harness.leaseRecorder.totalReleaseCount, 0)
        XCTAssertEqual(result, .rejected(.batchCapacityExceeded(required: 2, available: 1)))
        XCTAssertEqual(
            harness.branch.terminal,
            .failed(.batchCapacityExceeded(required: 2, available: 1))
        )
        XCTAssertEqual(harness.encoder.cancelCallCount, 1)
    }

    func testSlowFirstCallbackRetainsSecondFieldAndPrioritizesItBeforeLaterBatch() throws {
        let harness = try BranchHarness(capacity: 4)
        harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 1,
                firstSequence: 1
            )),
            generation: harness.generation
        )
        harness.branch.receive(
            .batch(try harness.makeRawBatch(
                accessUnitID: 2,
                sequence: 3,
                presentationTimeStamp: CMTime(value: 1, timescale: 25)
            )),
            generation: harness.generation
        )
        harness.drain()

        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.sequenceNumber), [1, 2])
        XCTAssertEqual(harness.leaseRecorder.totalReleaseCount, 0)

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.sequenceNumber), [1, 2, 3])
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 1), 1)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 2), 0)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 3), 0)
        XCTAssertEqual(harness.leaseRecorder.maximumLiveCount, 3)

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.sequenceNumber), [1, 2, 3])
        XCTAssertEqual(harness.outputs.map(\.sequenceNumber), [1, 2])
    }

    func testFrozenFormatRejectsWholeBatchBeforeAnyFrameIsSubmitted() throws {
        let harness = try BranchHarness(capacity: 4,
            outputFrameRate: MediaRational(num: 50, den: 1))
        let changedMetadata = harness.makeMetadata(
            sampleAspectRatio: MediaRational(num: 1, den: 1),
            contentLightLevelInfo: Data([9, 8, 7, 6])
        )
        let batch = try harness.makeYADIFBatch(
            accessUnitID: 5,
            firstSequence: 20,
            metadata: changedMetadata
        )

        harness.branch.receive(.batch(batch), generation: harness.generation)
        harness.drain()

        XCTAssertTrue(harness.encoder.submittedFrames.isEmpty)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 20), 0)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 21), 0)
        XCTAssertEqual(harness.branch.terminal, .failed(.inputFormatChanged))
    }

    func testFrozenFormatAcceptsMissingDecodedColorAttachmentsWhenStreamSignatureIsKnown() throws {
        let harness = try BranchHarness(capacity: 4)
        let reference = harness.makeMetadata()
        let missingColorAttachments = VideoFormatMetadata(
            dimensions: reference.dimensions,
            bitDepth: reference.bitDepth,
            range: reference.range,
            matrix: .unknown,
            transfer: .unknown,
            primaries: .unknown,
            cleanAperture: nil,
            chromaLocation: .init(topField: nil, bottomField: nil),
            hdrStaticMetadata: .init(
                masteringDisplayColorVolume: nil,
                contentLightLevelInfo: nil
            ),
            sampleAspectRatio: nil
        )

        harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 6,
                firstSequence: 30,
                metadata: missingColorAttachments
            )),
            generation: harness.generation
        )
        harness.drain()

        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.sequenceNumber), [30, 31],
                       "缺失的 decoded attachment 不能覆盖码流冻结的已知色彩签名")
        let submitted = try XCTUnwrap(harness.encoder.submittedFrames.first?.pixelBuffer)
        XCTAssertEqual(
            CVBufferCopyAttachment(submitted, kCVImageBufferColorPrimariesKey, nil) as? String,
            kCVImageBufferColorPrimaries_ITU_R_2020 as String
        )
        XCTAssertEqual(
            CVBufferCopyAttachment(submitted, kCVImageBufferTransferFunctionKey, nil) as? String,
            kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        )
        XCTAssertEqual(
            CVBufferCopyAttachment(submitted, kCVImageBufferYCbCrMatrixKey, nil) as? String,
            kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
        )
        XCTAssertNotNil(
            CVBufferCopyAttachment(submitted, kCVImageBufferPixelAspectRatioKey, nil),
            "进入严格 VT 编码器前必须把码流冻结的 SAR 物化到 surface"
        )
        XCTAssertNotNil(
            CVBufferCopyAttachment(submitted, kCVImageBufferMasteringDisplayColorVolumeKey, nil),
            "进入严格 VT 编码器前必须把码流冻结的 HDR 静态元数据物化到 surface"
        )
        XCTAssertNil(harness.branch.terminal)
    }

    func testStaleGenerationBatchIsReleasedWithoutPoisoningCurrentGeneration() throws {
        let harness = try BranchHarness(capacity: 4)
        let staleGeneration = MediaGeneration(rawValue: harness.generation.rawValue - 1)
        harness.branch.receive(
            .batch(try harness.makeRawBatch(
                accessUnitID: 1,
                sequence: 1,
                generation: staleGeneration
            )),
            generation: staleGeneration
        )
        harness.branch.receive(
            .batch(try harness.makeRawBatch(
                accessUnitID: 2,
                sequence: 2
            )),
            generation: harness.generation
        )
        harness.drain()

        XCTAssertEqual(harness.encoder.submittedFrames.map(\.identity.sequenceNumber), [2])
        XCTAssertNil(harness.branch.terminal)
        XCTAssertEqual(harness.leaseRecorder.acquisitionCount(for: 1), 0)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 1), 0)

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.outputs.map(\.sequenceNumber), [2])
    }
}
