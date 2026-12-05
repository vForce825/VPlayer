// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import UniformTypeIdentifiers
import VideoToolbox
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

final class SegmentBoundaryCoordinatorTests: SegmentedFMP4WriterTestCase {
    func testVideoBoundaryMatrixFlushesBeforeNextIDRAppend() throws {
        let oneTick = CMTime(value: 1, timescale: 90_000)
        let start = CMTime(value: 900_000, timescale: 90_000)
        let cases: [(CMTime, Bool, Bool)] = [
            (CMTimeSubtract(CMTimeAdd(start, CMTime(seconds: 1, preferredTimescale: 90_000)), oneTick), true, false),
            (CMTimeAdd(start, CMTime(seconds: 1, preferredTimescale: 90_000)), true, true),
            (CMTimeAdd(start, CMTime(seconds: 2, preferredTimescale: 90_000)), true, true),
        ]
        for (offset, entry) in cases.enumerated() {
            let boundary = try SegmentBoundaryCoordinator(
                mode: .audioVideo(epochStart: start, videoMode: .passthrough)
            )
            _ = try boundary.inspectVideoBoundary(at: start, isIDR: true)
            let action = try boundary.inspectVideoBoundary(at: entry.0, isIDR: entry.1)
            XCTAssertEqual(action.requiresFlushBeforeAppend, entry.2)
            XCTAssertEqual(action.logicalSequence, entry.2 ? 1 : 0)

            let factory = Task17FakeSystemWriterFactory()
            let fixture = try Task17Fixtures.realH264Sample(
                presentationTimeStamp: entry.0,
                duration: CMTime(value: 3_000, timescale: 90_000)
            )
            let writerBoundary = try SegmentBoundaryCoordinator(
                mode: .audioVideo(epochStart: start, videoMode: .passthrough)
            )
            let writer = try Task17Fixtures.makeWriter(
                seed: UInt64(200 + offset),
                kind: .video,
                sourceFormatHint: fixture.format,
                boundary: writerBoundary,
                factory: factory
            )
            let firstFixture = try Task17Fixtures.realH264Sample(
                presentationTimeStamp: start,
                duration: CMTime(value: 3_000, timescale: 90_000)
            )
            let firstOutput = Task17Fixtures.videoOutput(
                fixture: firstFixture,
                generation: UInt64(200 + offset),
                accessUnitID: 1,
                sequenceNumber: 1
            )
            try writer.start(at: start)
            try writer.appendVideo(
                firstOutput,
                ticket: try writerBoundary.issueVideoAppend(
                    for: firstOutput,
                    writerBinding: writer.binding
                )
            )
            let output = Task17Fixtures.videoOutput(
                fixture: fixture,
                generation: UInt64(200 + offset),
                accessUnitID: 2,
                sequenceNumber: 2
            )
            try writer.appendVideo(
                output,
                ticket: try writerBoundary.issueVideoAppend(
                    for: output,
                    writerBinding: writer.binding
                )
            )
            if entry.2 {
                XCTAssertEqual(Array(factory.lastWriter?.calls.suffix(2) ?? []), [.flush, .append])
            } else {
                XCTAssertEqual(factory.lastWriter?.calls.last, .append)
            }
            _ = writer.cancel()
        }

        let tooLate = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: start, videoMode: .passthrough)
        )
        _ = try tooLate.inspectVideoBoundary(at: start, isIDR: true)
        XCTAssertThrowsError(try tooLate.inspectVideoBoundary(
            at: CMTimeAdd(CMTimeAdd(start, CMTime(seconds: 2, preferredTimescale: 90_000)), oneTick),
            isIDR: true
        )) { error in
            XCTAssertEqual(error as? SegmentBoundaryFailure, .videoBoundaryExceeded)
        }

        let reencoded = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: start, videoMode: .reencodedClosedGOP)
        )
        _ = try reencoded.inspectVideoBoundary(at: start, isIDR: true)
        XCTAssertTrue(try reencoded.inspectVideoBoundary(
            at: CMTimeAdd(start, CMTime(seconds: 1, preferredTimescale: 90_000)),
            isIDR: true
        ).requiresFlushBeforeAppend)
        XCTAssertThrowsError(try reencoded.inspectVideoBoundary(
            at: CMTimeAdd(CMTimeAdd(start, CMTime(seconds: 1, preferredTimescale: 90_000)), oneTick),
            isIDR: true
        ))
    }

    func testAudioRenditionsFlushAtFirstWholeAUWithinOneUnit() throws {
        let start = CMTime(value: 480_000, timescale: 48_000)
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: start, videoMode: .passthrough)
        )
        _ = try boundary.inspectVideoBoundary(at: start, isIDR: true)
        _ = try boundary.inspectVideoBoundary(at: CMTime(value: 528_000, timescale: 48_000), isIDR: true)

        let cases: [(AudioRenditionIdentity, SegmentAudioAccessUnitKind, Int64)] = [
            (.init(rawValue: 1), .aac(sampleRate: 48_000), 1_024),
            (.init(rawValue: 2), .ac3(sampleRate: 48_000), 1_536),
            (.init(rawValue: 3), .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536), 1_536),
        ]
        for (rendition, kind, samples) in cases {
            try boundary.registerAudioRendition(
                rendition,
                accessUnit: kind,
                firstEffectiveStart: start
            )
            let exact = try boundary.inspectAudioBoundary(
                rendition: rendition,
                at: CMTime(value: 528_000, timescale: 48_000)
            )
            XCTAssertTrue(exact.requiresFlushBeforeAppend)
            XCTAssertEqual(exact.logicalSequence, 1)

            let another = try SegmentBoundaryCoordinator(
                mode: .audioVideo(epochStart: start, videoMode: .passthrough)
            )
            _ = try another.inspectVideoBoundary(at: start, isIDR: true)
            _ = try another.inspectVideoBoundary(at: CMTime(value: 528_000, timescale: 48_000), isIDR: true)
            try another.registerAudioRendition(rendition, accessUnit: kind, firstEffectiveStart: start)
            let lastTick = try another.inspectAudioBoundary(
                rendition: rendition,
                at: CMTime(value: 528_000 + samples - 1, timescale: 48_000)
            )
            XCTAssertTrue(lastTick.requiresFlushBeforeAppend)
            XCTAssertThrowsError(try {
                let invalid = try SegmentBoundaryCoordinator(
                    mode: .audioVideo(epochStart: start, videoMode: .passthrough)
                )
                _ = try invalid.inspectVideoBoundary(at: start, isIDR: true)
                _ = try invalid.inspectVideoBoundary(at: CMTime(value: 528_000, timescale: 48_000), isIDR: true)
                try invalid.registerAudioRendition(rendition, accessUnit: kind, firstEffectiveStart: start)
                _ = try invalid.inspectAudioBoundary(
                    rendition: rendition,
                    at: CMTime(value: 528_000 + samples, timescale: 48_000)
                )
            }()) { error in
                XCTAssertEqual(error as? SegmentBoundaryFailure, .audioBoundaryExceeded)
            }
        }

        XCTAssertThrowsError(try boundary.registerAudioRendition(
            .init(rawValue: 99),
            accessUnit: .eac3Aggregated(sampleRate: 48_000, sampleCount: 768),
            firstEffectiveStart: start
        )) { error in
            XCTAssertEqual(error as? SegmentBoundaryFailure, .incompleteEAC3AccessUnit)
        }
    }

    func testSystemVTCadenceRejectsForwardGapAndDurationDrift() throws {
        let duration = CMTime(value: 1, timescale: 25)
        let exactDuration = try ExactMediaTime(duration)
        let expectedNextPTS = try ExactMediaTime(duration)
        let gapPTS = try ExactMediaTime(CMTime(value: 3, timescale: 25))
        let changedDuration = try ExactMediaTime(CMTime(value: 2, timescale: 25))
        XCTAssertFalse(SegmentedFMP4VideoCadencePolicy.strict.accepts(
            previousDuration: exactDuration,
            expectedNextPTS: expectedNextPTS,
            duration: exactDuration,
            presentationTimeStamp: gapPTS
        ))
        XCTAssertFalse(SegmentedFMP4VideoCadencePolicy.strict.accepts(
            previousDuration: exactDuration,
            expectedNextPTS: expectedNextPTS,
            duration: changedDuration,
            presentationTimeStamp: expectedNextPTS
        ))
    }

    func testAudioVideoBoundaryRetainsColdStartSkewUntilAudioCatchesUp() throws {
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let rendition = AudioRenditionIdentity(rawValue: 243)
        try boundary.registerAudioRendition(
            rendition,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: .zero
        )

        for second in 0...8 {
            XCTAssertNoThrow(try boundary.inspectVideoBoundary(
                at: CMTime(value: Int64(second), timescale: 1),
                isIDR: true
            ))
        }
        for second in 0...8 {
            XCTAssertNoThrow(try boundary.inspectAudioBoundary(
                rendition: rendition,
                at: CMTime(value: Int64(second), timescale: 1)
            ), "视频先到达时，音频仍必须能消费尚未超过冷启动上限的共同边界")
        }
        XCTAssertLessThanOrEqual(boundary.inspectionUsage.commonBoundarySlotCount, 16)
    }

    func testPublicationContinuityUsesSameBoundedAudioAndVideoToleranceAtEveryLayer()
        throws {
        let end = try ExactMediaTime(CMTime(value: 17, timescale: 1))
        XCTAssertTrue(HLSSegmentContinuity.accepts(
            previousEnd: end,
            nextStart: try ExactMediaTime(CMTime(value: 12_763, timescale: 750)),
            mediaType: .audio,
            accessUnitDuration: try ExactMediaTime(CMTime(value: 8, timescale: 375)),
            hasPublicationEvidence: true
        ), "AAC 完整 AU 对齐产生的 17ms 偏移必须在 coverage 层保持合法")
        XCTAssertFalse(HLSSegmentContinuity.accepts(
            previousEnd: end,
            nextStart: try ExactMediaTime(CMTime(value: 137, timescale: 8)),
            mediaType: .audio,
            accessUnitDuration: try ExactMediaTime(CMTime(value: 8, timescale: 375)),
            hasPublicationEvidence: true
        ))
        XCTAssertTrue(HLSSegmentContinuity.accepts(
            previousEnd: end,
            nextStart: try ExactMediaTime(CMTime(value: 427, timescale: 25)),
            mediaType: .video,
            accessUnitDuration: nil,
            hasPublicationEvidence: true
        ))
        XCTAssertFalse(HLSSegmentContinuity.accepts(
            previousEnd: end,
            nextStart: try ExactMediaTime(CMTime(value: 428, timescale: 25)),
            mediaType: .video,
            accessUnitDuration: nil,
            hasPublicationEvidence: true
        ))
    }

    func testInterlacedOutputWatermarkUsesDecodedFramesRatherThanSubmittedAccessUnits() {
        XCTAssertNil(HLSInterlacedOutputWatermark.targetOutputCount(
            decodedFrameCount: 30,
            outputFramesPerDecodedFrame: 1
        ))
        XCTAssertEqual(
            HLSInterlacedOutputWatermark.targetOutputCount(
                decodedFrameCount: 31,
                outputFramesPerDecodedFrame: 1
            ),
            1
        )
        XCTAssertEqual(
            HLSInterlacedOutputWatermark.targetOutputCount(
                decodedFrameCount: 270,
                outputFramesPerDecodedFrame: 1
            ),
            240,
            "无解码输出的压缩 AU 不得永久抬高输出水位"
        )
        XCTAssertEqual(
            HLSInterlacedOutputWatermark.targetOutputCount(
                decodedFrameCount: 31,
                outputFramesPerDecodedFrame: 2
            ),
            2,
            "保留双场的调用方仍按每个解码帧两个输出计算"
        )
    }

    func testInterlacedOutputFrameRateDoublesSourceFrameCadence() throws {
        XCTAssertEqual(
            HLSInterlacedYADIFPolicy.outputFrameRate(
                for: try XCTUnwrap(MediaRational(num: 25, den: 1))
            ),
            MediaRational(num: 50, den: 1)
        )
        XCTAssertEqual(
            HLSInterlacedYADIFPolicy.outputFrameRate(
                for: try XCTUnwrap(MediaRational(num: 30_000, den: 1_001))
            ),
            MediaRational(num: 60_000, den: 1_001)
        )
        XCTAssertNil(HLSInterlacedYADIFPolicy.outputFrameRate(
            for: try XCTUnwrap(MediaRational(num: Int32.max, den: 1))
        ))
    }

    func testAudioOnlyGridAndTrimmedEpochStartUseExactOneSecondBoundaries() throws {
        let start = CMTime(value: 480_000, timescale: 48_000)
        let coordinator = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        let rendition = AudioRenditionIdentity(rawValue: 10)
        try coordinator.registerAudioRendition(
            rendition,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: start
        )
        XCTAssertFalse(try coordinator.inspectAudioBoundary(rendition: rendition, at: start).requiresFlushBeforeAppend)
        XCTAssertTrue(try coordinator.inspectAudioBoundary(
            rendition: rendition,
            at: CMTime(value: 528_511, timescale: 48_000)
        ).requiresFlushBeforeAppend)
        XCTAssertEqual(coordinator.inspectionCommonBoundaries, [
            ExactMediaTime(value: 10, timescale: 1),
            ExactMediaTime(value: 11, timescale: 1),
        ])

        let physicalPrimingStart = CMTime(value: 478_976, timescale: 48_000)
        let trimmed = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        XCTAssertNoThrow(try trimmed.registerAudioRendition(
            .init(rawValue: 11),
            accessUnit: .aac(sampleRate: 48_000),
            firstPhysicalStart: physicalPrimingStart,
            startTrimSamples: 1_024,
            firstEffectiveStart: start
        ))
        XCTAssertThrowsError(try trimmed.registerAudioRendition(
            .init(rawValue: 12),
            accessUnit: .aac(sampleRate: 48_000),
            firstPhysicalStart: physicalPrimingStart,
            startTrimSamples: 1_023,
            firstEffectiveStart: CMTime(value: 479_999, timescale: 48_000)
        )) { error in
            XCTAssertEqual(error as? SegmentBoundaryFailure, .firstEffectiveStartMismatch)
        }
    }

    func testTypedVideoTicketBindsWriterSampleAndSequenceAndIsOneShot() throws {
        let start = CMTime(value: 900_000, timescale: 90_000)
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: start, videoMode: .passthrough)
        )
        let firstFactory = Task17FakeSystemWriterFactory()
        let secondFactory = Task17FakeSystemWriterFactory()
        let fixture = try Task17Fixtures.realH264Sample(
            presentationTimeStamp: start,
            duration: CMTime(value: 3_000, timescale: 90_000)
        )
        let output = Task17Fixtures.videoOutput(
            fixture: fixture,
            generation: 31,
            accessUnitID: 41,
            sequenceNumber: 51
        )
        let first = try Task17Fixtures.makeWriter(
            seed: 2_100,
            kind: .video,
            sourceFormatHint: fixture.format,
            boundary: boundary,
            factory: firstFactory
        )
        let second = try Task17Fixtures.makeWriter(
            seed: 2_101,
            kind: .video,
            sourceFormatHint: fixture.format,
            boundary: boundary,
            factory: secondFactory
        )
        try first.start(at: start)
        try second.start(at: start)

        let ticket = try boundary.issueVideoAppend(
            for: output,
            writerBinding: first.binding
        )
        XCTAssertThrowsError(try second.appendVideo(output, ticket: ticket))
        XCTAssertEqual(secondFactory.lastWriter?.appendCount, 0)
        try first.appendVideo(output, ticket: ticket)
        XCTAssertEqual(firstFactory.lastWriter?.appendCount, 1)
        XCTAssertThrowsError(try first.appendVideo(output, ticket: ticket))
        XCTAssertEqual(firstFactory.lastWriter?.appendCount, 1)

        let mutated = Task17Fixtures.videoOutput(
            fixture: fixture,
            generation: 31,
            accessUnitID: 41,
            sequenceNumber: 52
        )
        let mutationTicket = try boundary.issueVideoAppend(
            for: output,
            writerBinding: first.binding
        )
        XCTAssertThrowsError(try first.appendVideo(mutated, ticket: mutationTicket))
        XCTAssertEqual(firstFactory.lastWriter?.appendCount, 1)
        XCTAssertThrowsError(try boundary.issueVideoAppend(
            for: Task17Fixtures.videoOutput(
                fixture: try Task17Fixtures.realH264Sample(
                    presentationTimeStamp: CMTimeAdd(start, CMTime(value: 181_000, timescale: 90_000)),
                    duration: CMTime(value: 3_000, timescale: 90_000)
                ),
                generation: 31,
                accessUnitID: 42,
                sequenceNumber: 53
            ),
            writerBinding: first.binding
        ))
        _ = first.cancel()
        _ = second.cancel()
    }

    func testReencodedClosedGOPAcceptsInteriorFramesAndRejectsEarlyOrLateIDR() throws {
        let start = CMTime(value: 900_000, timescale: 90_000)
        let coordinator = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: start, videoMode: .reencodedClosedGOP)
        )
        XCTAssertFalse(try coordinator.inspectVideoBoundary(at: start, isIDR: true).requiresFlushBeforeAppend)
        for frame in 1..<30 {
            XCTAssertFalse(try coordinator.inspectVideoBoundary(
                at: CMTime(value: 900_000 + Int64(frame * 3_000), timescale: 90_000),
                isIDR: false
            ).requiresFlushBeforeAppend)
        }
        XCTAssertTrue(try coordinator.inspectVideoBoundary(
            at: CMTime(value: 990_000, timescale: 90_000),
            isIDR: true
        ).requiresFlushBeforeAppend)

        for offset in [15_000, 90_001] {
            let invalid = try SegmentBoundaryCoordinator(
                mode: .audioVideo(epochStart: start, videoMode: .reencodedClosedGOP)
            )
            _ = try invalid.inspectVideoBoundary(at: start, isIDR: true)
            XCTAssertThrowsError(try invalid.inspectVideoBoundary(
                at: CMTime(value: 900_000 + Int64(offset), timescale: 90_000),
                isIDR: true
            ))
        }
    }

    func testAudioBoundaryUsesHalfOpenAUDurationAndSealedBytesShareFrozenBacking() throws {
        let boundaryStart = CMTime(value: 10, timescale: 1)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: boundaryStart))
        let rendition = AudioRenditionIdentity(rawValue: 2_900)
        try boundary.registerAudioRendition(
            rendition,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: boundaryStart
        )
        let finerLastHalfTick = CMTime(value: 1_058_047, timescale: 96_000)
        XCTAssertTrue(try boundary.inspectAudioBoundary(
            rendition: rendition,
            at: finerLastHalfTick
        ).requiresFlushBeforeAppend)

        let exactEnd = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: boundaryStart))
        try exactEnd.registerAudioRendition(
            rendition,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: boundaryStart
        )
        XCTAssertThrowsError(try exactEnd.inspectAudioBoundary(
            rendition: rendition,
            at: CMTime(value: 529_024, timescale: 48_000)
        )) { error in
            XCTAssertEqual(error as? SegmentBoundaryFailure, .audioBoundaryExceeded)
        }

        let sealed = try Task17Fixtures.sealedObject(
            binding: Task17Fixtures.binding(seed: 2_900),
            kind: .media,
            logicalSequence: 0,
            bytes: Data(repeating: 0xA5, count: 64)
        )
        XCTAssertEqual(sealed.bytes, sealed.backing.bytes)
        XCTAssertEqual(sealed.byteRange.offset, 0)
        XCTAssertEqual(sealed.byteRange.length, sealed.backing.bytes.count)
        XCTAssertEqual(sealed.bytes.withUnsafeBytes { $0.baseAddress }, sealed.backing.bytes.withUnsafeBytes { $0.baseAddress })
    }

    func testBoundarySessionRejectsForgedIssuerRenditionAndPostIssueMutationAndAbortsFailedAppend() throws {
        let official = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let videoFixture = try Task17Fixtures.realH264Sample()
        let videoOutput = Task17Fixtures.videoOutput(
            fixture: videoFixture,
            generation: 301,
            accessUnitID: 302,
            sequenceNumber: 303
        )
        let videoFactory = Task17FakeSystemWriterFactory()
        let videoWriter = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_100,
            kind: .video,
            boundary: official,
            sourceFormatHint: videoFixture.format,
            factory: videoFactory
        )
        try videoWriter.start(at: .zero)

        let forged = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        XCTAssertThrowsError(try videoWriter.appendVideo(
            videoOutput,
            ticket: try forged.issueVideoAppend(for: videoOutput, writerBinding: videoWriter.binding)
        ))
        XCTAssertEqual(videoFactory.lastWriter?.appendCount, 0)

        let syncMutationTicket = try official.issueVideoAppend(
            for: videoOutput,
            writerBinding: videoWriter.binding
        )
        try Task17Fixtures.setVideoNotSync(videoFixture.sample, true)
        XCTAssertThrowsError(try videoWriter.appendVideo(videoOutput, ticket: syncMutationTicket))
        XCTAssertEqual(videoFactory.lastWriter?.appendCount, 0)
        try Task17Fixtures.setVideoNotSync(videoFixture.sample, false)

        let originalPayload = Data([0, 0, 0, 2, 0x65, 0x80])
        let payloadMutationTicket = try official.issueVideoAppend(
            for: videoOutput,
            writerBinding: videoWriter.binding
        )
        try Task17Fixtures.replacePayload(
            videoFixture.sample,
            with: Data([0, 0, 0, 2, 0x65, 0x81])
        )
        XCTAssertThrowsError(try videoWriter.appendVideo(videoOutput, ticket: payloadMutationTicket))
        XCTAssertEqual(videoFactory.lastWriter?.appendCount, 0)
        try Task17Fixtures.replacePayload(videoFixture.sample, with: originalPayload)

        try videoWriter.appendVideo(
            videoOutput,
            ticket: try official.issueVideoAppend(for: videoOutput, writerBinding: videoWriter.binding)
        )
        XCTAssertEqual(videoFactory.lastWriter?.appendCount, 1)

        let audioEpoch = try Task17Fixtures.aacEpoch(bufferCount: 1, outputBase: .zero)
        let audioFactory = Task17FakeSystemWriterFactory()
        let audioWriter = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_101,
            kind: .aac,
            boundary: official,
            sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(audioEpoch.buffers[0])),
            factory: audioFactory
        )
        try official.registerAudioRendition(
            audioWriter.binding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: .zero
        )
        try audioWriter.start(at: .zero)
        XCTAssertThrowsError(try official.issueAACAppend(
            for: audioEpoch.buffers[0],
            rendition: .init(rawValue: 99_999),
            writerBinding: audioWriter.binding
        ))
        try audioWriter.appendAACEncodedEpoch(
            audioEpoch,
            coordinator: official
        )
        XCTAssertEqual(audioFactory.lastWriter?.appendCount, 1)

        let transactional = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let firstFixture = try Task17Fixtures.realH264Sample()
        let firstOutput = Task17Fixtures.videoOutput(
            fixture: firstFixture,
            generation: 311,
            accessUnitID: 312,
            sequenceNumber: 313
        )
        let failedFactory = Task17FakeSystemWriterFactory()
        let failedWriter = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_110,
            kind: .video,
            boundary: transactional,
            sourceFormatHint: firstFixture.format,
            factory: failedFactory
        )
        try failedWriter.start(at: .zero)
        try failedWriter.appendVideo(
            firstOutput,
            ticket: try transactional.issueVideoAppend(for: firstOutput, writerBinding: failedWriter.binding)
        )
        let boundaryFixture = try Task17Fixtures.realH264Sample(
            presentationTimeStamp: CMTime(value: 1, timescale: 1)
        )
        let boundaryOutput = Task17Fixtures.videoOutput(
            fixture: boundaryFixture,
            generation: 311,
            accessUnitID: 314,
            sequenceNumber: 315
        )
        failedFactory.lastWriter?.rejectNextAppend()
        XCTAssertThrowsError(try failedWriter.appendVideo(
            boundaryOutput,
            ticket: try transactional.issueVideoAppend(
                for: boundaryOutput,
                writerBinding: failedWriter.binding
            )
        ))

        let retryFactory = Task17FakeSystemWriterFactory()
        let retryWriter = try Task17Fixtures.makeAuthorizedWriter(
            seed: 3_111,
            kind: .video,
            boundary: transactional,
            sourceFormatHint: boundaryFixture.format,
            factory: retryFactory
        )
        try retryWriter.start(at: .zero)
        let retryTicket = try transactional.issueVideoAppend(
            for: boundaryOutput,
            writerBinding: retryWriter.binding
        )
        XCTAssertEqual(retryTicket.logicalSequence, 1)
        XCTAssertTrue(retryTicket.requiresFlushBeforeAppend)
        try retryWriter.appendVideo(boundaryOutput, ticket: retryTicket)
        XCTAssertEqual(retryFactory.lastWriter?.appendCount, 1)
        _ = retryWriter.cancel()
        _ = videoWriter.cancel()
        _ = audioWriter.cancel()
    }

    func testInspectionUsesIsolatedStateAndCannotAdvanceFormalVideoOrAudioSession() throws {
        let inspectedVideo = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let untouchedVideo = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        _ = try inspectedVideo.inspectVideoBoundary(at: .zero, isIDR: true)
        _ = try inspectedVideo.inspectVideoBoundary(at: CMTime(value: 1, timescale: 1), isIDR: true)
        _ = try inspectedVideo.inspectVideoBoundary(at: .zero, isIDR: true)
        let videoFixture = try Task17Fixtures.realH264Sample()
        let videoOutput = Task17Fixtures.videoOutput(
            fixture: videoFixture,
            generation: 3_801,
            accessUnitID: 3_802,
            sequenceNumber: 3_803
        )
        let binding = Task17Fixtures.binding(seed: 3_800)
        let inspectedVideoTicket = try inspectedVideo.issueVideoAppend(
            for: videoOutput,
            writerBinding: binding
        )
        let untouchedVideoTicket = try untouchedVideo.issueVideoAppend(
            for: videoOutput,
            writerBinding: binding
        )
        XCTAssertEqual(inspectedVideoTicket.logicalSequence, untouchedVideoTicket.logicalSequence)
        XCTAssertEqual(
            inspectedVideoTicket.requiresFlushBeforeAppend,
            untouchedVideoTicket.requiresFlushBeforeAppend
        )
        inspectedVideoTicket.abort(binding: binding, session: inspectedVideo.session)
        untouchedVideoTicket.abort(binding: binding, session: untouchedVideo.session)

        let start = CMTime(value: 10, timescale: 1)
        let inspectedAudio = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        let untouchedAudio = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        let rendition = binding.renditionIdentity
        for coordinator in [inspectedAudio, untouchedAudio] {
            try coordinator.registerAudioRendition(
                rendition,
                accessUnit: .aac(sampleRate: 48_000),
                firstEffectiveStart: start
            )
        }
        _ = try inspectedAudio.inspectAudioBoundary(rendition: rendition, at: start)
        _ = try inspectedAudio.inspectAudioBoundary(
            rendition: rendition,
            at: CMTime(value: 11, timescale: 1)
        )
        _ = try inspectedAudio.inspectAudioBoundary(rendition: rendition, at: start)
        let audioBuffer = try Task17Fixtures.aacBuffer(pts: start)
        let inspectedAudioTicket = try inspectedAudio.issueAACAppend(
            for: audioBuffer,
            rendition: rendition,
            writerBinding: binding
        )
        let untouchedAudioTicket = try untouchedAudio.issueAACAppend(
            for: audioBuffer,
            rendition: rendition,
            writerBinding: binding
        )
        XCTAssertEqual(inspectedAudioTicket.logicalSequence, untouchedAudioTicket.logicalSequence)
        XCTAssertEqual(
            inspectedAudioTicket.requiresFlushBeforeAppend,
            untouchedAudioTicket.requiresFlushBeforeAppend
        )
        inspectedAudioTicket.abort(binding: binding, session: inspectedAudio.session)
        untouchedAudioTicket.abort(binding: binding, session: untouchedAudio.session)
    }

    func testPreparedVideoTicketCannotCommitWithoutSuccessfulSystemAppend() throws {
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let factory = Task17FakeSystemWriterFactory()
        let firstFixture = try Task17Fixtures.realH264Sample()
        let writer = try Task17Fixtures.makeWriter(
            seed: 4_400, kind: .video, sourceFormatHint: firstFixture.format,
            boundary: boundary, factory: factory
        )
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        let first = Task17Fixtures.videoOutput(
            fixture: firstFixture, generation: 4_400, accessUnitID: 1, sequenceNumber: 1
        )
        try writer.appendVideo(first, ticket: try boundary.issueVideoAppend(
            for: first, writerBinding: writer.binding
        ))
        let next = Task17Fixtures.videoOutput(
            fixture: try Task17Fixtures.realH264Sample(presentationTimeStamp: CMTime(value: 1, timescale: 1)),
            generation: 4_400, accessUnitID: 2, sequenceNumber: 2
        )
        let ticket = try boundary.issueVideoAppend(for: next, writerBinding: writer.binding)
        XCTAssertTrue(ticket.prepare(
            binding: writer.binding, trackKind: .video,
            sampleIdentity: try SegmentBoundaryCoordinator.videoIdentity(next), session: boundary.session
        ))
        XCTAssertFalse(ticket.commit(), "合法 ticket 与 prepare 不能冒充系统 append 成功")
        XCTAssertFalse(ticket.commit(), "重复绕过不能取得正式提交权")
        XCTAssertEqual(factory.lastWriter?.appendCount, 1)
        XCTAssertEqual(boundary.usage.lastLogicalSequence, 0)
        XCTAssertEqual(boundary.commonBoundaries, [ExactMediaTime(value: 0, timescale: 1)])
        ticket.abort(binding: writer.binding, session: boundary.session)

        let retry = try boundary.issueVideoAppend(for: next, writerBinding: writer.binding)
        XCTAssertEqual(retry.logicalSequence, 1)
        XCTAssertTrue(retry.requiresFlushBeforeAppend)
        try writer.appendVideo(next, ticket: retry)
        XCTAssertFalse(retry.commit())
        XCTAssertThrowsError(try writer.appendVideo(next, ticket: retry))
        XCTAssertEqual(factory.lastWriter?.appendCount, 2)
        XCTAssertEqual(boundary.usage.lastLogicalSequence, 1)
        XCTAssertEqual(boundary.commonBoundaries, [
            ExactMediaTime(value: 0, timescale: 1), ExactMediaTime(value: 1, timescale: 1),
        ])
    }

    func testPreparedAudioTicketCannotAdvanceAudioStateBeforeWriterAppend() throws {
        let start = CMTime(value: 10, timescale: 1)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: start))
        let epoch = try Task17Fixtures.aacEpoch(bufferCount: 49, outputBase: start)
        let factory = Task17FakeSystemWriterFactory(defersMediaCallback: true)
        let writer = try Task17Fixtures.makeWriter(
            seed: 4_410, kind: .aac, sourceFormatHint: try XCTUnwrap(CMSampleBufferGetFormatDescription(epoch.buffers[0])),
            boundary: boundary, factory: factory
        )
        defer { _ = writer.cancel() }
        try boundary.registerAudioRendition(
            writer.binding.renditionIdentity, accessUnit: .aac(sampleRate: 48_000), firstEffectiveStart: start
        )
        let last = epoch.buffers[47]
        let ticket = try boundary.issueAACAppend(
            for: last, rendition: writer.binding.renditionIdentity, writerBinding: writer.binding
        )
        XCTAssertTrue(ticket.prepare(
            binding: writer.binding, trackKind: .aac,
            sampleIdentity: try SegmentBoundaryCoordinator.aacIdentity(last), session: boundary.session
        ))
        XCTAssertFalse(ticket.commit())
        XCTAssertEqual(boundary.usage.lastLogicalSequence, 0)
        XCTAssertEqual(boundary.commonBoundaries, [ExactMediaTime(value: 10, timescale: 1)])
        ticket.abort(binding: writer.binding, session: boundary.session)
        let retry = try boundary.issueAACAppend(
            for: last, rendition: writer.binding.renditionIdentity, writerBinding: writer.binding
        )
        XCTAssertEqual(retry.logicalSequence, 1)
        XCTAssertTrue(retry.requiresFlushBeforeAppend)
        retry.abort(binding: writer.binding, session: boundary.session)
        try writer.start(at: start)
        try writer.appendAACEncodedEpoch(epoch, coordinator: boundary)
        XCTAssertEqual(factory.lastWriter?.appendCount, 49)
        XCTAssertEqual(boundary.usage.lastLogicalSequence, 1)
        XCTAssertEqual(boundary.commonBoundaries, [
            ExactMediaTime(value: 10, timescale: 1), ExactMediaTime(value: 11, timescale: 1),
        ])
    }

    func testFormalBoundaryAccessorsFollowWriterCommitsAndIgnoreInspection() throws {
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
        )
        let first = try Task17Fixtures.realH264Sample()
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeWriter(
            seed: 4_430, kind: .video, sourceFormatHint: first.format, boundary: boundary, factory: factory
        )
        defer { _ = writer.cancel() }
        try writer.start(at: .zero)
        for second in 0...2 {
            let output = Task17Fixtures.videoOutput(
                fixture: try Task17Fixtures.realH264Sample(presentationTimeStamp: CMTime(value: Int64(second), timescale: 1)),
                generation: 4_430, accessUnitID: UInt64(second + 1), sequenceNumber: UInt64(second + 1)
            )
            try writer.appendVideo(output, ticket: try boundary.issueVideoAppend(for: output, writerBinding: writer.binding))
            XCTAssertEqual(boundary.usage.lastLogicalSequence, UInt64(second))
            XCTAssertEqual(boundary.usage.commonBoundarySlotCount, second + 1)
        }
        let expected = [ExactMediaTime(value: 0, timescale: 1), ExactMediaTime(value: 1, timescale: 1), ExactMediaTime(value: 2, timescale: 1)]
        XCTAssertEqual(boundary.commonBoundaries, expected)
        XCTAssertEqual(boundary.inspectionUsage.lastLogicalSequence, 0)
        XCTAssertEqual(boundary.inspectionCommonBoundaries, [ExactMediaTime(value: 0, timescale: 1)])
        for second in 0...3 {
            _ = try boundary.inspectVideoBoundary(at: CMTime(value: Int64(second), timescale: 1), isIDR: true)
            XCTAssertEqual(boundary.inspectionUsage.lastLogicalSequence, UInt64(second))
            XCTAssertEqual(boundary.inspectionUsage.commonBoundarySlotCount, second + 1)
            XCTAssertEqual(boundary.inspectionCommonBoundaries.last, ExactMediaTime(value: Int64(second), timescale: 1))
            XCTAssertEqual(boundary.usage.lastLogicalSequence, 2)
            XCTAssertEqual(boundary.usage.commonBoundarySlotCount, 3)
            XCTAssertEqual(boundary.commonBoundaries, expected)
        }
        XCTAssertEqual(factory.lastWriter?.appendCount, 3)
    }
}
