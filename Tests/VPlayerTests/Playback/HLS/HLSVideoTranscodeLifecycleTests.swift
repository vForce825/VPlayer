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

final class HLSVideoTranscodeLifecycleTests: XCTestCase {
    func testVideoOwnerInitialFormatKeepsInputGenerationAndAcceptsFirstAccessUnit() throws {
        let generation = MediaGeneration(rawValue: 9)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let branch = HLSVideoTranscodeBranch(
            generation: generation,
            inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 1,
            encoder: encoder,
            outputSink: { _ in }
        )
        let owner = HLSVideoBranch(
            executor: PlaybackSerialExecutor(label: "org.vplayer.tests.hls-video-owner"),
            decoderFactory: { _, sink in
                let decoder = OwnerVideoDecoder(eventSink: sink)
                decoderBox.decoder = decoder
                return decoder
            },
            passthrough: PassthroughVideoProcessor(),
            yadif: OwnerYADIFProcessor(),
            probe: nil,
            initialGeneration: generation,
            transcodeBranch: branch
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())

        let accepted = expectation(description: "first access unit accepted")
        owner.submit(try PlaybackFakeMedia.accessUnit(
            id: 1, generation: generation, randomAccess: true
        )) { result in
            XCTAssertTrue(result)
            accepted.fulfill()
        }
        wait(for: [accepted], timeout: 2)
        XCTAssertEqual(decoderBox.decoder?.decodedAccessUnitIDs, [1])
    }

    func testVideoOwnerNaturalEOFWaitsForEncoderFinishReceipt() throws {
        let generation = MediaGeneration(rawValue: 9)
        let queue = FakeMetalCommandQueue()
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let transcode = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2, encoder: encoder,
            outputSink: { envelope in envelope.withBorrowedOutput { _ in } }
        )
        let factory = OwnerFactoryProbe()
        let owner = HLSVideoBranch(
            executor: PlaybackSerialExecutor(label: "org.vplayer.tests.hls-video-owner.real-eof"),
            decoderFactory: { provider, sink in
                let decoder = OwnerVideoDecoder(eventSink: sink, surfaceAdmission: provider)
                decoderBox.decoder = decoder
                return decoder
            },
            passthrough: PassthroughVideoProcessor(), yadif: OwnerYADIFProcessor(),
            yadifFactory: { allocator in
                let processor = try! YADIFProcessor(
                    commandSubmitter: queue, surfacePool: ProgressiveSurfacePool(),
                    outputAllocator: { try! allocator.allocate(matching: $0) },
                    // 只有一个 ready/window 槽：native EOF 放出 normalizer 两个
                    // tail 时，第三原帧必须经 owner FIFO 等待容量唤醒后重试。
                    clock: OwnerYADIFClock(), maximumInFlight: 1, maximumPendingFrames: 1
                )
                factory.store(processor)
                return processor
            }, probe: nil, initialGeneration: generation, transcodeBranch: transcode
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner.observeAudioTimelineOrigin(.zero)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        for id in UInt64(1)...3 {
            try OwnerVideoTestSupport.submit(owner, id: id, generation: generation, expected: true)
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            decoder.decodedAccessUnitIDs == [1, 2, 3]
        })
        decoder.holdNextNaturalDrain()
        let finished = expectation(description: "自然 EOF 取得 encoder receipt")
        owner.finishNaturally { result in
            guard case .success = result else {
                return XCTFail("自然 EOF 必须交付真实 encoder receipt，而非终态快照")
            }
            finished.fulfill()
        }
        try OwnerVideoTestSupport.submit(owner, id: 4, generation: generation, expected: false)
        for id in UInt64(1)...3 {
            decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
                id: id, generation: generation,
                pts: CMTime(value: Int64(id - 1), timescale: 25), interlaced: true
            ))
            decoder.complete(id: id)
        }
        XCTAssertFalse(OwnerVideoTestSupport.eventually(timeout: 0.1) {
            queue.pendingSubmissionCount > 0
        }, "native drain receipt 前，normalizer 的两个尾帧不得伪造完成")
        decoder.completeNaturalDrain()
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            factory.processor != nil && queue.pendingSubmissionCount == 1
        }, "normalizer 的两个尾帧不能在 native drain 前被跳过")
        for (jobIndex, accessUnitID) in [UInt64(1), 2, 3].enumerated() {
            XCTAssertTrue(OwnerVideoTestSupport.eventually {
                queue.pendingSubmissionCount == 1
            }, "第 \(jobIndex + 1) 个 normalizer/YADIF job 必须等待真实 GPU 完成")
            queue.completeNext(.completed)
            XCTAssertTrue(OwnerVideoTestSupport.eventually {
                encoder.submittedFrames.count == jobIndex * 2 + 2
            })
            XCTAssertEqual(
                encoder.submittedFrames.suffix(2).map(\.identity.accessUnitID),
                [accessUnitID, accessUnitID],
                "25i 的上下两个场必须成对进入编码器"
            )
            XCTAssertFalse(OwnerVideoTestSupport.eventually(timeout: 0.1) {
                encoder.finishCallCount > 0
            }, "任一双场仍在 encoder 时不得提前完成 EOF")
            encoder.completeFirstSuccessfully()
            XCTAssertEqual(encoder.submittedFrames.count, jobIndex * 2 + 2)
            encoder.completeFirstSuccessfully()
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually(timeout: 2) {
            encoder.finishCallCount > 0
        })
        XCTAssertEqual(encoder.finishCallCount, 1)
        encoder.completeFinishSuccessfully()
        wait(for: [finished], timeout: 2)
        XCTAssertEqual(encoder.submittedFrames.map(\.identity.accessUnitID), [1, 1, 2, 2, 3, 3],
                       "normalizer 尾、FIFO、bridge 与 encoder 必须完整保留双场顺序")
        XCTAssertEqual(factory.processor?.metricsSnapshot.gpuQueueFullDropCount, 0,
                       "owner FIFO 重试不能退化为 display 路径的 GPU 压力丢帧")
        let retired = expectation(description: "自然 EOF 后读取 encoder 实际完成事实")
        owner.retire(emergency: false) { receipt in
            XCTAssertTrue(receipt); retired.fulfill()
        }
        wait(for: [retired], timeout: 2)
        let repeated = expectation(description: "保存的自然 EOF 退休 receipt 可重复读取")
        owner.retire(emergency: false) { receipt in
            XCTAssertTrue(receipt); repeated.fulfill()
        }
        wait(for: [repeated], timeout: 2)
        XCTAssertEqual(encoder.cancelCallCount, 1,
                       "自然 EOF 已完成 native work 后不得重发 encoder cancel")
    }

    func testVideoOwnerBackpressureClosesDecoderAdmissionAndRetriesFIFO() throws {
        let generation = MediaGeneration(rawValue: 9)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let yadif = OwnerYADIFProcessor()
        let transcode = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2, encoder: encoder,
            outputSink: { envelope in envelope.withBorrowedOutput { _ in } }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: transcode, yadif: yadif
        )
        // 真实压测需要 HLS coordinator 走 YADIF；以 track 的已知场序驱动，不能
        // 依赖 16×16 fake pixel buffer 的 attachment 猜测。
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner.observeAudioTimelineOrigin(.zero)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        for id in UInt64(1)...5 {
            try OwnerVideoTestSupport.submit(owner, id: id, generation: generation, expected: true)
            decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
                id: id, generation: generation,
                pts: CMTime(value: Int64(id - 1), timescale: 25), interlaced: true
            ))
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            yadif.pendingCount == 3
        })
        yadif.completeFirstWithTwoFields()
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            encoder.submittedFrames.map(\.identity.accessUnitID) == [1, 1]
        })
        yadif.completeFirstWithTwoFields()
        XCTAssertTrue(OwnerVideoTestSupport.eventually { !owner.hasOpenInputAdmission })
        try OwnerVideoTestSupport.submit(owner, id: 6, generation: generation, expected: false)
        // 原子双场占满 branch 两格。第一场 retirement 后仍放不下下一原子 pair；
        // 第二场真实退休才会由 bridge 接纳完整 retry pair 并重开上游。
        encoder.completeFirstSuccessfully()
        XCTAssertEqual(encoder.submittedFrames.map(\.identity.accessUnitID), [1, 1])
        encoder.completeFirstSuccessfully()
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            encoder.submittedFrames.map(\.identity.accessUnitID) == [1, 1, 2, 2]
        })
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        try OwnerVideoTestSupport.submit(owner, id: 6, generation: generation, expected: true)
    }

    func testVideoOwnerNaturalEOFRejectsDuplicateAndStopCannotReviveLateDrain() throws {
        let generation = MediaGeneration(rawValue: 41)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2, encoder: encoder, outputSink: { _ in }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner.observeAudioTimelineOrigin(.zero)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        decoder.holdNextNaturalDrain()

        let firstEOF = expectation(description: "首个 EOF 被 stop 取消")
        owner.finishNaturally { result in
            guard case .failure(.cancelled) = result else {
                return XCTFail("stop 必须取消未完成 EOF")
            }
            firstEOF.fulfill()
        }
        let duplicateEOF = expectation(description: "重复 EOF 被有界拒绝")
        owner.finishNaturally { result in
            guard case .failure(.cancelled) = result else {
                return XCTFail("重复 EOF 不能创建第二个可完成 waiter")
            }
            duplicateEOF.fulfill()
        }
        wait(for: [duplicateEOF], timeout: 2)
        owner.stop(emergency: false)
        wait(for: [firstEOF], timeout: 2)
        decoder.completeNaturalDrain()
        XCTAssertFalse(OwnerVideoTestSupport.eventually(timeout: 0.1) { encoder.finishCallCount > 0 },
                       "stop 后迟到 native drain 不得进入 encoder finish")

        let replacementDecoderBox = OwnerDecoderBox()
        let replacementEncoder = BranchFakeVideoEncoder()
        let replacement = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: replacementDecoderBox,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 2, encoder: replacementEncoder, outputSink: { _ in }
            )
        )
        replacement.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        replacement.observeAudioTimelineOrigin(.zero)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { replacement.hasOpenInputAdmission })
        try OwnerVideoTestSupport.submit(replacement, id: 1, generation: generation, expected: true)
        _ = try XCTUnwrap(replacementDecoderBox.decoder)
        let replacedEOF = expectation(description: "换代取消已进入 encoder 的旧 EOF")
        let replacementResults = BranchFinishRecorder()
        replacement.finishNaturally { result in
            replacementResults.record(result)
            guard case .failure = result else {
                return XCTFail("格式换代不得确认旧 EOF")
            }
            replacedEOF.fulfill()
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            replacementEncoder.finishCallCount == 1
        }, "native/YADIF 已真实退休后才会进入 encoder finish")
        replacement.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        wait(for: [replacedEOF], timeout: 2)
        replacementEncoder.completeFinishSuccessfully()
        XCTAssertTrue(OwnerVideoTestSupport.eventually(timeout: 0.1) {
            replacementResults.values.count == 1
        }, "换代完成后迟到 encoder receipt 不得补发第二次成功")
        XCTAssertEqual(replacementResults.failures.count, 1)
    }

    func testVideoOwnerNaturalEOFAcceptsConfiguredAccessUnitBeforeNativeDrain() throws {
        let generation = MediaGeneration(rawValue: 42)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2, encoder: encoder, outputSink: { _ in }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch
        )
        let decoder = try XCTUnwrap(decoderBox.decoder)
        decoder.holdNextConfiguration()
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        decoder.holdNextNaturalDrain()
        owner.finishNaturally { _ in }
        decoder.completePendingConfiguration()
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            decoder.decodedAccessUnitIDs == [1]
        }, "EOF 不得跳过已接纳的配置 AU")
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            decoder.naturalDrainTransitionCount == 1
        }, "配置完成并提交 native decode 后才允许开始自然 drain")
        XCTAssertEqual(decoder.eventTimeline, ["decode:1", "drain"],
                       "自然 EOF 必须先消费配置中的 AU，再启动 native drain")
        decoder.completeNaturalDrain()
        owner.stop(emergency: false)
    }

    func testVideoOwnerFatalFailureDuringNativeDrainRevokesEOFBeforeLateDrain() throws {
        let generation = MediaGeneration(rawValue: 43)
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.hls-video-owner.fatal-native")
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2, encoder: encoder, outputSink: { _ in }
        )
        let fatalObserved = expectation(description: "真实 fatal 经 coordinator hook 到达 failureSink")
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch,
            executor: executor,
            failureSink: { _, observedGeneration in
                XCTAssertEqual(observedGeneration, generation)
                fatalObserved.fulfill()
            }
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner.observeAudioTimelineOrigin(.zero)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        decoder.holdNextNaturalDrain()
        let eofFailed = expectation(description: "native draining EOF 被 fatal 撤权")
        let results = BranchFinishRecorder()
        owner.finishNaturally { result in
            results.record(result)
            guard case .failure = result else { return XCTFail("fatal 后 EOF 不得成功") }
            eofFailed.fulfill()
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            decoder.naturalDrainTransitionCount == 1
        })
        decoder.emitFatal(.malfunction(-1))
        wait(for: [fatalObserved, eofFailed], timeout: 2)
        decoder.completeNaturalDrain()
        let lateDrainConsumed = expectation(description: "迟到 native drain 已由 owner lane 消费")
        executor.submit { lateDrainConsumed.fulfill() }
        wait(for: [lateDrainConsumed], timeout: 2)
        XCTAssertEqual(results.values.count, 1)
        XCTAssertEqual(results.failures.count, 1)
        XCTAssertEqual(encoder.finishCallCount, 0,
                       "fatal 抢先后迟到 native drain 不得进入 encoder finish")
    }

    func testVideoOwnerFatalFailureDuringEncoderFinishRevokesLateReceipt() throws {
        let generation = MediaGeneration(rawValue: 44)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        encoder.retainsLateFinishCompletion = true
        let yadif = OwnerYADIFProcessor()
        let branchWorkQueue = DispatchQueue(label: "org.vplayer.tests.hls-video-owner.fatal-receipt")
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2, encoder: encoder,
            workQueue: branchWorkQueue,
            surfaceLeaseFactory: { _ in VideoEncodingSurfaceLease {} },
            outputSink: { envelope in envelope.withBorrowedOutput { _ in } }
        )
        let fatalObserved = expectation(description: "encoder finish 时 fatal 到达 failureSink")
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch,
            yadif: yadif,
            failureSink: { _, observedGeneration in
                XCTAssertEqual(observedGeneration, generation)
                fatalObserved.fulfill()
            }
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner.observeAudioTimelineOrigin(.zero)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        let decoder = try XCTUnwrap(decoderBox.decoder)
        for id in UInt64(1)...3 {
            try OwnerVideoTestSupport.submit(owner, id: id, generation: generation, expected: true)
            decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
                id: id, generation: generation,
                pts: CMTime(value: Int64(id - 1), timescale: 25), interlaced: true
            ))
            decoder.complete(id: id)
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { yadif.pendingCount > 0 })
        yadif.completeFirstWithTwoFields()
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.submittedFrames.count == 2 })

        let eofFailed = expectation(description: "encoder finishing EOF 被 fatal 撤权")
        let results = BranchFinishRecorder()
        owner.finishNaturally { result in
            results.record(result)
            guard case .failure = result else { return XCTFail("fatal 后旧 encoder receipt 不得成功") }
            eofFailed.fulfill()
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually(timeout: 2) {
            if encoder.finishCallCount > 0 { return true }
            encoder.completeFirstSuccessfully()
            return false
        }, "至少一个真实双场已通过 bridge/encoder 后才进入 finish receipt")
        decoder.emitFatal(.malfunction(-1))
        wait(for: [fatalObserved, eofFailed], timeout: 2)
        encoder.deliverRetainedLateFinishSuccessfully()
        let lateReceiptConsumed = expectation(description: "迟到 encoder receipt 已由 branch queue 消费")
        branchWorkQueue.async { lateReceiptConsumed.fulfill() }
        wait(for: [lateReceiptConsumed], timeout: 2)
        XCTAssertEqual(results.values.count, 1)
        XCTAssertEqual(results.failures.count, 1)
    }

    func testVideoOwnerObservesEncoderFailureWithoutWaitingForAnotherBatch() throws {
        let generation = MediaGeneration(rawValue: 46)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let yadif = OwnerYADIFProcessor()
        let branch = HLSVideoTranscodeBranch(
            generation: generation,
            inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2,
            encoder: encoder,
            outputSink: { _ in }
        )
        let failureObserved = expectation(
            description: "编码器终态无需等待下一批即可到达 owner"
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation,
            decoderBox: decoderBox,
            transcodeBranch: branch,
            yadif: yadif,
            failureSink: { error, observedGeneration in
                XCTAssertEqual(observedGeneration, generation)
                let message = PlaybackController.failure(for: error).userMessage
                XCTAssertTrue(message.contains("HLS.Encoder.Native"), message)
                XCTAssertTrue(message.contains("-22"), message)
                XCTAssertTrue(message.contains("原始编码器异常"), message)
                guard case .unexpected(_, let diagnostic) = error else {
                    return XCTFail("HLS 分支应保留原始类型快照，实际为 \(error)")
                }
                XCTAssertEqual(diagnostic.typeName, String(reflecting: NSError.self))
                failureObserved.fulfill()
            }
        )
        owner.replaceFormat(
            try PlaybackFakeMedia.videoFormat(),
            streamFieldOrder: .tt
        )
        owner.observeAudioTimelineOrigin(.zero)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        let decoder = try XCTUnwrap(decoderBox.decoder)
        for id in UInt64(1)...3 {
            try OwnerVideoTestSupport.submit(
                owner,
                id: id,
                generation: generation,
                expected: true
            )
            decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
                id: id,
                generation: generation,
                pts: CMTime(value: Int64(id - 1), timescale: 25),
                interlaced: true
            ))
            decoder.complete(id: id)
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { yadif.pendingCount > 0 })
        yadif.completeFirstWithTwoFields()
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            !encoder.submittedFrames.isEmpty
        })

        encoder.completeFirst(with: .failure(.unexpected(ErrorDiagnosticSnapshot(
            NSError(domain: "HLS.Encoder.Native", code: -22,
                userInfo: [NSLocalizedDescriptionKey: "原始编码器异常"])
        ))))

        wait(for: [failureObserved], timeout: 2)
        XCTAssertFalse(owner.hasOpenInputAdmission)
    }

    func testVideoOwnerFatalDecoderEventCancelsBranchAndRejectsLaterInput() throws {
        let generation = MediaGeneration(rawValue: 9)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 1, encoder: encoder, outputSink: { _ in }
        )
        let failed = expectation(description: "owner failure observed")
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch,
            failureSink: { _, observedGeneration in
                XCTAssertEqual(observedGeneration, generation)
                failed.fulfill()
            }
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        try XCTUnwrap(decoderBox.decoder).emitFatal(.malfunction(-1))
        wait(for: [failed], timeout: 2)
        try OwnerVideoTestSupport.submit(owner, id: 2, generation: generation, expected: false)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { branch.terminal == .cancelled })
        let laterRetirement = expectation(description: "fatal 首次 noop 后读取同一真实退休 receipt")
        owner.retire(emergency: false) { receipt in
            XCTAssertTrue(receipt)
            laterRetirement.fulfill()
        }
        wait(for: [laterRetirement], timeout: 2)
        XCTAssertEqual(encoder.cancelCallCount, 1,
                       "fatal 和后续 bundle caller 不得各自发起 native cancel")
    }

    func testVideoOwnerRetirementSharesOneActualEncoderReceiptWithLaterBundleCaller() throws {
        let generation = MediaGeneration(rawValue: 45)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        encoder.delaysCancelCompletion = true
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 1, encoder: encoder, outputSink: { _ in }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch
        )
        let first = expectation(description: "首个 owner 停在实际 encoder receipt 后确认")
        let duplicate = expectation(description: "在途重复申请明确拒绝")
        owner.retire(emergency: false) { XCTAssertTrue($0); first.fulfill() }
        owner.retire(emergency: false) { XCTAssertFalse($0); duplicate.fulfill() }
        wait(for: [duplicate], timeout: 2)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.cancelCallCount == 1 },
                      "重复拒绝只说明 context 已安装；必须等 owner 的实际链到达 encoder")
        encoder.completeFirstDelayedSuccessfully()
        wait(for: [first], timeout: 2)

        let later = expectation(description: "正式 bundle 读取同一实际成功 receipt")
        owner.retire(emergency: false) { XCTAssertTrue($0); later.fulfill() }
        wait(for: [later], timeout: 2)
        XCTAssertEqual(encoder.cancelCallCount, 1, "后续读取不得重发 native cancel")
    }

    func testVideoOwnerRetirementKeepsOwnerAliveUntilHeldEncoderReceiptThenReleasesIt() throws {
        let generation = MediaGeneration(rawValue: 46)
        let encoder = BranchFakeVideoEncoder()
        encoder.delaysCancelCompletion = true
        var owner: HLSVideoBranch? = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: OwnerDecoderBox(),
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1, encoder: encoder, outputSink: { _ in }
            )
        )
        let weakOwner = OwnerWeakReference(owner)
        let retired = expectation(description: "持有 encoder receipt 后确认")
        owner?.retire(emergency: false) { XCTAssertTrue($0); retired.fulfill() }
        owner = nil
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.cancelCallCount == 1 })
        XCTAssertNotNil(weakOwner.value, "唯一 RetirementContext 必须强持 owner")
        encoder.completeFirstDelayedSuccessfully()
        wait(for: [retired], timeout: 2)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { weakOwner.value == nil })
    }

    func testVideoOwnerNativeRetirementFailureStillCancelsEncoderAndKeepsUnconfirmedOwner() throws {
        let generation = MediaGeneration(rawValue: 49)
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        encoder.delaysCancelCompletion = true
        let yadif = OwnerYADIFProcessor()
        var owner: HLSVideoBranch? = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1, encoder: encoder, outputSink: { _ in }
            ), yadif: yadif
        )
        let decoder = try XCTUnwrap(decoderBox.decoder)
        decoder.holdNextRetirement()
        let results = OwnerRetirementResults()
        owner?.retire(emergency: false) { results.append($0) }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { decoder.isRetirementHeld })
        decoder.completeRetirement(.failed(.malfunction(-1)))
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.cancelCallCount == 1 },
                      "native failure 仍必须经过 YADIF barrier 到 encoder cancel")
        XCTAssertEqual(yadif.drainCallCount, 1)
        XCTAssertTrue(results.values.isEmpty)
        let weakOwner = OwnerWeakReference(owner)
        owner = nil
        XCTAssertNotNil(weakOwner.value, "未确认 context 必须保留 owner")
        encoder.completeFirstDelayedSuccessfully()
        XCTAssertTrue(OwnerVideoTestSupport.eventually { results.values == [false] })
        XCTAssertNotNil(weakOwner.value, "false 不能为求回零丢失未确认 owner")
        let repeated = expectation(description: "未确认退休重复请求明确失败")
        weakOwner.value?.retire(emergency: false) { receipt in
            XCTAssertFalse(receipt); repeated.fulfill()
        }
        wait(for: [repeated], timeout: 2)
        XCTAssertEqual(encoder.cancelCallCount, 1)
    }

    func testVideoOwnerRetirementWaitsForHeldNativeGPUAndEncoderReceipts() throws {
        let generation = MediaGeneration(rawValue: 47)
        let queue = FakeMetalCommandQueue()
        let decoderBox = OwnerDecoderBox()
        let encoder = BranchFakeVideoEncoder()
        encoder.delaysCancelCompletion = true
        let factory = OwnerFactoryProbe()
        let ownerLane = PlaybackSerialExecutor(label: "org.vplayer.tests.retirement.real-yadif")
        let owner = HLSVideoBranch(
            executor: ownerLane,
            decoderFactory: { provider, sink in
                let decoder = OwnerVideoDecoder(eventSink: sink, surfaceAdmission: provider)
                decoderBox.decoder = decoder; return decoder
            }, passthrough: PassthroughVideoProcessor(), yadif: OwnerYADIFProcessor(),
            yadifFactory: { allocator in
                let processor = try! YADIFProcessor(
                    commandSubmitter: queue, surfacePool: ProgressiveSurfacePool(),
                    outputAllocator: { try! allocator.allocate(matching: $0) },
                    clock: OwnerYADIFClock(), maximumInFlight: 1, maximumPendingFrames: 4
                )
                factory.store(processor); return processor
            }, probe: nil, initialGeneration: generation,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 2, encoder: encoder, outputSink: { _ in }
            )
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: .tt)
        owner.observeAudioTimelineOrigin(.zero)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission })
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        for index in 0..<4 {
            decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
                id: 1, generation: generation,
                pts: CMTime(value: Int64(index), timescale: 25), interlaced: true
            ))
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { queue.pendingSubmissionCount == 1 })
        decoder.holdNextRetirement()
        let results = OwnerRetirementResults()
        owner.retire(emergency: false) { results.append($0) }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { decoder.isRetirementHeld })
        let nativeBarrier = expectation(description: "native held 后 owner lane 已消费")
        ownerLane.submit { XCTAssertTrue(results.values.isEmpty); nativeBarrier.fulfill() }
        wait(for: [nativeBarrier], timeout: 2)
        decoder.completeRetirement()
        let gpuBarrier = expectation(description: "native receipt 后 GPU barrier 尚未完成")
        ownerLane.submit {
            XCTAssertTrue(results.values.isEmpty); XCTAssertEqual(encoder.cancelCallCount, 0)
            gpuBarrier.fulfill()
        }
        wait(for: [gpuBarrier], timeout: 2)
        queue.completeNext(.completed)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.cancelCallCount == 1 })
        XCTAssertTrue(results.values.isEmpty, "encoder fake 的 terminal 不能代替 native receipt")
        encoder.completeFirstDelayedSuccessfully()
        XCTAssertTrue(OwnerVideoTestSupport.eventually { results.values == [true] })
    }

    func testVideoOwnerStopRetainsInputChargeUntilMatchingCompletionAndIgnoresOldIdentity() throws {
        let generation = MediaGeneration(rawValue: 9)
        let ledger = HLSDeliveryApplicationChargeLedger(
            fixedBookkeepingChargeBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes - 20_000
        )
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let decoderBox = OwnerDecoderBox()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 1, encoder: BranchFakeVideoEncoder(), outputSink: { _ in }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch,
            inputAdmission: inputAdmission
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let baselineCharge = ledger.chargedBytes
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        owner.stop(emergency: false)
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "stop 只请求 native 退休，不能提前退提交中的 AU 费用")
        decoder.complete(id: 1)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes == baselineCharge })
        decoder.complete(id: 1)
        XCTAssertEqual(ledger.chargedBytes, baselineCharge)
    }

    func testVideoOwnerConfigurationFailureReturnsPrepaidLeaseAndNotifiesWaitingProducer() throws {
        let generation = MediaGeneration(rawValue: 9)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let decoderBox = OwnerDecoderBox()
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation,
            decoderBox: decoderBox,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation,
                inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1,
                encoder: BranchFakeVideoEncoder(),
                outputSink: { _ in }
            ),
            inputAdmission: inputAdmission
        )
        let decoder = try XCTUnwrap(decoderBox.decoder)
        decoder.holdNextConfiguration()
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())

        let wakeup = HLSVideoInputCapacityWakeup()
        owner.installInputCapacityWakeup(wakeup)
        XCTAssertTrue(wakeup.wait(timeout: 2), "消费注册时的初始可用唤醒")
        let accepted = expectation(description: "configuration submission owns the lease")
        owner.submit(try PlaybackFakeMedia.accessUnit(id: 1, generation: generation, randomAccess: true)) {
            XCTAssertTrue($0)
            accepted.fulfill()
        }
        wait(for: [accepted], timeout: 2)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        XCTAssertTrue(wakeup.wait(timeout: 2), "消费配置关闭准入时的唤醒")

        let producerWoken = expectation(description: "producer lane 读取配置失败后的取消状态")
        DispatchQueue(label: "org.vplayer.tests.hls-video-owner.configuration-failure-producer").async {
            while owner.inputCapacityState != .cancelled {
                XCTAssertTrue(wakeup.wait(timeout: 2))
            }
            XCTAssertEqual(owner.inputCapacityState, .cancelled)
            producerWoken.fulfill()
        }

        decoder.failPendingConfiguration()
        wait(for: [producerWoken], timeout: 2)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes == 0 })
    }

    func testVideoOwnerStopBeforeNativeConfigurationReturnsPrepaidLease() throws {
        let generation = MediaGeneration(rawValue: 9)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let decoderBox = OwnerDecoderBox()
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation,
            decoderBox: decoderBox,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation,
                inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1,
                encoder: BranchFakeVideoEncoder(),
                outputSink: { _ in }
            ),
            inputAdmission: inputAdmission
        )
        let decoder = try XCTUnwrap(decoderBox.decoder)
        decoder.holdNextConfiguration()
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())

        let accepted = expectation(description: "配置中的 AU 已由 owner 持有")
        owner.submit(try PlaybackFakeMedia.accessUnit(id: 1, generation: generation, randomAccess: true)) {
            XCTAssertTrue($0)
            accepted.fulfill()
        }
        wait(for: [accepted], timeout: 2)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)

        owner.stop(emergency: false)

        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes == 0 },
                      "未交 native 的配置 AU 在停止时必须以 pending identity 精确退费")
    }

    func testVideoOwnerSynchronousDecodeThrowReturnsPrepaidLease() throws {
        let generation = MediaGeneration(rawValue: 9)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let decoderBox = OwnerDecoderBox()
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation,
            decoderBox: decoderBox,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation,
                inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1,
                encoder: BranchFakeVideoEncoder(),
                outputSink: { _ in }
            ),
            inputAdmission: inputAdmission
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        try XCTUnwrap(decoderBox.decoder).complete(id: 1)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes == 0 })

        let decoder = try XCTUnwrap(decoderBox.decoder)
        let wakeup = HLSVideoInputCapacityWakeup()
        owner.installInputCapacityWakeup(wakeup)
        XCTAssertTrue(wakeup.wait(timeout: 2), "先消费注册产生的初始可用通知")
        decoder.failNextDecode(with: .badData(-1))
        let rejected = expectation(description: "同步 decoder 拒绝有明确分类")
        owner.submitClassified(try PlaybackFakeMedia.accessUnit(
            id: 2, generation: generation, randomAccess: true
        )) { disposition in
            XCTAssertEqual(disposition, .discardedByDecoder)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 2)
        XCTAssertTrue(wakeup.wait(timeout: 2),
            "同步拒绝归还 pending 输入槽后必须唤醒生产者重新检查容量")
        XCTAssertEqual(ledger.chargedBytes, 0,
                       "同步 throw 没有 native completion，pending lease 必须由拒绝路径归还")
    }

    func testVideoOwnerConfigurationTimeoutReturnsPrepaidLease() throws {
        let generation = MediaGeneration(rawValue: 9)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let deadline = OwnerTransitionDeadline()
        let decoderBox = OwnerDecoderBox()
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation,
            decoderBox: decoderBox,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation,
                inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1,
                encoder: BranchFakeVideoEncoder(),
                outputSink: { _ in }
            ),
            inputAdmission: inputAdmission,
            decoderTransitionDeadline: .milliseconds(1),
            decoderTransitionDeadlineScheduler: { _, operation in deadline.install(operation) }
        )
        let decoder = try XCTUnwrap(decoderBox.decoder)
        decoder.holdNextConfiguration()
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)

        deadline.fire()

        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes == 0 })
        XCTAssertEqual(owner.inputCapacityState, .cancelled)
    }

    func testVideoOwnerLateAvailableWakeupReadsCurrentCancelledState() throws {
        let generation = MediaGeneration(rawValue: 9)
        let decoderBox = OwnerDecoderBox()
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation,
            decoderBox: decoderBox,
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation,
                inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1,
                encoder: BranchFakeVideoEncoder(),
                outputSink: { _ in }
            )
        )
        let wakeup = HLSVideoInputCapacityWakeup()
        owner.installInputCapacityWakeup(wakeup)
        XCTAssertTrue(wakeup.wait(timeout: 2), "消费注册时的初始可用唤醒")
        let producerLane = DispatchQueue(label: "org.vplayer.tests.hls-video-owner.late-wakeup")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let observed = expectation(description: "producer 在迟到唤醒后读取取消状态")
        producerLane.async {
            entered.signal()
            release.wait()
            XCTAssertTrue(wakeup.wait(timeout: 2))
            XCTAssertEqual(owner.inputCapacityState, .cancelled)
            observed.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)

        owner.stop(emergency: false)
        release.signal()

        wait(for: [observed], timeout: 2)
    }

    func testVideoOwnerStopSignalsBlockedProducerWithoutBlockingAndReleasesOwner() throws {
        let generation = MediaGeneration(rawValue: 9)
        let wakeup = HLSVideoInputCapacityWakeup()
        var owner: HLSVideoBranch? = OwnerVideoTestSupport.makeOwner(
            generation: generation,
            decoderBox: OwnerDecoderBox(),
            transcodeBranch: HLSVideoTranscodeBranch(
                generation: generation,
                inputFormat: OwnerVideoTestSupport.inputFormat,
                maximumPendingFrameCount: 1,
                encoder: BranchFakeVideoEncoder(),
                outputSink: { _ in }
            )
        )
        let releasedOwner = OwnerWeakReference(owner)
        owner?.installInputCapacityWakeup(wakeup)
        XCTAssertTrue(wakeup.wait(timeout: 2), "消费注册时的初始可用唤醒")

        let producerLane = DispatchQueue(label: "org.vplayer.tests.hls-video-owner.blocked-producer")
        let producerEntered = DispatchSemaphore(value: 0)
        let producerReleased = expectation(description: "阻塞 producer 被 stop 唤醒")
        producerLane.async { [weak owner] in
            producerEntered.signal()
            XCTAssertTrue(wakeup.wait(timeout: 2))
            XCTAssertEqual(owner?.inputCapacityState, .cancelled)
            producerReleased.fulfill()
        }
        XCTAssertEqual(producerEntered.wait(timeout: .now() + 2), .success)

        let started = Date()
        owner?.stop(emergency: false)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1,
                          "owner/control lane 只 signal，不能等待 producer")
        wait(for: [producerReleased], timeout: 2)
        owner = nil
        XCTAssertTrue(OwnerVideoTestSupport.eventually { releasedOwner.value == nil },
                      "终态信号发出后 owner 必须解除对唤醒对象的注册")
    }

    func testVideoOwnerStopKeepsQueuedPrepaidAccessUnitUntilLaneDeclinesIt() throws {
        let generation = MediaGeneration(rawValue: 9)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.hls-video-owner.stop-queued")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        executor.submit {
            entered.signal()
            release.wait()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let decoderBox = OwnerDecoderBox()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 1, encoder: BranchFakeVideoEncoder(), outputSink: { _ in }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch,
            inputAdmission: inputAdmission, executor: executor
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let declined = expectation(description: "queued AU declined after stop")
        owner.submit(try PlaybackFakeMedia.accessUnit(id: 1, generation: generation, randomAccess: true)) {
            XCTAssertFalse($0)
            declined.fulfill()
        }
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        owner.stop(emergency: false)
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "stop 不能在排队闭包仍持有 AU 时提前退输入费用")
        release.signal()
        wait(for: [declined], timeout: 2)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes == 0 })
    }

    func testVideoOwnerStopDuringNativeDecodeMovesLeaseToMatchingCompletion() throws {
        let generation = MediaGeneration(rawValue: 9)
        let ledger = HLSDeliveryApplicationChargeLedger()
        let inputAdmission = HLSDataPlaneAdmission(
            capacity: 8,
            maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
            applicationLedger: ledger
        )
        let decodeEntered = DispatchSemaphore(value: 0)
        let releaseDecode = DispatchSemaphore(value: 0)
        let decoderBox = OwnerDecoderBox()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 1, encoder: BranchFakeVideoEncoder(), outputSink: { _ in }
        )
        let owner = HLSVideoBranch(
            executor: PlaybackSerialExecutor(label: "org.vplayer.tests.hls-video-owner.stop-native"),
            decoderFactory: { _, sink in
                let decoder = OwnerVideoDecoder(
                    eventSink: sink, decodeEntered: decodeEntered, releaseDecode: releaseDecode
                )
                decoderBox.decoder = decoder
                return decoder
            },
            passthrough: PassthroughVideoProcessor(), yadif: OwnerYADIFProcessor(), probe: nil,
            initialGeneration: generation, transcodeBranch: branch, inputAdmission: inputAdmission
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let accepted = expectation(description: "native decode ownership accepted")
        owner.submit(try PlaybackFakeMedia.accessUnit(id: 1, generation: generation, randomAccess: true)) {
            XCTAssertTrue($0)
            accepted.fulfill()
        }
        XCTAssertEqual(decodeEntered.wait(timeout: .now() + 2), .success)
        owner.stop(emergency: false)
        XCTAssertGreaterThan(ledger.chargedBytes, 0,
                             "native decode 尚未返回时 stop 不得删除交接中的 lease")
        releaseDecode.signal()
        wait(for: [accepted], timeout: 2)
        XCTAssertGreaterThan(ledger.chargedBytes, 0)
        try XCTUnwrap(decoderBox.decoder).complete(id: 1)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { ledger.chargedBytes == 0 })
    }

    func testVideoOwnerDelayedYADIFCompletionEncodesWholeTwoFieldBatch() throws {
        let generation = MediaGeneration(rawValue: 9)
        let decoderBox = OwnerDecoderBox()
        let yadif = OwnerYADIFProcessor()
        let encoder = BranchFakeVideoEncoder()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2, encoder: encoder,
            outputSink: { envelope in envelope.withBorrowedOutput { _ in } }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch, yadif: yadif
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        owner.observeAudioTimelineOrigin(.zero)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        for id in UInt64(1)...6 {
            try OwnerVideoTestSupport.submit(owner, id: id, generation: generation, expected: true)
            decoder.emit(try PlaybackFakeMedia.decodedFrame(
                id: id, generation: generation,
                pts: CMTime(value: Int64(id - 1), timescale: 25), interlaced: true
            ))
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { yadif.pendingCount > 0 })
        XCTAssertTrue(encoder.submittedFrames.isEmpty,
                      "YADIF 首输入只建立参考，completion 前不得绕过为单场编码")
        yadif.completeFirstWithTwoFields()
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            encoder.submittedFrames.count == 2
        })
        XCTAssertEqual(encoder.submittedFrames.map(\.identity.accessUnitID),
                       [encoder.submittedFrames[0].identity.accessUnitID,
                        encoder.submittedFrames[0].identity.accessUnitID])
    }

    func testVideoOwnerRealYADIFStopsBeforeGPUQueuePressureAndRetriesAfterCompletion() throws {
        let generation = MediaGeneration(rawValue: 9)
        let queue = FakeMetalCommandQueue()
        let yadif = try YADIFProcessor(
            commandSubmitter: queue,
            surfacePool: ProgressiveSurfacePool(),
            clock: OwnerYADIFClock(),
            maximumInFlight: 1,
            maximumPendingFrames: 1
        )
        let decoderBox = OwnerDecoderBox()
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 100, encoder: BranchFakeVideoEncoder(), outputSink: { _ in }
        )
        let owner = OwnerVideoTestSupport.makeOwner(
            generation: generation, decoderBox: decoderBox, transcodeBranch: branch, yadif: yadif
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        owner.observeAudioTimelineOrigin(CMTime.zero)
        let decoder = try XCTUnwrap(decoderBox.decoder)

        // All eight are accepted before GPU pressure is visible. Their decoded
        // callbacks then arrive as the legal, already-prepaid tail after HLS
        // closes source admission.
        XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission },
                      "初始 decoder configure 完成前不提交第一个受费 AU")
        try OwnerVideoTestSupport.submit(owner, id: 1, generation: generation, expected: true)
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            decoder.decodedAccessUnitIDs == [1] && owner.hasOpenInputAdmission
        }, "AU1 触发的真实 decoder configure 完成后才提交后续初始 AU")
        for id in UInt64(2)...8 {
            XCTAssertTrue(OwnerVideoTestSupport.eventually { owner.hasOpenInputAdmission },
                          "后续初始 AU 必须等待真实配置/准入重开")
            try OwnerVideoTestSupport.submit(owner, id: id, generation: generation, expected: true)
        }
        for id in UInt64(1)...8 {
            decoder.emit(try PlaybackFakeMedia.decodedFrame(
                id: id, generation: generation,
                pts: CMTime(value: Int64(id - 1), timescale: 25), interlaced: true
            ))
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { queue.pendingSubmissionCount == 1 })
        try OwnerVideoTestSupport.submit(owner, id: 9, generation: generation, expected: false)
        XCTAssertEqual(yadif.metricsSnapshot.gpuQueueFullDropCount, 0)

        for _ in 0..<8 {
            queue.completeNext(.completed)
            _ = OwnerVideoTestSupport.eventually(timeout: 0.1) { queue.pendingSubmissionCount > 0 }
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually {
            queue.submittedSourceAccessUnitIDs.count >= 5
        })
        XCTAssertEqual(queue.submittedSourceAccessUnitIDs,
                       queue.submittedSourceAccessUnitIDs.sorted())
        XCTAssertEqual(yadif.metricsSnapshot.gpuQueueFullDropCount, 0)
        XCTAssertTrue(OwnerVideoTestSupport.eventually(timeout: 2) {
            queue.pendingSubmissionCount == 0
        }, "必须等待当前真实 GPU job 完成；normalizer/YADIF 尾可合法保留尚未成 job 的帧")
        for id in UInt64(1)...8 { decoder.complete(id) }
        XCTAssertTrue(OwnerVideoTestSupport.eventually(timeout: 2) { owner.hasOpenInputAdmission },
                      "matching native completion 归还输入 lease 后才允许第九 AU")
        try OwnerVideoTestSupport.submit(owner, id: 9, generation: generation, expected: true)
    }

    func testVideoOwnerFactoryRealYADIFPrepaysPairAndAdvancesAfterGPUHighWater() throws {
        let generation = MediaGeneration(rawValue: 31)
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
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: OwnerVideoTestSupport.inputFormat,
            maximumPendingFrameCount: 2,
            admission: HLSDataPlaneAdmission(
                capacity: 2,
                maximumBytes: HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes,
                applicationLedger: ledger
            ),
            encoder: encoder, outputSink: { envelope in
                envelope.withBorrowedOutput { _ in }
            }
        )
        let owner = HLSVideoBranch(
            executor: PlaybackSerialExecutor(label: "org.vplayer.tests.hls-credit.owner-factory"),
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
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat(), streamFieldOrder: CodedFieldOrder.tt)
        owner.observeAudioTimelineOrigin(CMTime.zero)
        try OwnerVideoTestSupport.submit(owner, accessUnit: accessUnit, expected: true)
        let decoder = try XCTUnwrap(decoderBox.decoder)
        for index in 0..<4 {
            decoder.emitFrame(try PlaybackFakeMedia.decodedFrame(
                id: 1, generation: generation, pts: CMTime(value: Int64(index), timescale: 25), interlaced: true
            ))
        }
        XCTAssertTrue(OwnerVideoTestSupport.eventually { factory.processor != nil && queue.pendingSubmissionCount == 1 })
        let prepaidCharge = ledger.chargedBytes
        let processor = try XCTUnwrap(factory.processor)
        XCTAssertEqual(processor.metricsSnapshot.gpuQueueFullDropCount, 0)
        queue.completeNext(.completed)
        XCTAssertTrue(OwnerVideoTestSupport.eventually { encoder.submittedFrames.count == 2 })
        XCTAssertEqual(ledger.chargedBytes, prepaidCharge,
                       "真实 pair 进入 branch 不得在同一 ledger 重复计费")
    }

    func testVideoOwnerRetainsMoreThanEightProviderTailedOutputsUntilBlockedYADIFResumesInOrder() throws {
        let generation = MediaGeneration(rawValue: 9)
        let yadif = OwnerRetryingYADIFProcessor()
        let executor = PlaybackSerialExecutor(label: "org.vplayer.tests.hls-video-owner.real-vt-multi-output")
        let submissionQueue = DispatchQueue(label: "org.vplayer.tests.hls-video-owner.real-vt-multi-output.submit")
        let api = FakeVideoToolboxAPI()
        let nativeInputFormat = VideoEncodingInputFormatSignature(
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: 16, height: 16, bitDepth: 8, range: .video,
            primaries: .unknown, transfer: .unknown, matrix: .unknown,
            cleanAperture: nil, sampleAspectRatio: nil,
            chromaLocation: .init(topField: nil, bottomField: nil),
            masteringDisplayColorVolume: nil, contentLightLevelInfo: nil
        )
        let branch = HLSVideoTranscodeBranch(
            generation: generation, inputFormat: nativeInputFormat,
            maximumPendingFrameCount: 100, encoder: BranchFakeVideoEncoder(), outputSink: { _ in }
        )
        let owner = HLSVideoBranch(
            executor: executor,
            decoderFactory: { provider, sink in
                VideoToolboxDecoder(
                    executor: executor,
                    eventSink: sink,
                    api: api,
                    tuning: .default,
                    submissionQueue: submissionQueue,
                    surfaceAdmission: provider
                )
            },
            passthrough: PassthroughVideoProcessor(), yadif: yadif, probe: nil,
            initialGeneration: generation, transcodeBranch: branch
        )
        owner.replaceFormat(try PlaybackFakeMedia.videoFormat())
        owner.observeAudioTimelineOrigin(.zero)
        try OwnerVideoTestSupport.submit(
            owner,
            accessUnit: try OwnerVideoTestSupport.interlacedAccessUnit(id: 1, generation: generation),
            expected: true
        )
        XCTAssertTrue(OwnerVideoTestSupport.eventually { api.snapshot.pendingDecodeCount == 1 })

        for outputIndex in 0..<12 {
            api.deliver(index: 0, output: VTDecodeOutput(
                status: noErr,
                infoFlags: [],
                imageBuffer: try VideoTestFactories.pixelBuffer(
                    pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    width: 16,
                    height: 16
                ),
                presentationTimeStamp: CMTime(value: Int64(outputIndex), timescale: 25),
                duration: CMTime(value: 1, timescale: 25)
            ), on: submissionQueue)
        }
        submissionQueue.sync {}

        XCTAssertEqual(yadif.submittedAccessUnitIDs, [])
        XCTAssertEqual(branch.terminal, nil, "合法迟到输出不得因旧 8 槽而 fatal")

        // normalizer 只保留两个重排序尾；其余十帧仍各自保有同一 owner/provider
        // 的 tail，因此真实 FIFO 压力超过旧上限 8，而非伪造三帧 reference window。
        for expectedCount in 1...10 {
            yadif.releaseOne()
            XCTAssertTrue(OwnerVideoTestSupport.eventually {
                yadif.submittedAccessUnitIDs.count == expectedCount
            })
        }
        XCTAssertEqual(yadif.submittedAccessUnitIDs, Array(repeating: UInt64(1), count: 10))
        XCTAssertEqual(yadif.submittedSourcePresentationTimes,
                       (0..<10).map { CMTime(value: Int64($0), timescale: 25) })
        for (index, presentationTimeStamp) in yadif.submittedPresentationTimes.enumerated() {
            XCTAssertEqual(CMTimeCompare(
                presentationTimeStamp,
                CMTime(value: Int64(index * 1_800), timescale: 90_000)
            ), 0, "normalizer 必须保持实际 field 时序，而不能仅以相同 AU ID 蒙混")
        }
    }

    func testFirstEncodedOutputBindsOriginAndHardwareProofToFirstFrame() throws {
        do {
            let harness = try BranchHarness(capacity: 2)
            harness.branch.receive(
                .batch(try harness.makeYADIFBatch(
                    accessUnitID: 1,
                    firstSequence: 1
                )),
                generation: harness.generation
            )
            harness.drain()
            harness.encoder.completeFirstSuccessfully(presentationOrigin: .raw)
            harness.drain()

            XCTAssertTrue(harness.outputs.isEmpty)
            XCTAssertEqual(
                harness.branch.terminal,
                .failed(.encoder(.unexpectedOutputFormat))
            )
        }

        do {
            let harness = try BranchHarness(capacity: 1)
            harness.branch.receive(
                .batch(try harness.makeRawBatch(
                    accessUnitID: 1,
                    sequence: 1
                )),
                generation: harness.generation
            )
            harness.drain()
            harness.encoder.completeFirstSuccessfully(
                hardwareFirstOutputIdentity: VideoEncodingFrameIdentity(
                    generation: harness.generation,
                    accessUnitID: 999,
                    sequenceNumber: 999
                )
            )
            harness.drain()

            XCTAssertTrue(harness.outputs.isEmpty)
            XCTAssertEqual(
                harness.branch.terminal,
                .failed(.encoder(.unexpectedOutputFormat))
            )
        }
    }

    func testLaterEncodedOutputCannotReplaceFrozenHardwareProof() throws {
        let harness = try BranchHarness(capacity: 2)
        harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 1,
                firstSequence: 1
            )),
            generation: harness.generation
        )
        harness.drain()
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        harness.encoder.completeFirstSuccessfully(hardwareSessionID: 100)
        harness.drain()

        XCTAssertEqual(harness.outputs.map(\.sequenceNumber), [1])
        XCTAssertEqual(
            harness.branch.terminal,
            .failed(.encoder(.unexpectedOutputFormat))
        )
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 1), 1)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 2), 1)
    }

    func testFinishReceiptMustMatchPublishedCountAndFrozenHardwareProof() throws {
        for corruption in [FinishReceiptCorruption.count, .hardwareSession] {
            let harness = try BranchHarness(capacity: 1)
            let finishRecorder = BranchFinishRecorder()
            harness.branch.receive(
                .batch(try harness.makeRawBatch(
                    accessUnitID: 1,
                    sequence: 1
                )),
                generation: harness.generation
            )
            harness.drain()
            harness.encoder.completeFirstSuccessfully()
            harness.drain()
            harness.branch.finish { finishRecorder.record($0) }
            harness.drain()

            switch corruption {
            case .count:
                harness.encoder.completeFinishSuccessfully(encodedFrameCount: 2)
            case .hardwareSession:
                harness.encoder.completeFinishSuccessfully(hardwareSessionID: 100)
            }
            harness.drain()

            XCTAssertEqual(
                harness.branch.terminal,
                .failed(.encoder(.unexpectedOutputFormat))
            )
            XCTAssertEqual(
                finishRecorder.failures,
                [.encoder(.unexpectedOutputFormat)]
            )
        }
    }

    func testEncoderFailureFailsOnceAndReleasesActiveAndQueuedLeases() throws {
        let harness = try BranchHarness(capacity: 4)
        harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 1,
                firstSequence: 1
            )),
            generation: harness.generation
        )
        harness.drain()

        harness.encoder.completeFirst(with: .failure(.callback(-12_345)))
        harness.drain()

        XCTAssertEqual(harness.branch.terminal, .failed(.encoder(.callback(-12_345))))
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 1), 1)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 2), 1)
        XCTAssertTrue(harness.outputs.isEmpty)
        XCTAssertEqual(harness.encoder.cancelCallCount, 1)
    }

    func testCancelReleasesEveryLeaseOnceAndLateCallbackCannotPublish() throws {
        let harness = try BranchHarness(capacity: 4)
        harness.encoder.retainsLateCallback = true
        harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 1,
                firstSequence: 1
            )),
            generation: harness.generation
        )
        harness.drain()

        harness.branch.cancel()
        harness.drain()
        harness.encoder.deliverRetainedLateSuccess()
        harness.drain()

        XCTAssertEqual(harness.branch.terminal, .cancelled)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 1), 1)
        XCTAssertEqual(harness.leaseRecorder.releaseCount(for: 2), 1)
        XCTAssertEqual(harness.encoder.cancelCallCount, 1)
        XCTAssertTrue(harness.outputs.isEmpty)
    }

    func testFinishDrainsAcceptedFramesThenFinishesEncoderExactlyOnce() throws {
        let harness = try BranchHarness(capacity: 4)
        let firstFinish = expectation(description: "第一个 finish 完成")
        let secondFinish = expectation(description: "第二个 finish 加入同一终结")
        let lateFinish = expectation(description: "终态 finish 复用收据")
        let finishRecorder = BranchFinishRecorder()
        harness.branch.receive(
            .batch(try harness.makeYADIFBatch(
                accessUnitID: 1,
                firstSequence: 1
            )),
            generation: harness.generation
        )
        harness.branch.finish { result in
            finishRecorder.record(result)
            firstFinish.fulfill()
        }
        harness.branch.finish { result in
            finishRecorder.record(result)
            secondFinish.fulfill()
        }
        harness.drain()
        XCTAssertEqual(harness.encoder.finishCallCount, 0)

        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.encoder.finishCallCount, 0)
        harness.encoder.completeFirstSuccessfully()
        harness.drain()
        XCTAssertEqual(harness.outputs.map(\.sequenceNumber), [1, 2])
        XCTAssertEqual(harness.encoder.finishCallCount, 1)

        harness.encoder.completeFinishSuccessfully()
        harness.drain()
        wait(for: [firstFinish, secondFinish], timeout: 1)
        XCTAssertEqual(finishRecorder.values.count, 2)
        XCTAssertEqual(harness.branch.terminal, .finished)

        harness.branch.finish { result in
            finishRecorder.record(result)
            lateFinish.fulfill()
        }
        harness.drain()
        wait(for: [lateFinish], timeout: 1)
        XCTAssertEqual(finishRecorder.values.count, 3)
        XCTAssertEqual(harness.encoder.finishCallCount, 1)
    }
}
