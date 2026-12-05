// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import VPlayerPlayback

final class VideoPipelineCoordinatorAtomicEncodingTests: XCTestCase, VideoCoordinatorTestSupport {
    func testAtomicEncodingAcceptsEveryReliableFieldOrderEvidenceSource() throws {
        enum Fixture: Equatable {
            case parser
            case formatDescription
            case pixelBuffer
            case stream
        }
        let cases: [(Fixture, FieldEvidenceSource)] = [
            (.parser, .parser),
            (.formatDescription, .formatDescription),
            (.pixelBuffer, .pixelBuffer),
            (.stream, .stream),
        ]

        for (fixture, expectedSource) in cases {
            let recorder = CoordinatorAtomicEncodingRecorder()
            let harness = makeHarness(atomicEncodingRecorder: recorder)
            let format: CMVideoFormatDescription
            if fixture == .formatDescription {
                format = try VideoTestFactories.formatDescription(
                    fieldCount: number(2),
                    detail: kCVImageBufferFieldDetailTemporalTopFirst
                )
            } else {
                format = try PlaybackFakeMedia.videoFormat()
            }
            harness.coordinator.replaceFormat(
                format,
                streamFieldOrder: fixture == .stream ? .tt : .unknown
            )
            let generation = harness.host.generation
            XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
                id: 1,
                generation: generation,
                randomAccess: true
            )))

            for id in UInt64(10)...14 {
                let parser: VideoParserMetadata
                switch fixture {
                case .parser:
                    parser = interlacedParser(parity: .top, sourcePTS90k: id * 3_600)
                case .formatDescription, .pixelBuffer:
                    parser = unorderedInterlacedParser(sourcePTS90k: id * 3_600)
                case .stream:
                    parser = unknownParser(sourcePTS90k: id * 3_600)
                }
                let frame = try decodedFrame(id: id, generation: generation, parser: parser)
                if fixture == .pixelBuffer {
                    CVBufferSetAttachment(
                        frame.pixelBuffer,
                        kCVImageBufferFieldCountKey,
                        number(2),
                        .shouldPropagate
                    )
                    CVBufferSetAttachment(
                        frame.pixelBuffer,
                        kCVImageBufferFieldDetailKey,
                        kCVImageBufferFieldDetailTemporalTopFirst,
                        .shouldPropagate
                    )
                }
                harness.coordinator.handle(decoder: harness.frameEvent(frame))
            }

            XCTAssertFalse(harness.yadif.submissions.isEmpty, "fixture: \(fixture)")
            XCTAssertTrue(harness.yadif.submissions.allSatisfy {
                $0.order.parity == .top
                    && $0.order.confidence != .assumed
                    && $0.order.source == expectedSource
            }, "fixture: \(fixture)")
            XCTAssertTrue(recorder.failures.isEmpty, "fixture: \(fixture)")
        }
    }

    func testAtomicEncodingAdmissionRetryRetainsWholeYADIFPairAndReopensOnlyAfterAcceptance() throws {
        let admission = CoordinatorAtomicAdmission(results: [.retry, .accepted])
        let harness = makeHarness(atomicEncodingAdmission: admission)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        try startMetalAttempt(harness, generation: generation,
                              randomAccessUnitID: 1, firstFrameID: 10)
        let submitted = try XCTUnwrap(harness.yadif.submissions.first)
        let first = VideoPresentationFrame(
            pixelBuffer: submitted.frame.frame.pixelBuffer,
            presentationTimeStamp: submitted.frame.presentationTimeStamp,
            duration: submitted.frame.fieldDuration,
            generation: generation,
            sequenceNumber: 100,
            sourceAccessUnitID: submitted.frame.frame.accessUnitID,
            formatMetadata: submitted.frame.frame.formatMetadata
        )
        let second = VideoPresentationFrame(
            pixelBuffer: submitted.frame.frame.pixelBuffer,
            presentationTimeStamp: CMTimeAdd(submitted.frame.presentationTimeStamp,
                                              submitted.frame.fieldDuration),
            duration: submitted.frame.fieldDuration,
            generation: generation,
            sequenceNumber: 101,
            sourceAccessUnitID: submitted.frame.frame.accessUnitID,
            formatMetadata: submitted.frame.frame.formatMetadata
        )

        harness.yadif.completeFirst(with: .produced(.init(first: first, remaining: [second])))
        XCTAssertEqual(admission.batchSequenceNumbers, [[100, 101]])
        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)
        XCTAssertEqual(harness.host.operations.suffix(1), ["close"])

        XCTAssertTrue(harness.coordinator.retryPendingAtomicEncoding())
        XCTAssertEqual(admission.batchSequenceNumbers, [[100, 101], [100, 101]],
                       "retry 必须重交同一完整双场，不能只交第二场或重新消费一场")
        XCTAssertEqual(harness.host.operations.suffix(1), ["open"])
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testAtomicEncodingRetryBlocksYADIFFIFOUntilBridgeAcceptsThenImmediatelyResumesIt() throws {
        let admission = CoordinatorAtomicAdmission(results: [.retry, .accepted])
        let ownerScheduler = SwitchableCoordinatorOwnerScheduler()
        let harness = makeHarness(
            atomicEncodingAdmission: admission,
            hookScheduler: { ownerScheduler.schedule($0) }
        )
        harness.yadif.rejectSubmissionsWhilePaused = true
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        try startMetalAttempt(harness, generation: generation,
                              randomAccessUnitID: 1, firstFrameID: 10)
        let submitted = try XCTUnwrap(harness.yadif.submissions.first)
        let first = VideoPresentationFrame(
            pixelBuffer: submitted.frame.frame.pixelBuffer,
            presentationTimeStamp: submitted.frame.presentationTimeStamp,
            duration: submitted.frame.fieldDuration,
            generation: generation,
            sequenceNumber: 100,
            sourceAccessUnitID: submitted.frame.frame.accessUnitID,
            formatMetadata: submitted.frame.frame.formatMetadata
        )
        ownerScheduler.defersOperations = true
        harness.yadif.completeFirst(with: .produced(.init(first: first)))
        XCTAssertTrue(harness.yadif.isSubmissionSchedulingPaused,
                      "GPU callback 返回前必须先暂停 YADIF，不能等待异步 owner lane")
        XCTAssertTrue(admission.hasPendingWork,
                      "原子 data-plane 准入必须在 GPU callback 返回前完成")
        ownerScheduler.runAll()
        XCTAssertTrue(admission.hasPendingWork)
        XCTAssertTrue(harness.yadif.isSubmissionSchedulingPaused,
                      "bridge 保留 retry batch 时必须同步暂停 YADIF ready-job 调度")

        harness.yadif.nextTrySubmitResult = .retry
        harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
            id: 20,
            generation: generation,
            parser: interlacedParser(parity: .top, sourcePTS90k: 72_000)
        )))
        let submissionCountBeforeWakeup = harness.yadif.submissions.count
        harness.yadif.signalCapacityReleased()
        ownerScheduler.runAll()
        XCTAssertEqual(harness.yadif.submissions.count, submissionCountBeforeWakeup,
                       "bridge 持有原子双场时，YADIF 容量唤醒不得越过它排空 FIFO")

        XCTAssertTrue(harness.coordinator.retryPendingAtomicEncoding())
        XCTAssertFalse(admission.hasPendingWork)
        XCTAssertFalse(harness.yadif.isSubmissionSchedulingPaused,
                       "bridge 接受重试后必须恢复 YADIF ready-job 调度")
        XCTAssertEqual(harness.yadif.submissions.count, submissionCountBeforeWakeup + 1,
                       "bridge 接受重试后必须立即推进已保留的 YADIF FIFO")
        XCTAssertTrue(harness.host.failures.isEmpty)
    }

    func testInitialFormatLeavesRealHLSBridgeLiveForFirstYADIFBatch() throws {
        let encoder = CoordinatorHLSBridgeEncoder()
        let branch = HLSVideoTranscodeBranch(
            generation: MediaGeneration(rawValue: 1),
            inputFormat: CoordinatorHLSBridgeEncoder.inputFormat,
            maximumPendingFrameCount: 2,
            encoder: encoder,
            outputSink: { _ in }
        )
        let bridge = HLSVideoAtomicBackpressureBridge(branch: branch)
        let harness = makeHarness(atomicEncodingAdmission: bridge)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertEqual(generation, MediaGeneration(rawValue: 1))
        try startMetalAttempt(harness, generation: generation,
                              randomAccessUnitID: 1, firstFrameID: 10)
        let submitted = try XCTUnwrap(harness.yadif.submissions.first)
        let frame = VideoPresentationFrame(
            pixelBuffer: submitted.frame.frame.pixelBuffer,
            presentationTimeStamp: submitted.frame.presentationTimeStamp,
            duration: submitted.frame.fieldDuration,
            generation: generation,
            sequenceNumber: 100,
            sourceAccessUnitID: submitted.frame.frame.accessUnitID,
            formatMetadata: submitted.frame.frame.formatMetadata
        )
        harness.yadif.completeFirst(with: .produced(.init(first: frame)))
        XCTAssertTrue(encoder.waitForEncode())
        XCTAssertEqual(encoder.encodeCount, 1,
                       "首次 replaceFormat 不得预先取消真实 HLS bridge")
        XCTAssertTrue(harness.host.failures.isEmpty)
        harness.coordinator.stop(emergency: false)
    }

    func testAtomicEncodingAdmissionCancellationReleasesRetryAndDoesNotReopen() throws {
        let admission = CoordinatorAtomicAdmission(results: [.retry])
        let harness = makeHarness(atomicEncodingAdmission: admission)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        try startMetalAttempt(harness, generation: generation,
                              randomAccessUnitID: 1, firstFrameID: 10)
        let submitted = try XCTUnwrap(harness.yadif.submissions.first)
        let frame = VideoPresentationFrame(
            pixelBuffer: submitted.frame.frame.pixelBuffer,
            presentationTimeStamp: submitted.frame.presentationTimeStamp,
            duration: submitted.frame.fieldDuration,
            generation: generation,
            sequenceNumber: 100,
            sourceAccessUnitID: submitted.frame.frame.accessUnitID,
            formatMetadata: submitted.frame.frame.formatMetadata
        )
        harness.yadif.completeFirst(with: .produced(.init(first: frame)))
        let cancellationsBeforeStop = admission.cancelCount
        let opensBeforeStop = harness.host.operations.filter { $0 == "open" }.count
        harness.coordinator.stop(emergency: false)

        XCTAssertEqual(cancellationsBeforeStop, 0,
                       "首次格式安装没有旧 HLS owner，不能取消将接收首个 batch 的 bridge")
        XCTAssertEqual(admission.cancelCount, cancellationsBeforeStop + 1)
        XCTAssertFalse(harness.coordinator.retryPendingAtomicEncoding())
        XCTAssertEqual(harness.host.operations.filter { $0 == "open" }.count, opensBeforeStop,
                       "停止后的 retry 不得重新打开上游 admission")
    }

    func testAtomicEncodingAdmissionRejectionFailsWithoutLegacyDelivery() throws {
        let admission = CoordinatorAtomicAdmission(results: [.rejected])
        let harness = makeHarness(atomicEncodingAdmission: admission)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        try startMetalAttempt(harness, generation: generation,
                              randomAccessUnitID: 1, firstFrameID: 10)
        let submitted = try XCTUnwrap(harness.yadif.submissions.first)
        let frame = VideoPresentationFrame(
            pixelBuffer: submitted.frame.frame.pixelBuffer,
            presentationTimeStamp: submitted.frame.presentationTimeStamp,
            duration: submitted.frame.fieldDuration,
            generation: generation,
            sequenceNumber: 100,
            sourceAccessUnitID: submitted.frame.frame.accessUnitID,
            formatMetadata: submitted.frame.frame.formatMetadata
        )
        harness.yadif.completeFirst(with: .produced(.init(first: frame)))

        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)
        XCTAssertEqual(harness.host.failures.map(\.0), [.metalCommand("hls.atomicEncoding.submit")])
    }

    func testAtomicEncodingRejectsPictureStructureWithoutDisplayOrderEvidence() throws {
        let recorder = CoordinatorAtomicEncodingRecorder()
        let harness = makeHarness(atomicEncodingRecorder: recorder)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))

        for id in UInt64(10)...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: pictureOnlyParser(parity: .top, sourcePTS90k: id * 3_600)
            )))
        }

        XCTAssertTrue(harness.yadif.submissions.isEmpty)
        XCTAssertTrue(recorder.failures.contains {
            $0.reason == .assumed && (10...14).contains($0.sourceAccessUnitID)
        })
    }

    func testAtomicEncodingIgnoresOppositePictureIdentityWhenDisplayOrderIsReliable() throws {
        let recorder = CoordinatorAtomicEncodingRecorder()
        let harness = makeHarness(atomicEncodingRecorder: recorder)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))

        for id in UInt64(10)...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: VideoParserMetadata(
                    fieldOrder: .tt,
                    pictureStructure: .bottomField,
                    isInterlaced: true,
                    repeatFirstField: false,
                    topFieldFirst: true,
                    sourcePTS90k: id * 3_600
                )
            )))
        }

        XCTAssertFalse(harness.yadif.submissions.isEmpty)
        XCTAssertTrue(harness.yadif.submissions.allSatisfy {
            $0.order.parity == .top && $0.order.source == .parser
        })
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testAtomicEncodingRejectsPixelAndFormatDisplayOrderConflict() throws {
        let recorder = CoordinatorAtomicEncodingRecorder()
        let harness = makeHarness(atomicEncodingRecorder: recorder)
        let format = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailTemporalTopFirst
        )
        harness.coordinator.replaceFormat(format)
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))

        for id in UInt64(10)...14 {
            let frame = try decodedFrame(
                id: id,
                generation: generation,
                parser: unorderedInterlacedParser(sourcePTS90k: id * 3_600)
            )
            CVBufferSetAttachment(
                frame.pixelBuffer,
                kCVImageBufferFieldCountKey,
                number(2),
                .shouldPropagate
            )
            CVBufferSetAttachment(
                frame.pixelBuffer,
                kCVImageBufferFieldDetailKey,
                kCVImageBufferFieldDetailTemporalBottomFirst,
                .shouldPropagate
            )
            harness.coordinator.handle(decoder: harness.frameEvent(frame))
        }

        XCTAssertTrue(harness.yadif.submissions.isEmpty)
        XCTAssertTrue(recorder.failures.contains {
            $0.reason == .conflicting && (10...14).contains($0.sourceAccessUnitID)
        })
    }

    func testLegacyCoordinatorKeepsPixelDisplayOrderOverride() throws {
        let harness = makeHarness()
        let format = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailTemporalTopFirst
        )
        harness.coordinator.replaceFormat(format)
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))

        for id in UInt64(10)...14 {
            let frame = try decodedFrame(
                id: id,
                generation: generation,
                parser: unorderedInterlacedParser(sourcePTS90k: id * 3_600)
            )
            CVBufferSetAttachment(
                frame.pixelBuffer,
                kCVImageBufferFieldCountKey,
                number(2),
                .shouldPropagate
            )
            CVBufferSetAttachment(
                frame.pixelBuffer,
                kCVImageBufferFieldDetailKey,
                kCVImageBufferFieldDetailTemporalBottomFirst,
                .shouldPropagate
            )
            harness.coordinator.handle(decoder: harness.frameEvent(frame))
        }

        XCTAssertFalse(harness.yadif.submissions.isEmpty)
        XCTAssertTrue(harness.yadif.submissions.allSatisfy {
            $0.order.parity == .bottom && $0.order.source == .pixelBuffer
        })
    }

    func testAtomicEncodingRejectsAssumedFieldOrderBeforeYADIFSubmission() throws {
        let recorder = CoordinatorAtomicEncodingRecorder()
        let harness = makeHarness(atomicEncodingRecorder: recorder)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))

        for id in UInt64(10)...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: unorderedInterlacedParser(sourcePTS90k: id * 3_600)
            )))
        }

        XCTAssertTrue(harness.yadif.submissions.isEmpty)
        XCTAssertFalse(recorder.failures.isEmpty)
        XCTAssertTrue(recorder.failures.allSatisfy { $0.reason == .assumed })
        XCTAssertTrue(recorder.batches.isEmpty)
    }

    func testAtomicEncodingRejectsMissingCurrentFrameOrderInsteadOfUsingStickyOrder() throws {
        let recorder = CoordinatorAtomicEncodingRecorder()
        let harness = makeHarness(atomicEncodingRecorder: recorder)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        for id in UInt64(10)...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: interlacedParser(parity: .top, sourcePTS90k: id * 3_600)
            )))
        }
        XCTAssertFalse(harness.yadif.submissions.isEmpty)

        for id in UInt64(20)...24 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: unorderedInterlacedParser(sourcePTS90k: id * 3_600)
            )))
        }

        XCTAssertFalse(harness.yadif.submissions.contains {
            (20...24).contains($0.frame.frame.accessUnitID)
        })
        XCTAssertTrue(recorder.failures.contains {
            $0.reason == .missing && (20...24).contains($0.sourceAccessUnitID)
        })
    }

    func testAtomicEncodingRejectsConflictingCurrentFrameOrderBeforeYADIFSubmission() throws {
        let recorder = CoordinatorAtomicEncodingRecorder()
        let harness = makeHarness(atomicEncodingRecorder: recorder)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        for id in UInt64(10)...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: interlacedParser(parity: .top, sourcePTS90k: id * 3_600)
            )))
        }

        for id in UInt64(20)...24 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: conflictingInterlacedParser(sourcePTS90k: id * 3_600)
            )))
        }

        XCTAssertFalse(harness.yadif.submissions.contains {
            (20...24).contains($0.frame.frame.accessUnitID)
        })
        XCTAssertTrue(recorder.failures.contains {
            $0.reason == .conflicting && (20...24).contains($0.sourceAccessUnitID)
        })
    }

    func testFormatLevelFieldOrderFeedsYADIFWhenPixelAttachmentsAreAbsent() throws {
        let harness = makeHarness()
        let format = try VideoTestFactories.formatDescription(
            fieldCount: number(2),
            detail: kCVImageBufferFieldDetailTemporalBottomFirst
        )
        harness.coordinator.replaceFormat(format)
        let generation = harness.host.generation
        harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        ))
        for id in 10...14 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: UInt64(id),
                generation: generation,
                parser: unknownParser(sourcePTS90k: UInt64(id * 3_600))
            )))
        }

        XCTAssertEqual(harness.coordinator.route, .metalYADIF2x)
        XCTAssertFalse(harness.yadif.submissions.isEmpty)
        XCTAssertTrue(harness.yadif.submissions.allSatisfy {
            $0.order.parity == .bottom
                && $0.order.source == .formatDescription
        })
    }

    func testAtomicEncodingFloorRejectsWholePairAndNeverFallsBackToLegacyDelivery() throws {
        let recorder = CoordinatorAtomicEncodingRecorder()
        let harness = makeHarness(atomicEncodingRecorder: recorder)
        harness.coordinator.replaceFormat(try PlaybackFakeMedia.videoFormat())
        let generation = harness.host.generation
        XCTAssertTrue(harness.coordinator.handle(accessUnit: try PlaybackFakeMedia.accessUnit(
            id: 1,
            generation: generation,
            randomAccess: true
        )))
        harness.passthrough.setAutomaticallyCompletes(false)
        harness.coordinator.installProcessingAdmissionFloor(
            generation: generation,
            minimumAccessUnitID: 20,
            minimumOutputPTS: CMTime(value: 41, timescale: 50)
        )
        // 重排器保留末尾两帧；需要四个输入才能让 20、21 都进入处理器。
        for id in UInt64(20)...23 {
            harness.coordinator.handle(decoder: harness.frameEvent(try decodedFrame(
                id: id,
                generation: generation,
                parser: unknownParser(sourcePTS90k: id * 3_600)
            )))
        }
        let source = try decodedFrame(
            id: 20,
            generation: generation,
            parser: unknownParser(sourcePTS90k: 72_000)
        )
        let firstField = presentationFrame(
            from: source,
            sourceAccessUnitID: 20,
            presentationTimeStamp: CMTime(value: 40, timescale: 50)
        )
        let secondField = presentationFrame(
            from: source,
            sourceAccessUnitID: 20,
            presentationTimeStamp: CMTime(value: 42, timescale: 50)
        )

        harness.passthrough.completePending(
            accessUnitID: 20,
            with: .produced(VideoProcessingFrameBatch(
                first: firstField,
                remaining: [secondField]
            ))
        )

        XCTAssertTrue(recorder.batches.isEmpty)
        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)

        let nextSource = try decodedFrame(
            id: 21,
            generation: generation,
            parser: unknownParser(sourcePTS90k: 75_600)
        )
        let admittedFirst = presentationFrame(
            from: nextSource,
            sourceAccessUnitID: 21,
            presentationTimeStamp: CMTime(value: 42, timescale: 50)
        )
        let admittedSecond = presentationFrame(
            from: nextSource,
            sourceAccessUnitID: 21,
            presentationTimeStamp: CMTime(value: 43, timescale: 50)
        )
        harness.passthrough.completePending(
            accessUnitID: 21,
            with: .produced(VideoProcessingFrameBatch(
                first: admittedFirst,
                remaining: [admittedSecond]
            ))
        )

        XCTAssertEqual(recorder.batches.count, 1)
        XCTAssertEqual(recorder.batches[0].frames.map(\.sourceAccessUnitID), [21, 21])
        XCTAssertEqual(recorder.batches[0].outputs.map(\.origin), [.raw, .raw])
        XCTAssertTrue(harness.host.deliveredFrames.isEmpty)
    }
}
