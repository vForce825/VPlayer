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

func waitUntilWriterCondition(
    isolation: isolated (any Actor)? = #isolation,
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(5),
    _ condition: () -> Bool
) async throws -> Bool {
    if condition() { return true }
    let deadline = ContinuousClock.now + timeout
    for _ in 0..<8 {
        await Task.yield()
        if condition() { return true }
    }
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: pollInterval)
    }
    return condition()
}

class SegmentedFMP4WriterTestCase: XCTestCase {

    final func nativeDigestBlock(_ chunks: [Data]) throws -> CMBlockBuffer {
        var created: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateEmpty(allocator: kCFAllocatorDefault,
            capacity: UInt32(chunks.count), flags: 0, blockBufferOut: &created), noErr)
        let block = try XCTUnwrap(created)
        var offset = 0
        for chunk in chunks {
            XCTAssertEqual(CMBlockBufferAppendMemoryBlock(block, memoryBlock: nil,
                length: chunk.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: chunk.count, flags: 0), noErr)
            XCTAssertEqual(chunk.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                    offsetIntoDestination: offset, dataLength: $0.count)
            }, noErr)
            offset += chunk.count
        }
        return block
    }

    final func makeAsyncVideoFixture(seed: UInt64) throws -> (
        writer: SegmentedFMP4Writer, boundary: SegmentBoundaryCoordinator,
        output: HLSVideoEncodedOutput, factory: Task17FakeSystemWriterFactory
    ) {
        let sample = try Task17Fixtures.realH264Sample()
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough))
        let factory = Task17FakeSystemWriterFactory()
        let writer = try Task17Fixtures.makeAuthorizedWriter(seed: seed, kind: .video,
            boundary: boundary, sourceFormatHint: sample.format, factory: factory)
        let output = Task17Fixtures.videoOutput(fixture: sample,
            generation: seed, accessUnitID: seed + 1, sequenceNumber: seed + 2)
        try writer.start(at: .zero)
        return (writer, boundary, output, factory)
    }

    final func exerciseProductionAACBranchRollover(
        forceRollover: Bool,
        probe: HLSWriterAcceptanceProbe,
        factory: Task17ObservedNativeSystemWriterFactory
    ) async throws -> TestWeakReference<AudioRenditionBranch> {
        let calibration = try await AACPrimingCalibrator().calibrate(plan:
            AACCalibrationPlan.build([try AACRenditionRequest(
                layout: RenditionAudioLayout(labels: [.l, .r]),
                capabilityVersion: "writer-six-second-pump-\(forceRollover)")]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let format = try encoder.incrementalFormatDescription()
        let start = CMTime(value: 10, timescale: 1)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: start,
            videoMode: .passthrough, minimumPassthroughInterval: CMTime(value: 6, timescale: 1),
            maximumPassthroughInterval: CMTime(value: 6, timescale: 1)))
        // The video inspection adapter supplies real coordinator boundary
        // transactions only. AAC encoding, native writing, callback evidence
        // and publication-drain receipts below all use production owners.
        let videoFactory = Task17FakeSystemWriterFactory()
        let video = try Task17Fixtures.makeWriter(seed: 80_450, kind: .video,
            sourceFormatHint: Task17Fixtures.realH264Sample().format, boundary: boundary,
            factory: videoFactory, ownershipLimits: nil, releaseTransfersImmediately: true)
        defer { _ = video.cancel() }
        try video.start(at: start)
        videoFactory.lastWriter?.setRetainsInputs(false)
        let binding = Task17Fixtures.binding(seed: 80_451)
        try boundary.registerAudioRendition(binding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000), firstEffectiveStart: start)
        let limits: SegmentedFMP4WriterOwnershipLimits? = forceRollover
            ? .init(rolloverThreshold: 1, hardCapacity: 640) : nil
        let first = try Task17Fixtures.makeWriter(seed: 80_451, kind: .aac,
            writerBinding: binding, sourceFormatHint: format, boundary: boundary,
            factory: factory, ownershipLimits: limits, releaseTransfersImmediately: true,
            acceptanceProbe: probe)
        try first.start(at: start)
        let holder = Task17BoundaryHolder(boundary)
        let counter = Task17LockedUInt64(80_500)
        let branch = AudioRenditionBranch(encoder: encoder, writer: first, coordinator: boundary,
            writerWindowFactory: { continuation in
                let membership = continuation.mediaMembershipSnapshot
                print("HLS_AAC_ROLLOVER_RETIREMENT stage=continuation forceRollover=\(forceRollover) "
                    + "membershipCount=\(membership.count) membershipPending=\(membership.pendingCount)")
                XCTAssertEqual(membership.count, 1,
                    "forceRollover=\(forceRollover): each six-second physical window contains only its own media leaf")
                XCTAssertEqual(membership.pendingCount, 0,
                    "forceRollover=\(forceRollover): continuation media membership must be drained")
                let nextBinding = Task17Fixtures.rolloverBinding(from: binding,
                    writerIdentity: .init(rawValue: counter.take()))
                let next = try Task17Fixtures.makeWriter(seed: 80_451, kind: .aac,
                    writerBinding: nextBinding, sourceFormatHint: format, boundary: holder.value,
                    factory: factory, ownershipLimits: limits, continuation: continuation,
                    releaseTransfersImmediately: true, acceptanceProbe: probe)
                return next
            })
        // Supply genuine boundary transactions before audio reaches each of
        // the two six-second cuts. The 16384-frame pumps straddle both cuts.
        for frame in 0..<3 {
            let fixture = try Task17Fixtures.realH264Sample(
                presentationTimeStamp: CMTime(value: 10 + Int64(frame * 6), timescale: 1),
                duration: CMTime(value: 6, timescale: 1))
            let output = Task17Fixtures.videoOutput(fixture: fixture, generation: 1,
                accessUnitID: UInt64(frame + 1), sequenceNumber: UInt64(frame + 1))
            try video.appendVideo(output,
                ticket: boundary.issueVideoAppend(for: output, writerBinding: video.binding))
        }
        for chunk in 0..<40 {
            var result = try await branch.pumpAwaitingWriter(.pcm((0..<(16_384 * 2)).map {
                sin(Float(chunk * 32_768 + $0) * 0.003125) * 0.25
            }))
            if result.waitingForWriter {
                XCTAssertTrue(branch.isWriterWindowRolloverPending)
                let pending = branch.pendingEmissionIdentity
                let resumed = try await branch.retryPendingAcrossWriterWindowAwaitingWriter()
                result = try XCTUnwrap(resumed)
                XCTAssertFalse(result.waitingForWriter)
                XCTAssertNotNil(pending)
            }
            XCTAssertNil(branch.pendingMemoryUsage)
            XCTAssertFalse(result.waitingForEncoderBudget)
        }
        let admission = try XCTUnwrap(branch.writerAdmissionSnapshot)
        XCTAssertEqual(admission.maximumBoundarySeconds, 6)
        XCTAssertLessThanOrEqual(admission.nextBoundaryPacketBytes, admission.reservedPacketBytes)
        XCTAssertEqual(branch.physicalWriterWindowCount, forceRollover ? 3 : 1)
        XCTAssertEqual(probe.snapshot.nativeWriterCount, forceRollover ? 3 : 1,
            "count actual AVAssetWriter allocations, including every successor")
        XCTAssertTrue(probe.snapshot.isComplete)
        XCTAssertGreaterThanOrEqual(branch.lastCommittedEmissionIdentity?.ordinal ?? 0, 600)
        func retirementSnapshot(_ stage: String, usage: SegmentedFMP4WriterUsage,
                                native: HLSWriterAcceptanceSnapshot) -> String {
            // Scalar snapshots only; do not keep sample/branch history or
            // equate native cancellation with the last backing-release edge.
            return "HLS_AAC_ROLLOVER_RETIREMENT stage=\(stage) forceRollover=\(forceRollover) "
                + "windows=\(branch.physicalWriterWindowCount) "
                + "branchLive=\(usage.liveInputCount) branchBytes=\(usage.liveInputBytes) "
                + "branchAccepted=\(usage.inputAllocationCount) branchReleased=\(usage.inputReleaseCount) "
                + "branchEvidence=\(usage.segmentEvidenceCount) branchCallbacks=\(usage.pendingCallbackCount) "
                + "probeLive=\(native.liveInputCount) probeBytes=\(native.liveInputBytes) "
                + "probeAccepted=\(native.acceptedInputCount) probeReleased=\(native.releasedInputCount) "
                + "pendingEmission=\(branch.pendingEmissionIdentity?.ordinal.description ?? "none") "
                + "pendingBytes=\(branch.pendingMemoryUsage?.actualFrozenAndMaterializedBytes ?? 0)"
        }
        let beforeCancellation = retirementSnapshot("before-cancel",
            usage: branch.writerUsage, native: probe.snapshot)
        await branch.cancelAndAwait()
        let afterCancellationUsage = branch.writerUsage
        let afterCancellationProbe = probe.snapshot
        let afterCancellation = retirementSnapshot("after-cancel", usage: afterCancellationUsage,
            native: afterCancellationProbe)
        // Joined cancellation retires transactions, not every native block alias.
        // These owners still retain the writer/receiver graph at this observation.
        XCTAssertEqual(afterCancellationUsage.segmentEvidenceCount, 0, afterCancellation)
        XCTAssertEqual(afterCancellationUsage.pendingCallbackCount, 0, afterCancellation)
        XCTAssertNil(branch.pendingEmissionIdentity, afterCancellation)
        XCTAssertNil(branch.pendingMemoryUsage, afterCancellation)
        XCTAssertEqual(afterCancellationProbe.acceptedInputCount,
            afterCancellationProbe.releasedInputCount + UInt64(afterCancellationProbe.liveInputCount),
            "Every remaining native alias must stay charged; \(afterCancellation)")
        // Capture and assert the immediate snapshots before diagnostic I/O.
        print(beforeCancellation)
        print(afterCancellation)
        return TestWeakReference(branch)
    }

    @MainActor
    final func verifyPausedPrefixFinalization(nanosecondCursor: Bool) async throws {
        try await task22VerifyPrefixFinalizesWhilePaused(nanosecondCursor: nanosecondCursor) { lifecycle in
            let harness = try await Task22LongRenditionHarness.make(outputLifecycleEpoch: lifecycle)
            var reservedServer: LoopbackHTTPServer?
            var reservedSource: LoopbackAVPlayerPreparationEvidenceSource?
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: configuration)
            @MainActor func retire() async throws {
                session.invalidateAndCancel()
                reservedSource?.retirePreparation()
                await harness.branch.cancelAndAwait()
                guard let server = reservedServer else { return }
                let ticket = server.closeAdmission()
                _ = try await waitUntilWriterCondition(timeout: .seconds(2)) {
                    server.usage.connections == 0 && server.usage.activeResponses == 0
                        && FrozenPreparationOwner.activeHistoryServer !== server
                }
                guard server.usage.connections == 0, server.usage.activeResponses == 0,
                      FrozenPreparationOwner.activeHistoryServer !== server else {
                    throw AVPlayerItemCoordinatorFailure.operationInFlight
                }
                try server.drain(cleanupTicket: ticket)
                try server.retire(cleanupTicket: ticket)
            }
            do {
            let server = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
                itemGeneration: 19, now: { 0 }, logger: { _ in }, responseFailure: { _, _ in },
                prepare: { @Sendable token in try await harness.startPublication(loopbackSession: token) })
            reservedServer = server
            let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
            reservedSource = source
            let itemURL = try XCTUnwrap(URL(string: try harness.declaration.playlistURI(participantID: 2),
                relativeTo: server.baseURL)?.absoluteURL)
            func serve(_ snapshot: HLSPublishedSnapshot) async throws {
                let media = try XCTUnwrap(snapshot.media[2])
                let keys = media.initializationResources + media.resources
                for url in [itemURL] + (try keys.map {
                    try XCTUnwrap(URL(string: server.path(for: $0), relativeTo: server.baseURL)?.absoluteURL)
                }) {
                    let (body, response) = try await session.data(from: url)
                    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                    XCTAssertFalse(body.isEmpty)
                }
                _ = try await waitUntilWriterCondition(timeout: .seconds(2)) {
                    keys.allSatisfy { server.completedEvidence(for: $0)?.isComplete == true }
                }
                guard keys.allSatisfy({ server.completedEvidence(for: $0)?.isComplete == true }) else {
                    throw AVPlayerItemCoordinatorFailure.insufficientCoverage
                }
            }
            let original = try XCTUnwrap(harness.publisher.visible)
            let originalMedia = try XCTUnwrap(original.media[2])
            let originalTerminal = try XCTUnwrap(original.aacTerminalBindings[2])
            XCTAssertFalse(originalMedia.isFinal)
            XCTAssertNil(harness.renditionBinding.finalWriterReceipt)
            XCTAssertNil(harness.renditionBinding.endpointAuthority)
            try await serve(original)
            let bundle = try LoopbackAVPlayerPreparationBundle(evidenceSource: source,
                item: harness.itemIdentity, publicationSequence: original.publicationSequence)
            return Task22PausedPrefixResumeFixture(request: bundle.request, source: source,
                prefixHorizon: try XCTUnwrap(originalMedia.effectivePlaybackHorizon), finish: { prefix in
                    XCTAssertEqual(prefix.publicationSequence, original.publicationSequence)
                    XCTAssertNil(harness.store.currentFinalPublication(matching: prefix.mapping.binding))
                    let encoderFinal = try await harness.finishStream(totalPCMInputs: 350)
                    let writerFinal = try await harness.branch.finishRendition()
                    XCTAssertEqual(writerFinal.inputCount, encoderFinal.emissionCount)
                    XCTAssertEqual(writerFinal.inputDigest, encoderFinal.cumulativeDigest)
                    try harness.finishPublication()
                    let published = try XCTUnwrap(harness.publisher.visible)
                    XCTAssertTrue(try XCTUnwrap(published.media[2]).isFinal)
                    XCTAssertNil(harness.store.currentFinalPublication(matching: writerFinal.binding),
                        "Committed final metadata cannot replace the unsent terminal HTTP body")
                    try await serve(published)
                    _ = try await waitUntilWriterCondition(timeout: .seconds(2)) {
                        harness.renditionBinding.endpointAuthority != nil
                    }
                    let authority = try XCTUnwrap(harness.renditionBinding.endpointAuthority)
                    let final = try XCTUnwrap(harness.store.currentFinalPublication(matching: writerFinal.binding))
                    XCTAssertEqual(final.effectivePlaybackHorizon, writerFinal.lastEffectiveEnd)
                    XCTAssertEqual(try AVPlayerAACEndpointValidator.preflight(authority: authority,
                        currentFinalPublication: final, store: harness.store, originalPrefix: prefix,
                        originalTerminalBinding: originalTerminal), authority.receipt)
                    return final
                }, retire: { try await retire() })
            } catch {
                let first = error
                do { try await retire() } catch { XCTFail("Prefix setup cleanup failed: \(error)") }
                throw first
            }
        }
    }

    final func exerciseCompressedSuccessorPTSRejection(
        kind: SegmentedFMP4TrackKind,
        seed: UInt64,
        invalidDelta: Int64
    ) async throws {
        let owner = Task17Fixtures.compressedOwner(seed: seed)
        let admission: AudioBranchAdmissionIdentity = kind == .ac3
            ? .directCompressed(owner, branchGeneration: seed + 10,
                                admissionFenceRevision: seed + 11)
            : .eac3Aggregation(owner, branchGeneration: seed + 10,
                               admissionFenceRevision: seed + 11)
        let ac3 = kind == .ac3
            ? try Task17AC3Harness(seed: seed, admission: admission) : nil
        let eac3 = kind == .eac3
            ? try Task17EAC3Harness(seed: seed, admission: admission) : nil
        func unit(at value: Int64) throws -> CompressedAudioAccessUnit {
            let time = CMTime(value: value, timescale: 48_000)
            return try ac3?.makeAccessUnit(presentationTimeStamp: time)
                ?? eac3!.makeSixMemberAccessUnit(presentationBase: time)
        }
        let firstUnit = try unit(at: 0)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
        let binding = Task17Fixtures.binding(seed: seed)
        try boundary.registerAudioRendition(
            binding.renditionIdentity,
            accessUnit: kind == .ac3 ? .ac3(sampleRate: 48_000)
                : .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536),
            firstEffectiveStart: .zero)
        let first = try Task17Fixtures.makeWriter(
            seed: seed, kind: kind, writerBinding: binding,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: firstUnit),
            boundary: boundary,
            compressedFormatConfiguration: firstUnit.formatConfiguration,
            ownershipLimits: .init(rolloverThreshold: 32, hardCapacity: 64),
            releaseTransfersImmediately: true)
        try first.start(at: .zero)
        for index in 0..<32 {
            let value = Int64(index * 1_536)
            let accessUnit = index == 0 ? firstUnit : try unit(at: value)
            try await first.appendCompressedAwaitingReadiness(
                accessUnit.writerSubmission,
                coordinator: ac3?.coordinator ?? eac3!.coordinator,
                ticket: try boundary.issueCompressedAudioAppend(
                    for: accessUnit, writerBinding: first.binding))
        }
        let rolloverUnit = try unit(at: 32 * 1_536)
        await assertWriterThrowsError(try await first.appendCompressedAwaitingReadiness(
            rolloverUnit.writerSubmission,
            coordinator: ac3?.coordinator ?? eac3!.coordinator,
            ticket: try boundary.issueCompressedAudioAppend(
                for: rolloverUnit, writerBinding: first.binding))) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        let continuation = try await first.finishWriterWindow()
        let nextBinding = Task17Fixtures.rolloverBinding(
            from: binding, writerIdentity: .init(rawValue: seed + 50_000))
        let nextFactory = Task17FakeSystemWriterFactory()
        let next = try Task17Fixtures.makeWriter(
            seed: seed + 1, kind: kind, writerBinding: nextBinding,
            sourceFormatHint: try Task17Fixtures.compressedAudioFormat(for: firstUnit),
            boundary: boundary,
            compressedFormatConfiguration: firstUnit.formatConfiguration,
            factory: nextFactory,
            ownershipLimits: .init(rolloverThreshold: 32, hardCapacity: 64),
            writerWindowContinuation: continuation,
            releaseTransfersImmediately: true)
        let invalidHarnessAC3 = kind == .ac3
            ? try Task17AC3Harness(seed: seed + 1_000, admission: admission) : nil
        let invalidHarnessEAC3 = kind == .eac3
            ? try Task17EAC3Harness(seed: seed + 1_000, admission: admission) : nil
        let invalidStart = 32 * Int64(1_536) + invalidDelta
        let invalid = try invalidHarnessAC3?.makeAccessUnit(
            presentationTimeStamp: CMTime(value: invalidStart, timescale: 48_000))
            ?? invalidHarnessEAC3!.makeSixMemberAccessUnit(
                presentationBase: CMTime(value: invalidStart, timescale: 48_000))
        try next.start(at: .zero)
        let beforeUsage = boundary.usage
        let beforeClaims = (invalidHarnessAC3?.coordinator
            ?? invalidHarnessEAC3!.coordinator).claimedCompressedWriterSubmissionCount
        let ticket = try boundary.issueCompressedAudioAppend(
            for: invalid, writerBinding: next.binding)
        await assertWriterThrowsError(try await next.appendCompressedAwaitingReadiness(
            invalid.writerSubmission,
            coordinator: invalidHarnessAC3?.coordinator ?? invalidHarnessEAC3!.coordinator,
            ticket: ticket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
        }
        XCTAssertEqual(nextFactory.lastWriter?.appendCount, 0)
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertEqual(boundary.usage, beforeUsage)
        XCTAssertEqual((invalidHarnessAC3?.coordinator
            ?? invalidHarnessEAC3!.coordinator).claimedCompressedWriterSubmissionCount,
                       beforeClaims)
        XCTAssertEqual(next.usage.retainedTerminalOwnershipCount, 0)
        _ = next.cancel()
    }

    final func makeRealRemuxWindowContinuation(
        seed: UInt64,
        codec: VideoCodec = .h264,
        sampleEntry: HLSVideoSampleEntry = .avc1,
        parameterSets: [Data]? = nil,
        acceptedInputCount: Int = 1,
        collector: Task17ObjectCollector? = nil,
        retainPending: Bool = false
    ) async throws -> (
        binding: FMP4WriterBinding,
        format: CMFormatDescription,
        boundary: SegmentBoundaryCoordinator,
        continuation: WriterWindowContinuation,
        pending: HLSVideoRemuxSubmission?
    ) {
        let frames: [Task17Fixtures.RemuxFrame] = (0...acceptedInputCount).map { index in
            let timestamp = Int64(10_000 + index * 1_000)
            return .init(pts: timestamp, dts: timestamp, isIDR: true)
        }
        let fixture = try Task17Fixtures.remuxFixture(
            codec: codec, sampleEntry: sampleEntry, seed: seed,
            frames: frames, frameDuration: CMTime(value: 1, timescale: 1),
            parameterSetsOverride: parameterSets,
            includeHDRMetadata: parameterSets == nil)
        let writer = try Task17Fixtures.makeWriter(
            seed: seed, kind: .video, writerBinding: fixture.binding,
            sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, collector: collector,
            ownershipLimits: .init(
                rolloverThreshold: acceptedInputCount,
                hardCapacity: acceptedInputCount + 1),
            releaseTransfersImmediately: true)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        var pending: HLSVideoRemuxSubmission?
        for index in 0...acceptedInputCount {
            let submission = try fixture.builder.makeSubmission(
                for: fixture.timed[index], admission: fixture.admissions[index])
            do {
                try await writer.appendRemuxVideoAwaitingReadiness(
                    submission,
                    ticket: try fixture.boundary.issueRemuxVideoAppend(
                        for: submission, writerBinding: writer.binding))
            } catch SegmentedFMP4WriterFailure.rolloverRequired {
                XCTAssertEqual(index, acceptedInputCount)
                if retainPending { pending = submission }
            }
        }
        return (fixture.binding, fixture.builder.formatDescription,
                fixture.boundary, try await writer.finishWriterWindow(), pending)
    }

    /// 这两项集成测试验证真实 VT 硬件与 closed GOP，保留 Apple TV 真机执行路径。
    final func requireAppleTVHardwareVTTestEnvironment() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("需要 Apple TV 真机的 VT 硬件编码与 closed GOP 能力；模拟器跳过此硬件集成测试")
        #endif
    }

    final func exerciseRealRemuxAndCompressedAudioPublication(
        _ audioKind: SegmentedFMP4TrackKind,
        videoMode: Task22GenericVideoPublicationHarness.VideoMode = .remux,
        verifyFinalVideoContinuation: Bool = false
    ) async throws {
        let harness = try Task22GenericVideoPublicationHarness(
            audioKind: audioKind, videoMode: videoMode)
        let factory = LoopbackHTTPSessionFactory()
        let server = try await factory.startPreparingAsynchronously(
            itemGeneration: harness.itemGeneration, now: { 0 }, logger: { _ in },
            responseFailure: { _, _ in }, prepare: { token in
                try await harness.startPublication(loopbackSession: token)
            })
        var serverRetired = false
        defer {
            if !serverRetired {
                let ticket = server.closeAdmission()
                try? server.drain(cleanupTicket: ticket)
                try? server.retire(cleanupTicket: ticket)
            }
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var canonicalInitializations: [UInt64: HLSResourceKey] = [:]
        var canonicalBodies: [UInt64: Data] = [:]
        var servedMedia: Set<HLSResourceKey> = []
        var windowsWithHTTP: [UInt64: Set<UInt64>] = [:]
        let originalVideo = try XCTUnwrap(harness.observation.snapshot.participantVector.first {
            $0.participantID == harness.participantID
        }).binding
        let originalTicket = harness.publisher.ticket
        var continuedFinal: HLSCurrentFinalPublication?
        func serve(_ observation: Task22GenericVideoPublicationHarness.Observation) async throws {
            let snapshot = observation.snapshot
            for participantID in [harness.participantID, harness.audioParticipantID] {
                let playlist = try XCTUnwrap(snapshot.media[participantID])
                let initKey = try XCTUnwrap(playlist.initializationResources.first)
                if let canonical = canonicalInitializations[participantID] {
                    XCTAssertEqual(initKey, canonical,
                                   "第三窗仍须引用第一窗实际 served init")
                } else {
                    canonicalInitializations[participantID] = initKey
                }
                let initURL = try XCTUnwrap(URL(
                    string: server.path(for: initKey),
                    relativeTo: server.baseURL)?.absoluteURL)
                let (initBody, initResponse) = try await session.data(from: initURL)
                XCTAssertEqual(try XCTUnwrap(
                    initResponse as? HTTPURLResponse).statusCode, 200)
                if let canonicalBody = canonicalBodies[participantID] {
                    XCTAssertEqual(initBody, canonicalBody)
                } else {
                    canonicalBodies[participantID] = initBody
                }
                for key in playlist.resources where servedMedia.insert(key).inserted {
                    let url = try XCTUnwrap(URL(
                        string: server.path(for: key), relativeTo: server.baseURL)?.absoluteURL)
                    let (body, response) = try await session.data(from: url)
                    XCTAssertEqual(try XCTUnwrap(
                        response as? HTTPURLResponse).statusCode, 200)
                    XCTAssertFalse(body.isEmpty)
                    let map = try XCTUnwrap(harness.decodeCoverageMap(for: key),
                        "真实HTTP GET必须对应store正式parser的decode coverage")
                    XCTAssertEqual(map.sealedBodyLength, body.count)
                    XCTAssertFalse(map.samples.isEmpty)
                    XCTAssertFalse(map.commonByteSpans.isEmpty)
                    switch (participantID == harness.participantID, map.mediaType) {
                    case (true, .video), (false, .audio): break
                    default: XCTFail("decode coverage媒体类型必须匹配实际participant")
                    }
                    let source = try XCTUnwrap(observation.mediaSources[key],
                        "GET key 必须映射到产生该 sealed media 的准确物理 writer")
                    XCTAssertEqual(source.participantID, participantID)
                    windowsWithHTTP[source.participantID, default: []]
                        .insert(source.writerIdentity)
                }
            }
        }
        try await serve(harness.observation)
        try await harness.finish { try await serve($0) }
        if verifyFinalVideoContinuation {
            let currentVideo = try XCTUnwrap(harness.observation.snapshot.participantVector.first {
                $0.participantID == harness.participantID
            }).binding
            XCTAssertNotEqual(currentVideo.writerIdentity, originalVideo.writerIdentity)
            _ = try await waitUntilWriterCondition(timeout: .seconds(2)) {
                harness.store.currentFinalPublication(matching: currentVideo) != nil
            }
            let exact = try XCTUnwrap(harness.store.currentFinalPublication(matching: currentVideo))
            XCTAssertNil(harness.store.currentFinalPublication(matching: originalVideo),
                "The existing exact-physical-binding lookup must remain strict")
            let continued = try XCTUnwrap(harness.store.currentFinalVideoPublication(continuing: originalVideo))
            continuedFinal = continued
            XCTAssertEqual(continued, exact)
            XCTAssertEqual(continued.binding, currentVideo)
            XCTAssertTrue(harness.store.validatesCurrentFinalPublication(continued))
            for mutation in 0..<5 {
                let wrong = FMP4WriterBinding(
                    outputLifecycleEpoch: mutation == 0
                        ? AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 99_910) : originalVideo.outputLifecycleEpoch,
                    itemGeneration: .init(rawValue: originalVideo.itemGeneration.rawValue + (mutation == 1 ? 1 : 0)),
                    mediaEpoch: .init(rawValue: originalVideo.mediaEpoch.rawValue + (mutation == 2 ? 1 : 0)),
                    publicationParticipantID: .init(rawValue: originalVideo.publicationParticipantID.rawValue + (mutation == 3 ? 1 : 0)),
                    renditionIdentity: .init(rawValue: originalVideo.renditionIdentity.rawValue + (mutation == 4 ? 1 : 0)),
                    writerIdentity: originalVideo.writerIdentity)
                XCTAssertNotEqual(wrong, originalVideo)
                XCTAssertNil(harness.store.currentFinalVideoPublication(continuing: wrong))
            }
            let audio = try XCTUnwrap(harness.observation.snapshot.participantVector.first {
                $0.participantID == harness.audioParticipantID
            }).binding
            XCTAssertNil(harness.store.currentFinalVideoPublication(continuing: audio))
        }
        XCTAssertGreaterThanOrEqual(harness.videoWriterWindowCount, 3)
        XCTAssertGreaterThanOrEqual(harness.audioWriterWindowCount, 3)
        XCTAssertGreaterThanOrEqual(windowsWithHTTP[harness.participantID]?.count ?? 0, 3)
        XCTAssertGreaterThanOrEqual(
            windowsWithHTTP[harness.audioParticipantID]?.count ?? 0, 3)
        XCTAssertEqual(canonicalBodies.count, 2)
        XCTAssertTrue(canonicalBodies.values.allSatisfy { !$0.isEmpty })
        XCTAssertGreaterThanOrEqual(servedMedia.count, 6)
        XCTAssertEqual(harness.maximumInstalledWindowCount, 2)
        if videoMode == .systemVT {
            XCTAssertEqual(harness.realVTEncodedFrameCount, 480)
            XCTAssertTrue(harness.realVTHardwareProofWasStable)
        }
        XCTAssertEqual(server.usage.activeResponses, 0,
                       "所有真实GET completion后response alias必须释放")
        XCTAssertEqual(server.usage.distinctBackingBytes, 0)
        let retainedKey = try XCTUnwrap(
            harness.observation.snapshot.media[harness.participantID]?.resources.last)
        let retainedResponse = try harness.retainResponseAlias(for: retainedKey)
        defer { harness.releaseResponseAlias(retainedResponse) }
        XCTAssertEqual(harness.responseBackingBytes, retainedResponse.residentByteCount)
        XCTAssertGreaterThan(harness.responseBackingBytes, 0)
        if let continuedFinal {
            XCTAssertThrowsError(try harness.publisher.reconfigure(retiring: [harness.participantID],
                ticket: originalTicket)) {
                XCTAssertEqual($0 as? HLSPublicationFailure, .staleTicket)
            }
            XCTAssertEqual(harness.store.currentFinalVideoPublication(continuing: originalVideo), continuedFinal,
                "A stale caller ticket cannot change the committed final authority")
            _ = try harness.publisher.reconfigure(retiring: [harness.participantID], ticket: harness.publisher.ticket)
            XCTAssertNil(harness.store.currentFinalVideoPublication(continuing: originalVideo))
            XCTAssertFalse(harness.store.validatesCurrentFinalPublication(continuedFinal))
        }
        let cleanupTicket = server.closeAdmission()
        try server.drain(cleanupTicket: cleanupTicket)
        try server.retire(cleanupTicket: cleanupTicket)
        serverRetired = true
        XCTAssertEqual(server.usage.activeResponses, 0)
        XCTAssertEqual(server.usage.distinctBackingBytes, 0)
        XCTAssertEqual(harness.responseBackingBytes, retainedResponse.residentByteCount,
                       "server close/retire不能提前释放外部response backing alias")
        harness.releaseResponseAlias(retainedResponse)
        XCTAssertEqual(harness.responseBackingBytes, 0,
                       "最后response alias释放后store backing必须回到基线")
    }

    final func exerciseRealCompressedWriterWindows(
        kind: SegmentedFMP4TrackKind
    ) async throws {
        let seed: UInt64 = kind == .ac3 ? 39_300 : 39_400
        let makeUnit: (Int) throws -> (
            CompressedAudioAccessUnit, AudioServiceSemanticCoordinator)
        if kind == .ac3 {
            let harness = try Task17AC3Harness(seed: seed)
            makeUnit = { index in
                return (try harness.makeAccessUnit(presentationTimeStamp: CMTime(
                    value: Int64(index * 1_536), timescale: 48_000)),
                    harness.coordinator)
            }
        } else {
            let harness = try Task17EAC3Harness(seed: seed)
            makeUnit = { index in
                return (try harness.makeSixMemberAccessUnit(presentationBase: CMTime(
                    value: Int64(index * 1_536), timescale: 48_000)),
                    harness.coordinator)
            }
        }
        let firstPair = try makeUnit(0)
        let firstUnit = firstPair.0
        let format = try Task17Fixtures.compressedAudioFormat(for: firstUnit)
        let boundary = try SegmentBoundaryCoordinator(mode: .audioOnly(epochStart: .zero))
        var binding = Task17Fixtures.binding(seed: seed)
        try boundary.registerAudioRendition(
            binding.renditionIdentity,
            accessUnit: kind == .ac3
                ? .ac3(sampleRate: 48_000)
                : .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536),
            firstEffectiveStart: .zero)
        var writer = try Task17Fixtures.makeWriter(
            seed: seed, kind: kind, writerBinding: binding,
            sourceFormatHint: format, boundary: boundary,
            compressedFormatConfiguration: firstUnit.formatConfiguration,
            ownershipLimits: .init(rolloverThreshold: 160, hardCapacity: 384),
            releaseTransfersImmediately: true)
        try writer.start(at: .zero)

        var inputIndex = 0
        var windowInputCounts: [Int] = []
        while inputIndex < 385 {
            let pair = inputIndex == 0 ? firstPair : try makeUnit(inputIndex)
            let unit = pair.0
            let coordinator = pair.1
            do {
                try await writer.appendCompressedAwaitingReadiness(
                    unit.writerSubmission,
                    coordinator: coordinator,
                    ticket: try boundary.issueCompressedAudioAppend(
                        for: unit, writerBinding: writer.binding))
                inputIndex += 1
            } catch SegmentedFMP4WriterFailure.rolloverRequired {
                XCTAssertLessThanOrEqual(
                    writer.usage.retainedTerminalOwnershipCount, 384)
                let continuation = try await writer.finishWriterWindow()
                windowInputCounts.append(continuation.predecessorTerminal.inputCount)
                binding = Task17Fixtures.rolloverBinding(
                    from: binding,
                    writerIdentity: .init(rawValue: seed + 10_000
                        + UInt64(windowInputCounts.count)))
                writer = try Task17Fixtures.makeWriter(
                    seed: seed, kind: kind, writerBinding: binding,
                    sourceFormatHint: format, boundary: boundary,
                    compressedFormatConfiguration: firstUnit.formatConfiguration,
                    ownershipLimits: .init(rolloverThreshold: 160, hardCapacity: 384),
                    writerWindowContinuation: continuation,
                    releaseTransfersImmediately: true)
                try writer.start(at: .zero)
                try await writer.appendCompressedAwaitingReadiness(
                    unit.writerSubmission,
                    coordinator: coordinator,
                    ticket: try boundary.issueCompressedAudioAppend(
                        for: unit, writerBinding: writer.binding))
                inputIndex += 1
            }
        }
        let final = try await writer.finish()
        windowInputCounts.append(final.inputCount)
        XCTAssertEqual(windowInputCounts.count, 3)
        XCTAssertEqual(windowInputCounts.reduce(0, +), 385)
        XCTAssertTrue(windowInputCounts.allSatisfy { $0 <= 384 })
        XCTAssertEqual(writer.usage.retainedTerminalOwnershipCount, 0)
    }
}

final class Task22GenericVideoPublicationSink: @unchecked Sendable {
    private struct Task22PublicationDiagnostic: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
    private enum StageFailure: Error, CustomStringConvertible {
        case mediaNotInstalled
        case timeline(Error)
        case offer(Error)
        case publish(Error)
        var description: String {
            switch self {
            case .mediaNotInstalled: "mediaNotInstalled"
            case .timeline(let error): "timeline(\(error))"
            case .offer(let error): "offer(\(error))"
            case .publish(let error): "publish(\(error))"
            }
        }
    }
    private struct ReceiveFailure: Error, CustomStringConvertible {
        let kind: SealedMediaObjectKind
        let participantID: UInt64
        let writerID: UInt64
        let underlying: Error
        var description: String {
            "receive(kind=\(kind),participant=\(participantID),writer=\(writerID)): \(underlying)"
        }
    }
    struct MediaSource {
        let participantID: UInt64
        let writerIdentity: UInt64
    }
    final class Window {
        let binding: FMP4WriterBinding
        let relay: SegmentReportRelay
        let writer: SegmentedFMP4Writer
        var initialization: SealedMediaObject?
        var proof: EpochFormatProof?
        var timeline: SegmentTimelineValidator?
        var pendingMedia: [SealedMediaObject] = []
        var installed = false
        init(binding: FMP4WriterBinding, relay: SegmentReportRelay,
             writer: SegmentedFMP4Writer) {
            self.binding = binding; self.relay = relay; self.writer = writer
        }
    }
    private let lock = NSRecursiveLock()
    private let loopbackSession: LoopbackSessionToken
    private let initialBindings: [FMP4WriterBinding]
    private let audioCodec: HLSAudioCodec
    private var windows: [Window] = []
    private var current: [UInt64: Window] = [:]
    private var storedError: Error?
    private var lastLogicalSequence: UInt64 = 0
    private var mediaSources: [HLSResourceKey: MediaSource] = [:]
    private var mediaSourceOrder: [HLSResourceKey] = []
    private var bandwidthSamples: [UInt64: [HLSBandwidthSample]] = [:]
    private(set) var store: SealedMediaStore?
    private(set) var declaration: HLSItemDeclaration?
    private(set) var publisher: HLSPublicationCoordinator?
    private(set) var maximumInstalledWindowCount = 0

    init(loopbackSession: LoopbackSessionToken,
         initialBindings: [FMP4WriterBinding], audioCodec: HLSAudioCodec) {
        self.loopbackSession = loopbackSession
        self.initialBindings = initialBindings
        self.audioCodec = audioCodec
    }

    func register(_ window: Window) {
        lock.withLock {
            precondition(windows.filter {
                $0.binding.publicationParticipantID == window.binding.publicationParticipantID
            }.count < 2)
            windows.append(window)
            maximumInstalledWindowCount = max(maximumInstalledWindowCount,
                windows.filter {
                    $0.binding.publicationParticipantID
                        == window.binding.publicationParticipantID
                }.count)
        }
    }

    func receive(_ object: SealedMediaObject, relay: SegmentReportRelay) {
        lock.withLock {
            guard storedError == nil,
                  let window = windows.first(where: {
                      $0.binding.writerIdentity == object.binding.writerIdentity
                        && $0.relay === relay
                  }) else {
                _ = relay.releaseForControl(object); return
            }
            do {
                if object.kind == .initialization {
                    window.initialization = object
                    window.proof = try FinalFMP4Validator(
                        binding: window.binding,
                        mediaType: window.writer.trackKind == .video ? .video : .audio)
                        .validateInitialization(object)
                    if publisher == nil { try installInitialIfReady() }
                    else { try installSuccessor(window) }
                } else {
                    if publisher == nil, window.initialization != nil {
                        guard window.pendingMedia.count < 8 else {
                            throw HLSPublicationFailure.capacityExceeded
                        }
                        window.pendingMedia.append(object)
                        return
                    }
                    guard let publisher, let proof = window.proof, window.installed else {
                        throw StageFailure.mediaNotInstalled
                    }
                    let timeline = window.timeline ?? SegmentTimelineValidator(
                        proof: proof, firstLogicalSequence: object.logicalSequence)
                    window.timeline = timeline
                    let receipt: SegmentValidationReceipt
                    do { receipt = try timeline.validate(object, using: proof) }
                    catch { throw StageFailure.timeline(error) }
                    lastLogicalSequence = object.logicalSequence
                    let resourceKey = HLSResourceKey(object)
                    mediaSources[resourceKey] = .init(
                        participantID: object.binding.publicationParticipantID.rawValue,
                        writerIdentity: object.binding.writerIdentity.rawValue)
                    mediaSourceOrder.append(resourceKey)
                    let offered: HLSPublicationResult
                    do {
                        offered = try publisher.offer(
                            object, receipt: receipt, relay: relay,
                            ticket: publisher.ticket,
                            now: Int64(object.logicalSequence + 1) * Task19.second)
                    } catch {
                        let boundary = try XCTUnwrap(object.publicationEvidence?.boundary)
                        let duration = receipt.presentationRange.duration
                        let samples = Array((bandwidthSamples[
                            object.binding.publicationParticipantID.rawValue] ?? []).suffix(6))
                            + [.init(bodyBytes: UInt64(object.bytes.count), duration: duration)]
                        let measured = try? HLSBandwidth.measure(samples)
                        let unit = boundary.accessUnitDuration.map {
                            "\($0.value)/\($0.timescale)"
                        } ?? "nil"
                        let bandwidth = measured.map {
                            "peak=\($0.peak),average=\($0.average)"
                        } ?? "unavailable"
                        let detail = "\(error); sequence=\(object.logicalSequence); "
                            + "actual=\(receipt.presentationRange.start.value)/"
                            + "\(receipt.presentationRange.start.timescale); "
                            + "duration=\(duration.value)/\(duration.timescale); "
                            + "common=\(boundary.commonStart.value)/"
                            + "\(boundary.commonStart.timescale); "
                            + "epoch=\(boundary.epochStart.value)/"
                            + "\(boundary.epochStart.timescale); unit=\(unit); "
                            + "bytes=\(object.bytes.count); bandwidth=\(bandwidth)"
                        throw StageFailure.offer(Task22PublicationDiagnostic(detail))
                    }
                    bandwidthSamples[object.binding.publicationParticipantID.rawValue,
                                     default: []].append(.init(
                                        bodyBytes: UInt64(object.bytes.count),
                                        duration: receipt.presentationRange.duration))
                    if bandwidthSamples[object.binding.publicationParticipantID.rawValue,
                                        default: []].count > 6 {
                        bandwidthSamples[object.binding.publicationParticipantID.rawValue]?
                            .removeFirst()
                    }
                    if case .accepted = offered {
                        do {
                            _ = try publisher.publish(
                                ticket: publisher.ticket,
                                now: Int64(object.logicalSequence + 1) * Task19.second)
                        } catch { throw StageFailure.publish(error) }
                    }
                    while mediaSourceOrder.count > 32 {
                        let visible = Set(publisher.visible?.media.values.flatMap(\.resources) ?? [])
                        guard let index = mediaSourceOrder.firstIndex(where: {
                            !visible.contains($0)
                        }) else { break }
                        let removed = mediaSourceOrder.remove(at: index)
                        mediaSources.removeValue(forKey: removed)
                    }
                }
            } catch {
                storedError = ReceiveFailure(
                    kind: object.kind,
                    participantID: object.binding.publicationParticipantID.rawValue,
                    writerID: object.binding.writerIdentity.rawValue,
                    underlying: error)
                _ = relay.releaseForControl(object)
            }
        }
    }

    private func installInitialIfReady() throws {
        let initial = try initialBindings.map { binding in
            try XCTUnwrap(windows.first { $0.binding == binding })
        }
        guard initial.allSatisfy({ $0.initialization != nil && $0.proof != nil }) else {
            return
        }
        let video = try XCTUnwrap(initial.first { $0.proof?.mediaType == .video })
        let audio = try XCTUnwrap(initial.first { $0.proof?.mediaType == .audio })
        let videoInitialization = try XCTUnwrap(video.initialization)
        let videoFormat = try XCTUnwrap(videoInitialization.publicationEvidence?.format)
        let audioInitialization = try XCTUnwrap(audio.initialization)
        let audioFormat = try XCTUnwrap(audioInitialization.publicationEvidence?.format)
        let declaration = HLSItemDeclaration(
            itemGeneration: video.binding.itemGeneration.rawValue,
            token: loopbackSession.value,
            video: .init(
                participantID: video.binding.publicationParticipantID.rawValue,
                codec: videoFormat.codec, width: videoFormat.width,
                height: videoFormat.height, frameRateMilli: 30_000,
                videoRange: videoFormat.videoRange,
                peakEnvelope: 81_600_000),
            audio: [.init(
                participantID: audio.binding.publicationParticipantID.rawValue,
                renditionID: "task22-companion", codec: audioCodec,
                channels: audioFormat.channels, language: nil, score: 100,
                peakEnvelope: 6_208_000)])
        let store = SealedMediaStore(
            loopbackSession: loopbackSession,
            itemGeneration: video.binding.itemGeneration.rawValue)
        let publisher = try HLSPublicationCoordinator(
            store: store,
            participants: try initial.map { window in .init(
                initialization: try XCTUnwrap(window.initialization),
                proof: try XCTUnwrap(window.proof),
                relay: window.relay, candidateTicket: nil) },
            declaration: declaration,
            anchor: .init(mediaOrigin: .init(value: 10, timescale: 1),
                          utcMilliseconds: 1_788_912_000_000))
        for window in initial {
            window.installed = true
            current[window.binding.publicationParticipantID.rawValue] = window
        }
        self.store = store; self.declaration = declaration; self.publisher = publisher
        for window in initial {
            let pending = window.pendingMedia
            window.pendingMedia.removeAll(keepingCapacity: true)
            for object in pending { receive(object, relay: window.relay) }
        }
    }

    private func installSuccessor(_ window: Window) throws {
        let participantID = window.binding.publicationParticipantID.rawValue
        guard let publisher, let store, let previous = current[participantID],
              let predecessorInitialization = previous.initialization,
              let predecessorProof = previous.proof,
              let successorInitialization = window.initialization,
              let successorProof = window.proof,
              let admission = window.writer.writerWindowAdmission else {
            throw HLSPublicationFailure.identityMismatch
        }
        var wrongCanonical = HLSResourceKey(predecessorInitialization)
        wrongCanonical.itemGeneration += 1
        XCTAssertFalse(store.advanceWriterWindowInitialization(
            canonicalKey: wrongCanonical,
            predecessorInitialization: predecessorInitialization,
            predecessorProof: predecessorProof,
            successorInitialization: successorInitialization,
            successorProof: successorProof,
            admission: admission, relay: window.relay))
        _ = try publisher.advanceWriterWindow(
            .init(initialization: successorInitialization, proof: successorProof,
                  relay: window.relay, candidateTicket: nil,
                  writerWindowAdmission: admission),
            admission: admission, ticket: publisher.ticket)
        window.installed = true
        current[participantID] = window
        windows.removeAll {
            $0.binding.publicationParticipantID.rawValue == participantID && $0 !== window
        }
    }

    var hasVisiblePublication: Bool { lock.withLock { publisher?.visible != nil } }
    func mediaSources(for snapshot: HLSPublishedSnapshot)
        -> [HLSResourceKey: MediaSource] {
        lock.withLock {
            let keys = Set(snapshot.media.values.flatMap(\.resources))
            return mediaSources.filter { keys.contains($0.key) }
        }
    }
    func throwIfFailed() throws { try lock.withLock { if let storedError { throw storedError } } }
    func finishPublication() throws {
        try lock.withLock {
            try throwIfFailed()
            guard let publisher else { throw HLSPublicationFailure.identityMismatch }
            _ = try publisher.publish(
                ticket: publisher.ticket,
                now: Int64(lastLogicalSequence + 2) * Task19.second,
                naturalEnd: true)
        }
    }
}

final class Task22GenericVideoPublicationHarness: @unchecked Sendable {
    enum VideoMode: Equatable { case remux, systemVT }
    enum SystemVTCadenceMutation: CaseIterable {
        case ptsGap, ptsDuplicate, ptsBackward, duration
    }
    struct Observation {
        let snapshot: HLSPublishedSnapshot
        let mediaSources: [HLSResourceKey: Task22GenericVideoPublicationSink.MediaSource]
    }
    private let fixture: Task17Fixtures.RemuxFixture
    private let videoMode: VideoMode
    private let audioKind: SegmentedFMP4TrackKind
    private let audioCoordinator: AudioServiceSemanticCoordinator
    private let makeAudioUnit: (Int) throws -> CompressedAudioAccessUnit
    private let firstAudioUnit: CompressedAudioAccessUnit
    private var builder: HLSVideoRemuxSubmissionBuilder
    private var binding: FMP4WriterBinding
    private var audioBinding: FMP4WriterBinding
    private var writer: SegmentedFMP4Writer!
    private var audioWriter: SegmentedFMP4Writer!
    private var sink: Task22GenericVideoPublicationSink!
    private var inputIndex = 0
    private var audioInputIndex = 0
    private var pending: HLSVideoRemuxSubmission?
    private var encoder: VTVideoEncoder?
    private var pendingEncoded: HLSVideoEncodedOutput?
    private var videoPixelBuffer: CVPixelBuffer?
    private var firstHardwareProof: VTHardwareEncoderProof?
    private(set) var realVTEncodedFrameCount: UInt64 = 0
    private(set) var realVTHardwareProofWasStable = true
    private var pendingAudio: CompressedAudioAccessUnit?
    private let audioInputCount = 500
    private(set) var videoWriterWindowCount = 0
    private(set) var audioWriterWindowCount = 0
    var itemGeneration: UInt64 { binding.itemGeneration.rawValue }
    var participantID: UInt64 { binding.publicationParticipantID.rawValue }
    var audioParticipantID: UInt64 { audioBinding.publicationParticipantID.rawValue }
    var maximumInstalledWindowCount: Int { sink.maximumInstalledWindowCount }
    func decodeCoverageMap(for key: HLSResourceKey) -> SealedDecodeCoverageMap? {
        sink.store?.decodeCoverageMap(for: key)
    }
    var responseBackingBytes: Int { sink.store?.usage.responseBackingBytes ?? 0 }
    var store: SealedMediaStore { sink.store! }
    var publisher: HLSPublicationCoordinator { sink.publisher! }
    func retainResponseAlias(for key: HLSResourceKey) throws -> HLSMediaResponseLease {
        try XCTUnwrap(try sink.store?.acquireResponse(
            key, token: sink.declaration!.token, now: 0))
    }
    func releaseResponseAlias(_ lease: HLSMediaResponseLease) {
        sink.store?.release(lease, now: 0)
    }
    var observation: Observation {
        let snapshot = sink.publisher!.visible!
        return .init(snapshot: snapshot,
                     mediaSources: sink.mediaSources(for: snapshot))
    }

    func exerciseSystemVTSuccessorFirstCadenceRejection(
        _ mutation: SystemVTCadenceMutation
    ) async throws {
        try await prepareSystemVT()
        defer { encoder?.cancel() }
        let firstOutput = try await encodeSystemVTFrame(at: 0)
        let first = try Task17Fixtures.makeWriter(
            seed: 39_700, kind: .video, writerBinding: binding,
            sourceFormatHint: CMSampleBufferGetFormatDescription(firstOutput.sampleBuffer),
            boundary: fixture.boundary,
            ownershipLimits: .init(rolloverThreshold: 30, hardCapacity: 64),
            releaseTransfersImmediately: true)
        try first.start(at: CMTime(value: 10, timescale: 1))
        var precedingOutputs: [HLSVideoEncodedOutput] = []
        for index in 0..<30 {
            let output = index == 0 ? firstOutput : try await encodeSystemVTFrame(at: index)
            if index >= 28 { precedingOutputs.append(output) }
            try await first.appendVideoAwaitingReadiness(
                output,
                ticket: try fixture.boundary.issueVideoAppend(
                    for: output, writerBinding: first.binding))
        }
        let rollover = try await encodeSystemVTFrame(at: 30)
        await assertWriterThrowsError(try await first.appendVideoAwaitingReadiness(
            rollover,
            ticket: try fixture.boundary.issueVideoAppend(
                for: rollover, writerBinding: first.binding))) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .rolloverRequired)
        }
        let continuation = try await first.finishWriterWindow()
        let nextBinding = Task17Fixtures.rolloverBinding(
            from: binding, writerIdentity: .init(rawValue: 89_700))
        let next = try Task17Fixtures.makeWriter(
            seed: 39_701, kind: .video, writerBinding: nextBinding,
            sourceFormatHint: CMSampleBufferGetFormatDescription(firstOutput.sampleBuffer),
            boundary: fixture.boundary,
            ownershipLimits: .init(rolloverThreshold: 30, hardCapacity: 64),
            writerWindowContinuation: continuation,
            releaseTransfersImmediately: true)
        try next.start(at: .zero)
        let source: HLSVideoEncodedOutput
        switch mutation {
        case .ptsDuplicate:
            source = try XCTUnwrap(precedingOutputs.last)
        case .ptsBackward:
            source = try XCTUnwrap(precedingOutputs.first)
        case .ptsGap, .duration:
            source = rollover
        }
        var timing = CMSampleTimingInfo(
            duration: mutation == .duration
                ? CMTime(value: 2, timescale: 30)
                : CMSampleBufferGetDuration(source.sampleBuffer),
            presentationTimeStamp: mutation == .ptsGap
                ? CMTime(value: 332, timescale: 30)
                : CMSampleBufferGetPresentationTimeStamp(source.sampleBuffer),
            decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(source.sampleBuffer))
        var copied: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: source.sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copied), noErr)
        let invalid = HLSVideoEncodedOutput(
            sourceIdentity: source.sourceIdentity,
            sampleBuffer: try XCTUnwrap(copied),
            presentationOrigin: source.presentationOrigin,
            inputFormatSignature: source.inputFormatSignature,
            hardwareProof: source.hardwareProof)
        XCTAssertEqual(invalid.hardwareProof, firstOutput.hardwareProof)
        let before = fixture.boundary.usage
        if mutation == .ptsGap {
            XCTAssertThrowsError(try fixture.boundary.issueVideoAppend(
                for: invalid, writerBinding: next.binding)) {
                XCTAssertEqual($0 as? SegmentBoundaryFailure, .videoBoundaryExceeded)
            }
            XCTAssertEqual(fixture.boundary.usage, before)
            XCTAssertEqual(next.usage.retainedTerminalOwnershipCount, 0)
            _ = next.cancel()
            let receipt: HLSVideoEncoderFinishReceipt = try await withCheckedThrowingContinuation {
                continuation in encoder!.finish { continuation.resume(with: $0) }
            }
            XCTAssertEqual(receipt.hardwareProof, firstOutput.hardwareProof)
            return
        }
        let ticket = try fixture.boundary.issueVideoAppend(
            for: invalid, writerBinding: next.binding)
        await assertWriterThrowsError(try await next.appendVideoAwaitingReadiness(invalid, ticket: ticket)) {
            XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .sourceFormatMismatch)
        }
        XCTAssertNil(ticket.committedBoundary)
        XCTAssertEqual(fixture.boundary.usage, before)
        XCTAssertEqual(next.usage.retainedTerminalOwnershipCount, 0)
        _ = next.cancel()
        let receipt: HLSVideoEncoderFinishReceipt = try await withCheckedThrowingContinuation {
            continuation in encoder!.finish { continuation.resume(with: $0) }
        }
        XCTAssertEqual(receipt.hardwareProof, firstOutput.hardwareProof)
    }

    init(audioKind: SegmentedFMP4TrackKind, videoMode: VideoMode = .remux) throws {
        precondition(audioKind == .ac3 || audioKind == .eac3)
        // 16 秒真实输入让视频恰好在公共边界结束；短于一秒的任意 EOF 尾段
        // 由后端自然终态策略处理，不把普通 publisher 的视频下限放宽。
        let frames = (0..<480).map { index in
            Task17Fixtures.RemuxFrame(
                pts: 300_000 + Int64(index * 1_000),
                dts: 300_000 + Int64(index * 1_000), isIDR: true)
        }
        let videoFixture = try Task17Fixtures.remuxFixture(
            codec: .h264, sampleEntry: .avc1, seed: 39_700,
            frames: frames, frameDuration: CMTime(value: 1, timescale: 30),
            frameTimestampTimescale: 30_000,
            boundaryVideoMode: videoMode == .systemVT
                ? .reencodedClosedGOP : .passthrough)
        fixture = videoFixture
        self.videoMode = videoMode
        builder = videoFixture.builder
        binding = videoFixture.binding
        self.audioKind = audioKind
        audioBinding = FMP4WriterBinding(
            outputLifecycleEpoch: videoFixture.binding.outputLifecycleEpoch,
            itemGeneration: videoFixture.binding.itemGeneration,
            mediaEpoch: videoFixture.binding.mediaEpoch,
            publicationParticipantID: .init(rawValue:
                videoFixture.binding.publicationParticipantID.rawValue + 1),
            renditionIdentity: .init(rawValue:
                videoFixture.binding.renditionIdentity.rawValue + 1),
            writerIdentity: .init(rawValue:
                videoFixture.binding.writerIdentity.rawValue + 10_000))
        let owner = CompressedAudioBranchOwnerIdentity.audioVideo(
            outputLifecycleEpoch: audioBinding.outputLifecycleEpoch,
            itemGeneration: audioBinding.itemGeneration,
            mediaEpoch: audioBinding.mediaEpoch,
            publicationParticipantID: audioBinding.publicationParticipantID,
            renditionIdentity: audioBinding.renditionIdentity)
        let resolvedCoordinator: AudioServiceSemanticCoordinator
        let resolvedUnitFactory: (Int) throws -> CompressedAudioAccessUnit
        if audioKind == .ac3 {
            let harness = try Task17AC3Harness(
                seed: 39_800,
                admission: .directCompressed(
                    owner, branchGeneration: 39_810,
                    admissionFenceRevision: 39_811))
            resolvedCoordinator = harness.coordinator
            resolvedUnitFactory = { index in try harness.makeAccessUnit(
                presentationTimeStamp: CMTime(
                    value: 480_000 + Int64(index * 1_536), timescale: 48_000)) }
        } else {
            let harness = try Task17EAC3Harness(
                seed: 39_900,
                admission: .eac3Aggregation(
                    owner, branchGeneration: 39_910,
                    admissionFenceRevision: 39_911))
            resolvedCoordinator = harness.coordinator
            resolvedUnitFactory = { index in try harness.makeSixMemberAccessUnit(
                presentationBase: CMTime(
                    value: 480_000 + Int64(index * 1_536), timescale: 48_000)) }
        }
        audioCoordinator = resolvedCoordinator
        makeAudioUnit = resolvedUnitFactory
        firstAudioUnit = try resolvedUnitFactory(0)
        try videoFixture.boundary.registerAudioRendition(
            audioBinding.renditionIdentity,
            accessUnit: audioKind == .ac3
                ? .ac3(sampleRate: 48_000)
                : .eac3Aggregated(sampleRate: 48_000, sampleCount: 1_536),
            firstEffectiveStart: CMTime(value: 10, timescale: 1))
    }

    func startPublication(loopbackSession: LoopbackSessionToken) async throws
        -> LoopbackPreparedPublication {
        sink = Task22GenericVideoPublicationSink(
            loopbackSession: loopbackSession,
            initialBindings: [binding, audioBinding],
            audioCodec: audioKind == .ac3 ? .ac3 : .eac3)
        if videoMode == .systemVT {
            try await prepareSystemVT()
            pendingEncoded = try await encodeSystemVTFrame(at: inputIndex)
        }
        writer = try makeWriter(binding: binding, continuation: nil)
        audioWriter = try makeAudioWriter(binding: audioBinding, continuation: nil)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        try audioWriter.start(at: CMTime(value: 10, timescale: 1))
        videoWriterWindowCount = 1
        audioWriterWindowCount = 1
        while !sink.hasVisiblePublication {
            guard inputIndex < fixture.timed.count || audioInputIndex < audioInputCount else {
                throw HLSPublicationFailure.identityMismatch
            }
            try await appendNextStreamByTime()
            try sink.throwIfFailed()
        }
        try sink.throwIfFailed()
        return LoopbackPreparedPublication(
            store: sink.store!, declaration: sink.declaration!,
            snapshot: sink.publisher!.visible!)
    }

    func finish(_ observe: (Observation) async throws -> Void) async throws {
        var seen = sink.publisher?.visible?.publicationSequence
        while inputIndex < fixture.timed.count || audioInputIndex < audioInputCount {
            try await appendNextStreamByTime()
            try sink.throwIfFailed()
            if let snapshot = sink.publisher?.visible,
               snapshot.publicationSequence != seen {
                seen = snapshot.publicationSequence
                try await observe(.init(
                    snapshot: snapshot,
                    mediaSources: sink.mediaSources(for: snapshot)))
            }
        }
        if let encoder {
            let receipt: HLSVideoEncoderFinishReceipt = try await withCheckedThrowingContinuation {
                continuation in
                encoder.finish { continuation.resume(with: $0) }
            }
            realVTEncodedFrameCount = receipt.encodedFrameCount
            realVTHardwareProofWasStable = realVTHardwareProofWasStable
                && receipt.hardwareProof == firstHardwareProof
        }
        _ = try await writer.finish()
        _ = try await audioWriter.finish()
        try sink.finishPublication()
        try sink.throwIfFailed()
        if let snapshot = sink.publisher?.visible,
           snapshot.publicationSequence != seen {
            try await observe(.init(
                snapshot: snapshot,
                mediaSources: sink.mediaSources(for: snapshot)))
        }
    }

    private func appendNext() async throws {
        let submission: HLSVideoRemuxSubmission
        if let pending { submission = pending }
        else {
            submission = try builder.makeSubmission(
                for: fixture.timed[inputIndex], admission: fixture.admissions[inputIndex])
            pending = submission
        }
        try await writer.appendRemuxVideoAwaitingReadiness(
            submission,
            ticket: try fixture.boundary.issueRemuxVideoAppend(
                for: submission, writerBinding: writer.binding))
        pending = nil
        inputIndex += 1
    }

    private func appendNextAcrossWriterWindows() async throws {
        if videoMode == .systemVT {
            try await appendNextSystemVTAcrossWriterWindows()
            return
        }
        do {
            try await appendNext()
        } catch SegmentedFMP4WriterFailure.rolloverRequired {
            let pending = try XCTUnwrap(pending,
                "rollover 后必须重送抛错前保存的同一 pending core")
            let continuation = try await writer.finishWriterWindow()
            binding = Task17Fixtures.rolloverBinding(
                from: binding,
                writerIdentity: .init(rawValue: 49_700 + UInt64(videoWriterWindowCount)))
            writer = try makeWriter(binding: binding, continuation: continuation)
            let admission = try XCTUnwrap(writer.writerWindowAdmission)
            builder = try HLSVideoRemuxSubmissionBuilder(
                resuming: builder, binding: binding, admission: admission)
            let attempt = try pending.claimWriterAttempt(
                binding: binding, admission: admission)
            try writer.start(at: .zero)
            videoWriterWindowCount += 1
            try await writer.appendRemuxVideoAwaitingReadiness(
                attempt,
                ticket: try fixture.boundary.issueRemuxVideoAppend(for: attempt))
            self.pending = nil
            inputIndex += 1
        }
    }

    private func appendNextSystemVTAcrossWriterWindows() async throws {
        let output: HLSVideoEncodedOutput
        if let pendingEncoded { output = pendingEncoded }
        else { output = try await encodeSystemVTFrame(at: inputIndex) }
        pendingEncoded = output
        do {
            try await writer.appendVideoAwaitingReadiness(
                output,
                ticket: try fixture.boundary.issueVideoAppend(
                    for: output, writerBinding: writer.binding))
        } catch SegmentedFMP4WriterFailure.rolloverRequired {
            let continuation = try await writer.finishWriterWindow()
            binding = Task17Fixtures.rolloverBinding(
                from: binding,
                writerIdentity: .init(rawValue: 49_700 + UInt64(videoWriterWindowCount)))
            writer = try makeWriter(binding: binding, continuation: continuation)
            try writer.start(at: .zero)
            videoWriterWindowCount += 1
            try await writer.appendVideoAwaitingReadiness(
                output,
                ticket: try fixture.boundary.issueVideoAppend(
                    for: output, writerBinding: writer.binding))
        }
        pendingEncoded = nil
        inputIndex += 1
    }

    private func prepareSystemVT() async throws {
        let format = systemVTFormat()
        let bitrate = try VTVideoBitratePolicy.freeze(
            firstTwoSecondsByteCount: 100,
            width: format.width,
            height: format.height,
            bitDepth: format.bitDepth,
            dynamicRange: format.dynamicRange)
        encoder = try VTVideoEncoder(configuration: .init(
            generation: .init(rawValue: 22_002),
            inputFormat: format,
            frameRate: try XCTUnwrap(MediaRational(num: 30, den: 1)),
            bitrate: bitrate,
            maximumPendingFrameCount: 4))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(format.width),
            Int(format.height),
            format.pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &buffer
        ), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey,
                              kCVImageBufferChromaLocation_Left, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferChromaLocationBottomFieldKey,
                              kCVImageBufferChromaLocation_Left, .shouldPropagate)
        videoPixelBuffer = pixelBuffer
    }

    private func encodeSystemVTFrame(at index: Int) async throws -> HLSVideoEncodedOutput {
        let encoder = try XCTUnwrap(encoder)
        let format = systemVTFormat()
        let identity = VideoEncodingFrameIdentity(
            generation: .init(rawValue: 22_002),
            accessUnitID: UInt64(index + 1),
            sequenceNumber: UInt64(index + 1))
        let frame = try VideoEncodingFrame(
            identity: identity,
            pixelBuffer: try XCTUnwrap(videoPixelBuffer),
            surfaceLease: VideoEncodingSurfaceLease {},
            presentationTimeStamp: CMTime(value: Int64(300 + index), timescale: 30),
            duration: CMTime(value: 1, timescale: 30),
            presentationOrigin: .raw,
            reliableFieldOrder: nil,
            inputFormatSignature: format)
        let output: HLSVideoEncodedOutput = try await withCheckedThrowingContinuation {
            continuation in
            encoder.encode(frame: frame) { continuation.resume(with: $0) }
        }
        if let firstHardwareProof {
            realVTHardwareProofWasStable = realVTHardwareProofWasStable
                && output.hardwareProof == firstHardwareProof
        } else {
            firstHardwareProof = output.hardwareProof
        }
        return output
    }

    private func systemVTFormat() -> VideoEncodingInputFormatSignature {
        VideoEncodingInputFormatSignature(
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: 1_280,
            height: 720,
            bitDepth: 8,
            range: .video,
            primaries: .bt709,
            transfer: .bt709,
            matrix: .bt709,
            cleanAperture: nil,
            sampleAspectRatio: nil,
            chromaLocation: .init(topField: "Left", bottomField: "Left"),
            masteringDisplayColorVolume: nil,
            contentLightLevelInfo: nil)
    }

    private func appendNextAudioAcrossWriterWindows() async throws {
        let unit = try pendingAudio ?? (audioInputIndex == 0
            ? firstAudioUnit : makeAudioUnit(audioInputIndex))
        pendingAudio = unit
        do {
            try await audioWriter.appendCompressedAwaitingReadiness(
                unit.writerSubmission, coordinator: audioCoordinator,
                ticket: try fixture.boundary.issueCompressedAudioAppend(
                    for: unit, writerBinding: audioWriter.binding))
        } catch SegmentedFMP4WriterFailure.rolloverRequired {
            let continuation = try await audioWriter.finishWriterWindow()
            audioBinding = Task17Fixtures.rolloverBinding(
                from: audioBinding,
                writerIdentity: .init(rawValue: 59_700 + UInt64(audioWriterWindowCount)))
            audioWriter = try makeAudioWriter(
                binding: audioBinding, continuation: continuation)
            try audioWriter.start(at: .zero)
            audioWriterWindowCount += 1
            try await audioWriter.appendCompressedAwaitingReadiness(
                unit.writerSubmission, coordinator: audioCoordinator,
                ticket: try fixture.boundary.issueCompressedAudioAppend(
                    for: unit, writerBinding: audioWriter.binding))
        }
        pendingAudio = nil
        audioInputIndex += 1
    }

    private func appendNextStreamByTime() async throws {
        if audioInputIndex >= audioInputCount {
            try await appendNextAcrossWriterWindows()
        } else if inputIndex >= fixture.timed.count {
            try await appendNextAudioAcrossWriterWindows()
        } else if 125 * inputIndex <= 120 * audioInputIndex {
            try await appendNextAcrossWriterWindows()
        } else {
            try await appendNextAudioAcrossWriterWindows()
        }
    }

    private func makeWriter(binding: FMP4WriterBinding,
                            continuation: WriterWindowContinuation?) throws
        -> SegmentedFMP4Writer {
        let holder = Task17RelayHolder()
        let relay = SegmentReportRelay(
            binding: binding, limits: .video, capacity: 8,
            objectSink: { [weak sink] object in
                guard let relay = holder.relay else { return }
                sink?.receive(object, relay: relay)
            })
        holder.relay = relay
        let writer = try SegmentedFMP4Writer(
            binding: binding, trackKind: .video,
            sourceFormatHint: videoMode == .systemVT
                ? try XCTUnwrap(pendingEncoded.flatMap {
                    CMSampleBufferGetFormatDescription($0.sampleBuffer)
                })
                : builder.formatDescription,
            boundarySession: fixture.boundary.session,
            compressedFormatConfiguration: nil,
            ownershipLimits: .init(rolloverThreshold: 192, hardCapacity: 384),
            relay: relay,
            systemFactory: AVAssetSegmentedFMP4SystemWriterFactory(),
            writerWindowContinuation: continuation)
        sink.register(.init(binding: binding, relay: relay, writer: writer))
        return writer
    }

    private func makeAudioWriter(binding: FMP4WriterBinding,
                                 continuation: WriterWindowContinuation?) throws
        -> SegmentedFMP4Writer {
        let holder = Task17RelayHolder()
        let relay = SegmentReportRelay(
            binding: binding, limits: .audio, capacity: 8,
            objectSink: { [weak sink] object in
                guard let relay = holder.relay else { return }
                sink?.receive(object, relay: relay)
            })
        holder.relay = relay
        let writer = try SegmentedFMP4Writer(
            binding: binding, trackKind: audioKind,
            sourceFormatHint: Task17Fixtures.compressedAudioFormat(for: firstAudioUnit),
            boundarySession: fixture.boundary.session,
            compressedFormatConfiguration: firstAudioUnit.formatConfiguration,
            ownershipLimits: .init(rolloverThreshold: 192, hardCapacity: 384),
            relay: relay,
            systemFactory: AVAssetSegmentedFMP4SystemWriterFactory(),
            writerWindowContinuation: continuation)
        sink.register(.init(binding: binding, relay: relay, writer: writer))
        return writer
    }
}

final class Task22LongPublicationSink: @unchecked Sendable {
    private final class Window {
        let binding: FMP4WriterBinding
        let relay: SegmentReportRelay
        let writer: SegmentedFMP4Writer
        var initialization: SealedMediaObject?
        var proof: EpochFormatProof?
        var timeline: SegmentTimelineValidator?
        var installed = false

        init(binding: FMP4WriterBinding, relay: SegmentReportRelay,
             writer: SegmentedFMP4Writer) {
            self.binding = binding
            self.relay = relay
            self.writer = writer
        }
    }

    private let lock = NSRecursiveLock()
    private let initialBinding: FMP4WriterBinding
    private var windows: [UInt64: Window] = [:]
    private var storedError: Error?
    private var candidate: HLSAudioCandidateRegistration?
    private var pendingLoopbackSession: LoopbackSessionToken?
    private var lastLogicalSequence: UInt64 = 0
    private var currentWindow: Window?
    private var probedInitializationBridgeFailures = false
    private(set) var store: SealedMediaStore?
    private(set) var declaration: HLSItemDeclaration?
    private(set) var publisher: HLSPublicationCoordinator?

    init(initialBinding: FMP4WriterBinding) {
        self.initialBinding = initialBinding
    }

    func register(binding: FMP4WriterBinding, relay: SegmentReportRelay,
                  writer: SegmentedFMP4Writer) {
        lock.withLock {
            precondition(windows[binding.writerIdentity.rawValue] == nil)
            windows[binding.writerIdentity.rawValue] = Window(
                binding: binding, relay: relay, writer: writer)
        }
    }

    func receive(_ object: SealedMediaObject, relay: SegmentReportRelay) {
        lock.withLock {
            guard storedError == nil,
                  let window = windows[object.binding.writerIdentity.rawValue],
                  window.relay === relay else {
                _ = relay.releaseForControl(object)
                return
            }
            do {
                switch object.kind {
                case .initialization:
                    guard window.initialization == nil else {
                        throw HLSPublicationFailure.identityMismatch
                    }
                    window.initialization = object
                    window.proof = try FinalFMP4Validator(
                        binding: window.binding, mediaType: .audio)
                        .validateInitialization(object)
                    if window.binding == initialBinding {
                        if let pendingLoopbackSession, publisher == nil {
                            try activateLocked(loopbackSession: pendingLoopbackSession)
                        }
                    }
                    if publisher != nil, window.binding != initialBinding {
                        try installSuccessor(window)
                    }
                case .media:
                    guard let publisher, let proof = window.proof, window.installed else {
                        throw HLSPublicationFailure.identityMismatch
                    }
                    let timeline = window.timeline ?? SegmentTimelineValidator(
                        proof: proof, firstLogicalSequence: object.logicalSequence)
                    window.timeline = timeline
                    let receipt = try timeline.validate(object, using: proof)
                    lastLogicalSequence = object.logicalSequence
                    let result = try publisher.offer(
                        object, receipt: receipt, relay: relay,
                        ticket: publisher.ticket,
                        now: Int64(object.logicalSequence + 1) * Task19.second)
                    if case .accepted = result {
                        _ = try publisher.publish(
                            ticket: publisher.ticket,
                            now: Int64(object.logicalSequence + 1) * Task19.second)
                    }
                }
            } catch {
                storedError = error
                _ = relay.releaseForControl(object)
            }
        }
    }

    func activate(loopbackSession: LoopbackSessionToken) throws {
        try lock.withLock {
            try throwIfFailedLocked()
            guard publisher == nil else { throw HLSPublicationFailure.identityMismatch }
            pendingLoopbackSession = loopbackSession
            if windows[initialBinding.writerIdentity.rawValue]?.initialization != nil {
                try activateLocked(loopbackSession: loopbackSession)
            }
        }
    }

    var hasVisiblePublication: Bool {
        lock.withLock { publisher?.visible != nil }
    }

    private func activateLocked(loopbackSession: LoopbackSessionToken) throws {
            guard publisher == nil,
                  let initial = windows[initialBinding.writerIdentity.rawValue],
                  let initialization = initial.initialization,
                  let proof = initial.proof,
                  let terminal = initial.writer.aacTerminalBinding,
                  let rendition = initial.writer.aacRenditionTerminalBinding else {
                throw HLSPublicationFailure.identityMismatch
            }
            let store = SealedMediaStore(
                loopbackSession: loopbackSession, itemGeneration: 19)
            var declaration = try Task19.declaration(audioOnly: true)
            declaration.token = loopbackSession.value
            let candidate = try store.registerAudioCandidate(
                initialization: initialization, proof: proof,
                declaration: declaration)
            let publisher = try HLSPublicationCoordinator(
                store: store,
                participants: [.init(
                    initialization: initialization, proof: proof,
                    relay: initial.relay, candidateTicket: candidate.ticket,
                    candidate: candidate, aacTerminalBinding: terminal,
                    aacRenditionBinding: rendition)],
                declaration: declaration,
                anchor: .init(mediaOrigin: .init(value: 10, timescale: 1),
                              utcMilliseconds: 1_788_912_000_000))
            initial.installed = true
            currentWindow = initial
            self.store = store
            self.declaration = declaration
            self.candidate = candidate
            self.publisher = publisher
            pendingLoopbackSession = nil
    }

    func finishPublication() throws {
        try lock.withLock {
            try throwIfFailedLocked()
            guard let publisher else { throw HLSPublicationFailure.identityMismatch }
            XCTAssertEqual(try publisher.publish(
                ticket: publisher.ticket,
                now: Int64(lastLogicalSequence + 2) * Task19.second,
                naturalEnd: true), .published)
            try throwIfFailedLocked()
        }
    }

    func throwIfFailed() throws { try lock.withLock { try throwIfFailedLocked() } }

    private func installSuccessor(_ window: Window) throws {
        guard let publisher, let candidate, let store, let previous = currentWindow,
              let predecessorInitialization = previous.initialization,
              let predecessorProof = previous.proof,
              let initialization = window.initialization,
              let proof = window.proof,
              let terminal = window.writer.aacTerminalBinding,
              let rendition = window.writer.aacRenditionTerminalBinding,
              let admission = window.writer.aacWriterWindowAdmission else {
            throw HLSPublicationFailure.identityMismatch
        }
        if !probedInitializationBridgeFailures {
            var crossLifecycleKey = HLSResourceKey(predecessorInitialization)
            crossLifecycleKey.itemGeneration += 1
            XCTAssertFalse(store.advanceAACWriterWindowInitialization(
                canonicalKey: crossLifecycleKey,
                predecessorInitialization: predecessorInitialization,
                predecessorProof: predecessorProof,
                successorInitialization: initialization,
                successorProof: proof, admission: admission,
                relay: window.relay, terminalBinding: terminal,
                renditionBinding: rendition),
                "跨lifecycle canonical key不能进入window init桥")
            XCTAssertFalse(store.advanceAACWriterWindowInitialization(
                canonicalKey: HLSResourceKey(predecessorInitialization),
                predecessorInitialization: initialization,
                predecessorProof: predecessorProof,
                successorInitialization: initialization,
                successorProof: proof, admission: admission,
                relay: window.relay, terminalBinding: terminal,
                renditionBinding: rendition),
                "错误predecessor init不能消耗或签发window init桥")
            probedInitializationBridgeFailures = true
        }
        _ = try publisher.advanceAACWriterWindow(
            .init(initialization: initialization, proof: proof,
                  relay: window.relay, candidateTicket: candidate.ticket,
                  candidate: candidate, aacTerminalBinding: terminal,
                  aacRenditionBinding: rendition,
                  aacWriterWindowAdmission: admission),
            admission: admission, ticket: publisher.ticket)
        window.installed = true
        currentWindow = window
    }

    private func throwIfFailedLocked() throws {
        if let storedError { throw storedError }
    }
}

final class Task22LongRenditionHarness: @unchecked Sendable {
    let encoder: AACRenditionEncoder
    let branch: AudioRenditionBranch
    let renditionBinding: AACRenditionTerminalBinding
    private let boundary: SegmentBoundaryCoordinator
    private let format: CMFormatDescription
    private let initialBinding: FMP4WriterBinding
    private let identityCounter = Task17LockedUInt64(32_100)
    private let sink: Task22LongPublicationSink
    private var pcmInputCount = 0

    var publisher: HLSPublicationCoordinator { sink.publisher! }
    var store: SealedMediaStore { sink.store! }
    var declaration: HLSItemDeclaration { sink.declaration! }
    var itemIdentity: AVPlayerItemInstanceIdentity {
        .init(outputLifecycleEpoch: initialBinding.outputLifecycleEpoch,
              itemGeneration: initialBinding.itemGeneration.rawValue)
    }

    static func make(outputLifecycleEpoch: OutputLifecycleEpoch? = nil) async throws -> Task22LongRenditionHarness {
        let calibration = try await AACPrimingCalibrator().calibrate(plan:
            AACCalibrationPlan.build([try AACRenditionRequest(
                layout: RenditionAudioLayout(labels: [.l, .r]),
                capabilityVersion: "task22-b-385-emissions")]))
        return try Task22LongRenditionHarness(
            encoder: XCTUnwrap(calibration.encoders.first), outputLifecycleEpoch: outputLifecycleEpoch)
    }

    private init(encoder: AACRenditionEncoder, outputLifecycleEpoch: OutputLifecycleEpoch?) throws {
        self.encoder = encoder
        format = try encoder.incrementalFormatDescription()
        boundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1)))
        let legacy = Task19.binding(id: 2, epoch: 1, writer: 32_000, item: 19)
        initialBinding = FMP4WriterBinding(outputLifecycleEpoch: outputLifecycleEpoch ?? legacy.outputLifecycleEpoch,
            itemGeneration: legacy.itemGeneration, mediaEpoch: legacy.mediaEpoch,
            publicationParticipantID: legacy.publicationParticipantID,
            renditionIdentity: legacy.renditionIdentity, writerIdentity: legacy.writerIdentity)
        sink = Task22LongPublicationSink(initialBinding: initialBinding)
        try boundary.registerAudioRendition(
            initialBinding.renditionIdentity,
            accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: CMTime(value: 10, timescale: 1))
        let first = try Self.makeWriter(
            binding: initialBinding, format: format, boundary: boundary,
            sink: sink, continuation: nil)
        try first.start(at: CMTime(value: 10, timescale: 1))
        let boundaryHolder = Task17BoundaryHolder(boundary)
        branch = AudioRenditionBranch(
            encoder: encoder, writer: first, coordinator: boundary,
            writerWindowFactory: { [weak sink, boundaryHolder, format, initialBinding,
                                    identityCounter] continuation in
                guard let sink else { throw AACRenditionFailure.cancelled }
                let binding = Task17Fixtures.rolloverBinding(
                    from: initialBinding,
                    writerIdentity: .init(rawValue: identityCounter.take()))
                return try Self.makeWriter(
                    binding: binding, format: format, boundary: boundaryHolder.value,
                    sink: sink, continuation: continuation)
            })
        renditionBinding = branch.renditionTerminalBinding
    }

    func startPublication(loopbackSession: LoopbackSessionToken) async throws
        -> LoopbackPreparedPublication {
        // server 构造闭包必须返回一个已发布的真实 prefix；继续使用同一 branch，
        // 不提前 EOS，也不构造诊断 snapshot。
        // factory 先签发真实 session；首个 init callback 在同一 sink 内创建 owner，
        // 后续 media 因而直接进入 publisher，不在 relay 外缓存 ownership。
        try sink.activate(loopbackSession: loopbackSession)
        for _ in 0..<1_000 where !sink.hasVisiblePublication {
            try await pumpPrefixPCM()
        }
        return LoopbackPreparedPublication(
            store: try XCTUnwrap(sink.store),
            declaration: try XCTUnwrap(sink.declaration),
            snapshot: try XCTUnwrap(sink.publisher?.visible))
    }

    func finishStream(
        totalPCMInputs: Int,
        onPublication: (HLSPublishedSnapshot) async throws -> Void = { _ in }
    ) async throws -> AACEncoderFinalReceipt {
        var observedPublication = publisher.visible?.publicationSequence
        while pcmInputCount < totalPCMInputs {
            try await pumpPCM()
            if let snapshot = publisher.visible,
               snapshot.publicationSequence != observedPublication {
                observedPublication = snapshot.publicationSequence
                try await onPublication(snapshot)
            }
        }
        var terminal = try await branch.pumpAwaitingWriter(.endOfStream)
        if terminal.waitingForWriter {
            let retried = try await branch.retryPendingAcrossWriterWindowAwaitingWriter()
            terminal = try XCTUnwrap(retried)
        }
        if let snapshot = publisher.visible,
           snapshot.publicationSequence != observedPublication {
            try await onPublication(snapshot)
        }
        try sink.throwIfFailed()
        return try XCTUnwrap(terminal.finalReceipt)
    }

    func finishPublication() throws { try sink.finishPublication() }
    private func pumpPCM() async throws {
        let batch = pcmInputCount
        let samples = (0..<(1_024 * 2)).map {
            sin(Float(batch * 2_048 + $0) * 0.002875) * 0.25
        }
        var result = try await branch.pumpAwaitingWriter(.pcm(samples))
        XCTAssertFalse(result.waitingForEncoderBudget)
        if result.waitingForWriter {
            let retried = try await branch.retryPendingAcrossWriterWindowAwaitingWriter()
            result = try XCTUnwrap(retried)
        }
        XCTAssertFalse(result.waitingForWriter)
        pcmInputCount += 1
        try sink.throwIfFailed()
    }

    private func pumpPrefixPCM() async throws {
        let batch = pcmInputCount
        let samples = (0..<(1_024 * 2)).map {
            sin(Float(batch * 2_048 + $0) * 0.002875) * 0.25
        }
        var result = try await branch.pumpAwaitingWriter(.pcm(samples))
        guard !result.waitingForEncoderBudget else {
            throw AACRenditionFailure.capacityExceeded
        }
        if result.waitingForWriter {
            let retried = try await branch.retryPendingAcrossWriterWindowAwaitingWriter()
            result = try XCTUnwrap(retried)
        }
        pcmInputCount += 1
        try sink.throwIfFailed()
    }

    private static func makeWriter(
        binding: FMP4WriterBinding, format: CMFormatDescription,
        boundary: SegmentBoundaryCoordinator, sink: Task22LongPublicationSink,
        continuation: AACWriterWindowContinuation?
    ) throws -> SegmentedFMP4Writer {
        let holder = Task17RelayHolder()
        let relay = SegmentReportRelay(
            binding: binding, limits: .audio, capacity: 8,
            objectSink: { [weak sink] object in
                guard let relay = holder.relay else { return }
                sink?.receive(object, relay: relay)
            })
        holder.relay = relay
        let writer = try SegmentedFMP4Writer(
            binding: binding, trackKind: .aac, sourceFormatHint: format,
            boundarySession: boundary.session,
            compressedFormatConfiguration: nil, relay: relay,
            systemFactory: AVAssetSegmentedFMP4SystemWriterFactory(),
            aacContinuation: continuation)
        sink.register(binding: binding, relay: relay, writer: writer)
        return writer
    }
}

final class Task17LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.withLock { storage } }
    func setTrue() { lock.withLock { storage = true } }
}

final class Task17LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0
    var value: Int { lock.withLock { storedValue } }
    func increment() { lock.withLock { storedValue += 1 } }
}

final class Task22AttemptIdentityCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ObjectIdentifier] = []
    var values: [ObjectIdentifier] { lock.withLock { storage } }
    func append(_ value: ObjectIdentifier) { lock.withLock { storage.append(value) } }
}

final class Task17LockedUInt64: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64
    init(_ value: UInt64) { self.value = value }
    func take() -> UInt64 { lock.withLock { defer { value += 1 }; return value } }
}

final class Task17BoundaryHolder: @unchecked Sendable {
    let value: SegmentBoundaryCoordinator
    init(_ value: SegmentBoundaryCoordinator) { self.value = value }
}

final class Task17RelayHolder: @unchecked Sendable {
    weak var relay: SegmentReportRelay?
}

final class Task17ObjectCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storedObjects: [SealedMediaObject] = []
    var objects: [SealedMediaObject] { lock.withLock { storedObjects } }
    func append(_ object: SealedMediaObject) { lock.withLock { storedObjects.append(object) } }
}

final class Task22TransferReleaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private let received = DispatchSemaphore(value: 0)
    private weak var relay: SegmentReportRelay?
    private var objects: [SealedMediaObject] = []

    func install(relay: SegmentReportRelay) {
        lock.withLock { self.relay = relay }
    }

    func receive(_ object: SealedMediaObject) {
        lock.withLock { objects.append(object) }
        received.signal()
    }

    func waitForObjectCount(_ count: Int) -> Bool {
        for _ in 0..<count where received.wait(timeout: .now() + 5) != .success {
            return false
        }
        return true
    }

    func releaseAll() {
        let pair = lock.withLock { () -> (SegmentReportRelay?, [SealedMediaObject]) in
            defer { objects.removeAll(keepingCapacity: false) }
            return (relay, objects)
        }
        guard let relay = pair.0 else { return }
        for object in pair.1 { _ = relay.releaseForControl(object) }
    }
}

final class Task17DeferredPublicationScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable () -> Void)?

    func schedule(_ body: @escaping @Sendable () -> Void) {
        lock.withLock { self.body = body }
    }

    func runTwice() {
        let value = lock.withLock { body }
        value?()
        value?()
    }
}

final class Task17ReentrantPublicationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let published = DispatchSemaphore(value: 0)
    weak var writer: SegmentedFMP4Writer?
    private var storedReceipt: SegmentedFMP4WriterTerminalReceipt?

    var receipt: SegmentedFMP4WriterTerminalReceipt? { lock.withLock { storedReceipt } }

    func receive(_ object: SealedMediaObject) {
        guard object.kind == .media, let writer else { return }
        let value = writer.cancel()
        lock.withLock { storedReceipt = value }
        published.signal()
    }

    func wait(timeout: DispatchTime) -> DispatchTimeoutResult { published.wait(timeout: timeout) }
}

final class Task17LockedResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Result<AACEffectiveEndpointReceipt, Error>] = []

    var successCount: Int {
        lock.withLock {
            values.reduce(into: 0) { count, value in
                if case .success = value { count += 1 }
            }
        }
    }

    var firstSuccess: AACEffectiveEndpointReceipt? {
        lock.withLock { values.compactMap { try? $0.get() }.first }
    }

    func append(_ value: Result<AACEffectiveEndpointReceipt, Error>) {
        lock.withLock { values.append(value) }
    }
}

enum Task17SystemFailurePoint: Equatable {
    case start
    case readiness
    case append
    case flush
    case finish
}

/// Exercises the exact native adapter call gate without replacing writer tickets or ownership.
final class Task17NativeCallHarness: @unchecked Sendable {
    let calls = SegmentedFMP4NativeWriterCalls()
    private let lock = NSLock()
    private var recorded: [String] = []
    private var recordedInstants: [ContinuousClock.Instant] = []
    var events: [String] { lock.withLock { recorded } }
    var instants: [ContinuousClock.Instant] { lock.withLock { recordedInstants } }
    func record(_ event: String) {
        lock.withLock { recorded.append(event); recordedInstants.append(.now) }
    }
}

enum Task17SystemCall: Equatable {
    case start
    case append
    case flush
    case markFinished
    case finish
    case cancel
}

/// Forwards unchanged to AVFoundation and records only weak ownership. The
/// bounded three-window scenario must release both its wrappers and adapters.
final class Task17ObservedNativeSystemWriterFactory: SegmentedFMP4SystemWriterFactory, @unchecked Sendable {
    private final class Owners {
        weak var adapter: (any SegmentedFMP4SystemWriting)?
        weak var writer: (any SegmentedFMP4SystemCallbackSink)?
        init(adapter: any SegmentedFMP4SystemWriting, writer: any SegmentedFMP4SystemCallbackSink) {
            self.adapter = adapter; self.writer = writer
        }
    }
    private let native: AVAssetSegmentedFMP4SystemWriterFactory
    private let lock = NSLock()
    private var owners: [Owners] = []

    init(acceptanceProbe: HLSWriterAcceptanceProbe) {
        native = AVAssetSegmentedFMP4SystemWriterFactory(acceptanceProbe: acceptanceProbe)
    }

    var liveOwnerCount: Int {
        lock.withLock {
            owners.reduce(0) { $0 + ($1.adapter == nil ? 0 : 1) + ($1.writer == nil ? 0 : 1) }
        }
    }

    func makeWriter(
        configuration: SegmentedFMP4SystemConfiguration,
        sourceFormatHint: CMFormatDescription,
        callbackSink: any SegmentedFMP4SystemCallbackSink
    ) throws -> any SegmentedFMP4SystemWriting {
        let writer = try native.makeWriter(configuration: configuration,
            sourceFormatHint: sourceFormatHint, callbackSink: callbackSink)
        lock.withLock { owners.append(Owners(adapter: writer, writer: callbackSink)) }
        return writer
    }
}

final class Task17WeakCallbackSink: @unchecked Sendable {
    weak var value: (any SegmentedFMP4SystemCallbackSink)?
    init(_ value: any SegmentedFMP4SystemCallbackSink) { self.value = value }
}

final class Task17WeakSystemWriter: @unchecked Sendable {
    weak var value: Task17FakeSystemWriter?
    init(_ value: Task17FakeSystemWriter) { self.value = value }
}

/// 预算测试通过真实 encoder 初始化流程签发合同，只替换 native VT 系统接口。
final class Task17EncodedBudgetFixture {
    let encoder: VTVideoEncoder
    let boundary: SegmentBoundaryCoordinator
    let format: CMFormatDescription
    let input: VideoEncodingInputFormatSignature
    let frameRate: Int32

    init(format: CMFormatDescription? = nil, frameRate: Int32 = 50,
         boundarySeconds: Int64 = 2, firstTwoSecondsByteCount: UInt64 = 0) throws {
        self.format = try format ?? Task17Fixtures.realH264Sample().format
        self.frameRate = frameRate
        let dimensions = CMVideoFormatDescriptionGetDimensions(self.format)
        input = VideoEncodingInputFormatSignature(
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: dimensions.width, height: dimensions.height, bitDepth: 8, range: .video,
            primaries: .bt709, transfer: .bt709, matrix: .bt709, cleanAperture: nil,
            sampleAspectRatio: MediaRational(num: 1, den: 1),
            chromaLocation: .init(topField: "Left", bottomField: "Left"),
            masteringDisplayColorVolume: nil, contentLightLevelInfo: nil)
        encoder = try VTVideoEncoder(configuration: .init(generation: .init(rawValue: 1),
            inputFormat: input, frameRate: XCTUnwrap(MediaRational(num: frameRate, den: 1)),
            bitrate: VTVideoBitratePolicy.freeze(firstTwoSecondsByteCount: firstTwoSecondsByteCount,
                width: dimensions.width, height: dimensions.height, bitDepth: 8, dynamicRange: .sdr),
            maximumPendingFrameCount: 8), api: Task17BudgetVTAPI(),
            workQueue: DispatchQueue(label: "org.vplayer.tests.encoded-budget"))
        boundary = try SegmentBoundaryCoordinator(mode: .audioVideo(epochStart: .zero,
            videoMode: .passthrough, minimumPassthroughInterval: CMTime(value: boundarySeconds, timescale: 1),
            maximumPassthroughInterval: CMTime(value: boundarySeconds, timescale: 1)))
    }

    func makeWriter(seed: UInt64, factory: Task17FakeSystemWriterFactory) throws -> SegmentedFMP4Writer {
        try Task17Fixtures.makeWriter(seed: seed, kind: .video, sourceFormatHint: format,
            boundary: boundary, encodedVideoEnvelope: encoder.writerEnvelope,
            factory: factory, ownershipLimits: nil, releaseTransfersImmediately: true)
    }

    func output(frame: Int, payload: Int, duration: CMTime? = nil) throws -> HLSVideoEncodedOutput {
        let sample = try Task17Fixtures.sampleBuffer(format: format, payload: Data(repeating: 0x65, count: payload),
            presentationTimeStamp: CMTime(value: Int64(frame), timescale: frameRate),
            duration: duration ?? CMTime(value: 1, timescale: frameRate))
        try Task17Fixtures.setVideoNotSync(sample, frame % (Int(frameRate) * 2) != 0)
        return output(sample: sample, identity: UInt64(frame + 1))
    }

    func output(sample: CMSampleBuffer, identity: UInt64) -> HLSVideoEncodedOutput {
        let identity = VideoEncodingFrameIdentity(generation: .init(rawValue: 1),
            accessUnitID: identity, sequenceNumber: identity)
        return HLSVideoEncodedOutput(sourceIdentity: identity, sampleBuffer: sample,
            presentationOrigin: .raw, inputFormatSignature: input,
            hardwareProof: .init(sessionID: .init(rawValue: 1_001), generation: .init(rawValue: 1),
                firstOutputIdentity: identity, profile: .h264High), writerEnvelope: encoder.writerEnvelope)
    }
}

final class Task17BudgetVTAPI: VTCompressionAPI, @unchecked Sendable {
    private final class Session: VTCompressionSessionHandle, Sendable {
        let id = VTCompressionSessionID(rawValue: 1_001)
    }
    func createSession(configuration: VTCompressionSessionCreationConfiguration)
        -> (status: OSStatus, session: (any VTCompressionSessionHandle)?) { (noErr, Session()) }
    func setProperty(_ session: any VTCompressionSessionHandle, key: String,
                     value: VTCompressionPropertyValue) -> OSStatus { noErr }
    func copyProperty(_ session: any VTCompressionSessionHandle, key: String) -> VTCompressionPropertyCopyResult {
        .init(status: noErr, value: .boolean(true))
    }
    func prepare(_ session: any VTCompressionSessionHandle) -> OSStatus { noErr }
    func encode(_ session: any VTCompressionSessionHandle, frame: VideoEncodingFrame, forceKeyFrame: Bool,
                output: @escaping @Sendable (VTCompressionOutput) -> Void) -> VTCompressionSubmissionResult {
        .init(status: kVTParameterErr, infoFlags: [])
    }
    func completeFrames(_ session: any VTCompressionSessionHandle) -> OSStatus { noErr }
    func invalidate(_ session: any VTCompressionSessionHandle) {}
}

#if DEBUG
/// Give failed notification regressions a bounded failure rather than a frozen manual-clock task.
func task17AwaitVideoCapacityResult<Value: Sendable>(
    _ task: Task<Value, Error>, completed: Task17LockedBool, clock: ManualPlaybackClock,
    file: StaticString = #filePath, line: UInt = #line
) async throws -> Value {
    let limit = Date().addingTimeInterval(2)
    while !completed.value && Date() < limit { await Task.yield() }
    XCTAssertTrue(completed.value, "The pending operation did not resume after native credit release", file: file, line: line)
    if !completed.value { clock.set(5_000_000_000); task.cancel() }
    return try await task.value
}

/// Real predecessor drain and native aliases; only the successor append endpoint is fake.
final class Task17VideoCapacityHarness: @unchecked Sendable {
    enum Mode: UInt64, CaseIterable { case remux, encoded }
    let boundary: SegmentBoundaryCoordinator
    let writer: SegmentedFMP4Writer
    let successorFactory: Task17FakeSystemWriterFactory
    let native: Task17FakeSystemWriter
    let predecessor: TestWeakReference<SegmentedFMP4Writer>
    let aliases: Task17RetainedNativeInputAliases
    let lastAliases: Task17RetainedNativeInputAliases
    let wakeup: WriterCapacityWakeup
    let clock: ManualPlaybackClock
    let pending: HLSVideoRemuxSubmission?
    let attempt: HLSVideoRemuxWriterAttempt?
    let encodedOutput: HLSVideoEncodedOutput?
    let payload: Data

    private init(boundary: SegmentBoundaryCoordinator, writer: SegmentedFMP4Writer,
                 successorFactory: Task17FakeSystemWriterFactory,
                 predecessor: TestWeakReference<SegmentedFMP4Writer>,
                 aliases: Task17RetainedNativeInputAliases, lastAliases: Task17RetainedNativeInputAliases,
                 wakeup: WriterCapacityWakeup, clock: ManualPlaybackClock,
                 pending: HLSVideoRemuxSubmission?, attempt: HLSVideoRemuxWriterAttempt?,
                 encodedOutput: HLSVideoEncodedOutput?, payload: Data) throws {
        self.boundary = boundary; self.writer = writer; self.successorFactory = successorFactory
        native = try XCTUnwrap(successorFactory.lastWriter)
        self.predecessor = predecessor; self.aliases = aliases; self.lastAliases = lastAliases
        self.wakeup = wakeup; self.clock = clock; self.pending = pending; self.attempt = attempt
        self.encodedOutput = encodedOutput; self.payload = payload
    }

    static func make(mode: Mode, seed: UInt64, predecessorCapacity: Int = 4,
                     pendingPayloadByteCount: Int? = nil) async throws -> Task17VideoCapacityHarness {
        precondition(predecessorCapacity >= 2)
        // Every predecessor is a valid native writer: its rollover threshold
        // must be strictly below capacity. The capacity-two negative fixture
        // therefore finishes after one input; normal recovery still retains two.
        let predecessorInputCount = min(2, predecessorCapacity - 1)
        let seconds = 10...(10 + predecessorInputCount)
        let nativeVideo = try Task17NativeRetentionFixtures.h264()
        let naturalPayloadCount = nativeVideo.idr.count + 4
        let fixture = try Task17Fixtures.remuxFixture(codec: .h264, sampleEntry: .avc1, seed: seed,
            frames: seconds.map { .init(pts: Int64($0), dts: Int64($0), isIDR: true) },
            frameDuration: CMTime(value: 1, timescale: 1), frameTimestampTimescale: 1,
            parameterSetsOverride: nativeVideo.parameterSets, idrOverride: nativeVideo.idr,
            payloadByteCounts: pendingPayloadByteCount.map {
                Array(repeating: naturalPayloadCount, count: predecessorInputCount) + [$0]
            },
            minimumPassthroughInterval: CMTime(value: 1, timescale: 1),
            maximumPassthroughInterval: CMTime(value: 1, timescale: 1))
        var nalLength = UInt32(nativeVideo.idr.count).bigEndian
        let payload = withUnsafeBytes(of: &nalLength) { Data($0) } + nativeVideo.idr
        let encoded = mode == .encoded
            ? try Task17EncodedBudgetFixture(format: fixture.builder.formatDescription, frameRate: 1) : nil
        let outputs: [HLSVideoEncodedOutput] = try seconds.map { second in
            let sample = try Task17Fixtures.sampleBuffer(format: fixture.builder.formatDescription,
                payload: payload, presentationTimeStamp: CMTime(value: Int64(second), timescale: 1),
                duration: CMTime(value: 1, timescale: 1))
            if let encoded { return encoded.output(sample: sample, identity: UInt64(second)) }
            return Task17Fixtures.videoOutput(fixture: .init(format: fixture.builder.formatDescription, sample: sample),
                generation: 1, accessUnitID: UInt64(second), sequenceNumber: UInt64(second))
        }
        let clock = ManualPlaybackClock(0)
        let wakeup = try WriterCapacityWakeup.make(clock: clock)
        let aliases = Task17RetainedNativeInputAliases(capacity: predecessorInputCount)
        let lastAliases = Task17RetainedNativeInputAliases(capacity: predecessorInputCount)
        var first: SegmentedFMP4Writer? = try Task17Fixtures.makeWriter(seed: seed, kind: .video,
            writerBinding: fixture.binding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, encodedVideoEnvelope: encoded?.encoder.writerEnvelope,
            ownershipLimits: .init(rolloverThreshold: predecessorInputCount, hardCapacity: predecessorCapacity),
            releaseTransfersImmediately: true)
        let predecessor = TestWeakReference(first)
        try first!.installVideoCapacityWakeup(wakeup)
        try first!.observeNativeInputAliasesForTesting { block in
            aliases.retainReference(to: block); lastAliases.retainReference(to: block)
        }
        try first!.start(at: CMTime(value: 10, timescale: 1))
        for index in 0..<predecessorInputCount {
            if mode == .remux {
                let input = try fixture.builder.makeSubmission(for: fixture.timed[index], admission: fixture.admissions[index])
                try await first!.appendRemuxVideoAwaitingReadiness(input,
                    ticket: fixture.boundary.issueRemuxVideoAppend(for: input, writerBinding: first!.binding))
            } else {
                try await first!.appendVideoAwaitingReadiness(outputs[index],
                    ticket: fixture.boundary.issueVideoAppend(for: outputs[index], writerBinding: first!.binding))
            }
        }
        let pending = mode == .remux
            ? try fixture.builder.makeSubmission(for: fixture.timed[predecessorInputCount],
                admission: fixture.admissions[predecessorInputCount]) : nil
        do {
            if let pending {
                try await first!.appendRemuxVideoAwaitingReadiness(pending,
                    ticket: fixture.boundary.issueRemuxVideoAppend(for: pending, writerBinding: first!.binding))
            } else {
                try await first!.appendVideoAwaitingReadiness(outputs[predecessorInputCount],
                    ticket: fixture.boundary.issueVideoAppend(for: outputs[predecessorInputCount], writerBinding: first!.binding))
            }
            XCTFail("Expected a genuine predecessor rollover")
            throw SegmentedFMP4WriterFailure.illegalState
        } catch SegmentedFMP4WriterFailure.rolloverRequired {}
        let continuation = try await first!.finishWriterWindow()
        XCTAssertEqual(first!.terminalReceipt?.terminalReason, .finished)
        XCTAssertEqual(first!.terminalReceipt?.inputCount, predecessorInputCount)
        first = nil
        XCTAssertNil(predecessor.value)
        XCTAssertEqual(aliases.count, predecessorInputCount)
        XCTAssertEqual(lastAliases.count, predecessorInputCount)
        let binding = Task17Fixtures.rolloverBinding(from: fixture.binding, writerIdentity: .init(rawValue: seed + 100))
        let factory = Task17FakeSystemWriterFactory()
        if mode == .encoded {
            let foreign = try Task17EncodedBudgetFixture(format: fixture.builder.formatDescription, frameRate: 1)
            XCTAssertThrowsError(try Task17Fixtures.makeWriter(seed: seed + 100, kind: .video,
                writerBinding: binding, sourceFormatHint: fixture.builder.formatDescription,
                boundary: fixture.boundary, encodedVideoEnvelope: foreign.encoder.writerEnvelope,
                factory: factory, ownershipLimits: nil, writerWindowContinuation: continuation,
                releaseTransfersImmediately: true)) {
                XCTAssertEqual($0 as? SegmentedFMP4WriterFailure, .invalidSystemConfiguration)
            }
            XCTAssertTrue(factory.configurations.isEmpty)
        }
        let writer = try Task17Fixtures.makeWriter(seed: seed + 100, kind: .video,
            writerBinding: binding, sourceFormatHint: fixture.builder.formatDescription,
            boundary: fixture.boundary, factory: factory, ownershipLimits: nil,
            writerWindowContinuation: continuation, releaseTransfersImmediately: true)
        try writer.installVideoCapacityWakeup(wakeup)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        let attempt = try pending?.claimWriterAttempt(binding: binding,
            admission: XCTUnwrap(writer.writerWindowAdmission))
        XCTAssertEqual(writer.usage.liveInputCount, predecessorInputCount)
        return try .init(boundary: fixture.boundary, writer: writer, successorFactory: factory,
            predecessor: predecessor, aliases: aliases, lastAliases: lastAliases, wakeup: wakeup, clock: clock,
            pending: pending, attempt: attempt,
            encodedOutput: mode == .encoded ? outputs[predecessorInputCount] : nil, payload: payload)
    }

    func appendPending() async throws {
        if let attempt {
            try await writer.appendRemuxVideoAwaitingPredecessorCapacity(attempt, boundary: boundary, wakeup: wakeup)
        } else {
            try await writer.appendVideoAwaitingPredecessorCapacity(
                XCTUnwrap(encodedOutput), boundary: boundary, wakeup: wakeup)
        }
    }

    func appendPendingWithoutCapacityWait() async throws {
        let completed = Task17LockedBool()
        let task = Task {
            defer { completed.setTrue() }
            try await self.appendPending()
        }
        let limit = Date().addingTimeInterval(2)
        while !completed.value && !wakeup.isWaitingForTesting && Date() < limit { await Task.yield() }
        XCTAssertFalse(wakeup.isWaitingForTesting, "Permanent refusal must not enter a release-driven retry")
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
        if !completed.value { task.cancel() }
        try await task.value
    }

    func awaitCapacityWait() async {
        let limit = Date().addingTimeInterval(2)
        while !(wakeup.isWaitingForTesting && clock.hasScheduledDeadlineTimer) && Date() < limit {
            await Task.yield()
        }
        XCTAssertTrue(wakeup.isWaitingForTesting)
        XCTAssertTrue(clock.hasScheduledDeadlineTimer)
    }

    func close() {
        wakeup.cancel(); _ = writer.cancel(); aliases.releaseAll(); lastAliases.releaseAll()
    }
}

enum Task17NativeRetentionFixtures {
    static func largeH264Samples(count: Int) async throws -> (parameterSets: [Data], samples: [[Data]]) {
        let asset = AVURLAsset(url: try FixtureLoader.url("Video/homepod-large-idr-h264-1080p30-aac44100.mp4"))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        guard reader.canAdd(output) else { throw SegmentedFMP4WriterFailure.invalidSystemConfiguration }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        var parameterSets: [Data] = []
        var samples: [[Data]] = []
        var cursor = HLSFixtureVideoReaderCursor(kind: .compressed)
        while samples.count < count {
            let next = try await provider.next()
            let ready = try XCTUnwrap(next, "Expected \(count) media samples, read \(cursor.mediaSamples)")
            guard try cursor.consumesMedia(ready) else { continue }
            let sample = try makeOwnedReaderFixtureSample(copying: ready)
            if parameterSets.isEmpty {
                let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
                var parameterCount = 0, headerLength: Int32 = 0
                for index in 0..<2 {
                    var pointer: UnsafePointer<UInt8>?, length = 0
                    try Task17Fixtures.check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
                        parameterSetIndex: index, parameterSetPointerOut: &pointer,
                        parameterSetSizeOut: &length, parameterSetCountOut: &parameterCount,
                        nalUnitHeaderLengthOut: &headerLength))
                    parameterSets.append(Data(bytes: try XCTUnwrap(pointer), count: length))
                }
                XCTAssertEqual(parameterCount, 2)
                XCTAssertEqual(headerLength, 4)
            }
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var bytes = Data(count: CMBlockBufferGetDataLength(block))
            let status = bytes.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count,
                    destination: $0.baseAddress!)
            }
            try Task17Fixtures.check(status)
            samples.append(try Task17Fixtures.lengthPrefixedNALUnits(bytes))
        }
        XCTAssertEqual(cursor.mediaSamples, count)
        print("LARGE_IDR_ROLLOVER_READER frames=\(cursor.mediaSamples) markers=\(cursor.skippedMarkers)")
        XCTAssertGreaterThan(try XCTUnwrap(samples.first).reduce(0) { $0 + $1.count + 4 }, 600_000)
        return (parameterSets, samples)
    }

    static func h264() throws -> (parameterSets: [Data], idr: Data) {
        let bytes = try FixtureLoader.data("Video/h264-yuv420p-one-frame.h264")
        let scan = try AnnexBScanner.scan(bytes, codec: .h264)
        XCTAssertEqual(scan.randomAccessKind, .h264IDR)
        var offset = 0
        var idr: Data?
        while offset + 4 <= scan.lengthPrefixedData.count {
            let size = scan.lengthPrefixedData[offset..<(offset + 4)]
                .reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard size > 0, size <= scan.lengthPrefixedData.count - offset else {
                throw SegmentedFMP4WriterFailure.sourceFormatMismatch
            }
            let nal = scan.lengthPrefixedData.subdata(in: offset..<(offset + size))
            if nal[0] & 0x1F == 5 { idr = nal }
            offset += size
        }
        XCTAssertEqual(offset, scan.lengthPrefixedData.count)
        return (scan.parameterSets, try XCTUnwrap(idr))
    }

    static func ac3Frame() async throws -> Data {
        let asset = AVURLAsset(url: try FixtureLoader.url("ac3-48k-5point1.mov"))
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        guard reader.canAdd(output) else { throw SegmentedFMP4WriterFailure.invalidSystemConfiguration }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        let next = try await provider.next()
        let sample = try makeOwnedReaderFixtureSample(copying: XCTUnwrap(next))
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        let size = CMSampleBufferGetSampleSize(sample, at: 0)
        guard size > 0, size <= CMBlockBufferGetDataLength(block) else {
            throw SegmentedFMP4WriterFailure.sourceFormatMismatch
        }
        var bytes = Data(count: size)
        let status = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
        }
        try Task17Fixtures.check(status)
        let inspection = try AC3FrameInspector.inspect(bytes)
        XCTAssertEqual(inspection.sampleRate, 48_000)
        XCTAssertEqual(inspection.channelCount, 6)
        return bytes
    }

    static func eac3Frames() throws -> [Data] {
        let bytes = try FixtureLoader.data("eac3-main-6x1block-5.1.eac3")
        var offset = 0
        var frames: [Data] = []
        while frames.count < 6 {
            guard offset + 4 <= bytes.count, bytes[offset] == 0x0B, bytes[offset + 1] == 0x77 else {
                throw SegmentedFMP4WriterFailure.sourceFormatMismatch
            }
            let size = 2 * ((((Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])) & 0x07FF) + 1)
            guard size <= bytes.count - offset else { throw SegmentedFMP4WriterFailure.sourceFormatMismatch }
            let frame = bytes.subdata(in: offset..<(offset + size))
            let inspection = try EAC3FrameInspector.inspect(frame)
            XCTAssertEqual(inspection.sampleRate, 48_000)
            XCTAssertEqual(inspection.channelCount, 6)
            XCTAssertEqual(inspection.blockCount, 1)
            XCTAssertEqual(inspection.convsync, frames.isEmpty)
            frames.append(frame)
            offset += size
        }
        return frames
    }

    static func audioFormat(for unit: CompressedAudioAccessUnit) throws -> CMFormatDescription {
        try AudioFormatDescriptionBuilder.make(SystemCompressedAudioFormat(
            profileID: unit.codec == .ac3 ? .ac3 : .eac3, codec: unit.codec,
            formatID: unit.codec == .ac3 ? kAudioFormatAC3 : kAudioFormatEnhancedAC3,
            sampleRate: 48_000, channelCount: 6, framesPerPacket: 1_536,
            layout: .tag(kAudioChannelLayoutTag_MPEG_5_1_A,
                equivalentBitmap: AudioChannelBitmap(rawValue: 0x3F)),
            magicCookie: unit.formatConfiguration.serializedBox)).description
    }
}
#endif

#if DEBUG
/// Holds bounded references to the actual paid native input blocks. No sample,
/// writer, callback context, continuation or publication receipt is retained.
final class Task17RetainedNativeInputAliases: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var aliases: [CMBlockBuffer] = []
    init(capacity: Int) { self.capacity = capacity }
    var count: Int { lock.withLock { aliases.count } }

    func retainReference(to block: CMBlockBuffer) {
        lock.withLock {
            guard aliases.count < capacity else {
                XCTFail("native input observation exceeded its fixture bound")
                return
            }
            var alias: CMBlockBuffer?
            let status = CMBlockBufferCreateWithBufferReference(allocator: kCFAllocatorDefault,
                referenceBuffer: block, offsetToData: 0, dataLength: CMBlockBufferGetDataLength(block),
                flags: 0, blockBufferOut: &alias)
            XCTAssertEqual(status, noErr)
            guard status == noErr, let alias else {
                XCTFail("could not retain an actual native input reference")
                return
            }
            aliases.append(alias)
        }
    }

    func releaseAll() { lock.withLock { aliases.removeAll() } }
}
#endif

final class Task17BoundaryRegistry: @unchecked Sendable {
    static let shared = Task17BoundaryRegistry()
    private let lock = NSLock()
    private var values: [FMP4WriterIdentity: SegmentBoundaryCoordinator] = [:]

    func install(_ boundary: SegmentBoundaryCoordinator, for writer: FMP4WriterIdentity) {
        lock.withLock { values[writer] = boundary }
    }

    func boundary(for writer: FMP4WriterIdentity) -> SegmentBoundaryCoordinator? {
        lock.withLock { values[writer] }
    }
}

final class Task17ForeignSystemWriterIdentity: @unchecked Sendable {
    static let shared = Task17ForeignSystemWriterIdentity()
    private init() {}
}

final class Task17NativeFragmentCollector: SegmentedFMP4SystemCallbackSink, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Data] = []
    var media: [Data] { lock.withLock { storage } }

    func receiveSystemSegment(writerObjectIdentity: ObjectIdentifier, bytes: Data,
                              type: AVAssetSegmentType, report: SegmentedFMP4SystemReportEvidence) {
        guard type == .separable else { return }
        lock.withLock { storage.append(bytes) }
    }
}

/// Records only configuration; the real adapter still owns its callback identity.
final class Task17RecordingNativeSystemWriterFactory:
    SegmentedFMP4SystemWriterFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SegmentedFMP4SystemConfiguration] = []
    var configurations: [SegmentedFMP4SystemConfiguration] { lock.withLock { storage } }

    func makeWriter(configuration: SegmentedFMP4SystemConfiguration,
                    sourceFormatHint: CMFormatDescription,
                    callbackSink: any SegmentedFMP4SystemCallbackSink) throws
        -> any SegmentedFMP4SystemWriting {
        lock.withLock { storage.append(configuration) }
        return try AVAssetSegmentedFMP4SystemWriterFactory().makeWriter(
            configuration: configuration, sourceFormatHint: sourceFormatHint,
            callbackSink: callbackSink)
    }
}

final class Task17FakeSystemWriterFactory: SegmentedFMP4SystemWriterFactory, @unchecked Sendable {
    private let lock = NSLock()
    private let failurePoint: Task17SystemFailurePoint?
    private let defersFinish: Bool
    private let defersMediaCallback: Bool
    private let defersInitializationCallback: Bool
    private let blocksAppend: Bool
    private let blocksCancel: Bool
    private let rejectAppendOrdinal: Int?
    private let mediaPayloadByteCount: Int?
    private let mediaWrittenStart: CMTime?
    private let diagnosticError: NSError?
    private var storedConfigurations: [SegmentedFMP4SystemConfiguration] = []
    private var storedWriters: [Task17WeakSystemWriter] = []
    private var storedSinks: [Task17WeakCallbackSink] = []

    init(
        failurePoint: Task17SystemFailurePoint? = nil,
        defersFinish: Bool = false,
        defersMediaCallback: Bool = false,
        defersInitializationCallback: Bool = false,
        blocksAppend: Bool = false,
        blocksCancel: Bool = false,
        rejectAppendOrdinal: Int? = nil,
        mediaPayloadByteCount: Int? = nil,
        mediaWrittenStart: CMTime? = nil,
        diagnosticError: NSError? = nil
    ) {
        self.failurePoint = failurePoint
        self.defersFinish = defersFinish
        self.defersMediaCallback = defersMediaCallback
        self.defersInitializationCallback = defersInitializationCallback
        self.blocksAppend = blocksAppend
        self.blocksCancel = blocksCancel
        self.rejectAppendOrdinal = rejectAppendOrdinal
        self.mediaPayloadByteCount = mediaPayloadByteCount
        self.mediaWrittenStart = mediaWrittenStart
        self.diagnosticError = diagnosticError
    }

    var configurations: [SegmentedFMP4SystemConfiguration] {
        lock.withLock { storedConfigurations }
    }

    var systemWriterIdentities: [ObjectIdentifier] {
        lock.withLock { storedWriters.compactMap(\.value).map { ObjectIdentifier($0) } }
    }

    var delegateObjectIdentifiers: [ObjectIdentifier?] {
        lock.withLock { storedSinks.map { $0.value.map(ObjectIdentifier.init) } }
    }

    var lastWriter: Task17FakeSystemWriter? {
        lock.withLock { storedWriters.last?.value }
    }

    func makeWriter(
        configuration: SegmentedFMP4SystemConfiguration,
        sourceFormatHint: CMFormatDescription,
        callbackSink: any SegmentedFMP4SystemCallbackSink
    ) throws -> any SegmentedFMP4SystemWriting {
        let writer = Task17FakeSystemWriter(
            failurePoint: failurePoint,
            defersFinish: defersFinish,
            defersMediaCallback: defersMediaCallback,
            defersInitializationCallback: defersInitializationCallback,
            blocksAppend: blocksAppend,
            blocksCancel: blocksCancel,
            rejectAppendOrdinal: rejectAppendOrdinal,
            mediaPayloadByteCount: mediaPayloadByteCount,
            mediaWrittenStart: mediaWrittenStart,
            diagnosticError: diagnosticError,
            callbackSink: callbackSink
        )
        lock.withLock {
            storedConfigurations.append(configuration)
            storedWriters.append(Task17WeakSystemWriter(writer))
            storedSinks.append(Task17WeakCallbackSink(callbackSink))
        }
        return writer
    }
}

final class Task17FakeSystemWriter: SegmentedFMP4SynchronousSystemWriting, @unchecked Sendable {
    private let lock = NSLock()
    private let failurePoint: Task17SystemFailurePoint?
    private let defersFinish: Bool
    private let defersMediaCallback: Bool
    private let defersInitializationCallback: Bool
    private let blocksAppend: Bool
    private let blocksCancel: Bool
    private let rejectAppendOrdinal: Int?
    private let mediaPayloadByteCount: Int?
    private let mediaWrittenStart: CMTime?
    private var diagnosticError: NSError?
    private weak var callbackSink: (any SegmentedFMP4SystemCallbackSink)?
    private var deferredMediaCount = 0
    private var initializationIsDeferred = false
    private let finishRequested = DispatchSemaphore(value: 0)
    private let appendEntered = DispatchSemaphore(value: 0)
    private let appendRelease = DispatchSemaphore(value: 0)
    private let cancelEntered = DispatchSemaphore(value: 0)
    private let cancelRelease = DispatchSemaphore(value: 0)
    private var finishCompletion: (@Sendable (Bool) -> Void)?
    private var storedCalls: [Task17SystemCall] = []
    private var storedAppendCount = 0
    private var storedCapturedPayloads: [Data] = []
    private var retainedInputSamples: [CMSampleBuffer] = []
    private var retainsInputs = true
    private var releasesInputsOnFlush = false
    private var samplesSinceFlush = 0
    private var finishReturned = false
    var retainedInputSampleCount: Int { lock.withLock { retainedInputSamples.count } }
    func setRetainsInputs(_ value: Bool) { lock.withLock { retainsInputs = value } }
    func setReleasesInputsOnFlush(_ value: Bool) { lock.withLock { releasesInputsOnFlush = value } }
    func releaseInputSamples() { lock.withLock { retainedInputSamples.removeAll() } }
    func inputAttachment(at index: Int, key: CFString) throws -> (value: CFTypeRef?, mode: CMAttachmentMode) {
        try lock.withLock {
            guard retainedInputSamples.indices.contains(index) else {
                throw SegmentedFMP4WriterFailure.systemFailure
            }
            var mode = kCMAttachmentMode_ShouldNotPropagate
            let value = CMGetAttachment(retainedInputSamples[index], key: key, attachmentModeOut: &mode)
            return (value, mode)
        }
    }
    func makeInputBlockAlias(at index: Int) throws -> CMBlockBuffer {
        try lock.withLock {
            guard retainedInputSamples.indices.contains(index),
                  let block = CMSampleBufferGetDataBuffer(retainedInputSamples[index]) else {
                throw SegmentedFMP4WriterFailure.systemFailure
            }
            var alias: CMBlockBuffer?
            let status = CMBlockBufferCreateWithBufferReference(allocator: kCFAllocatorDefault,
                referenceBuffer: block, offsetToData: 0, dataLength: CMBlockBufferGetDataLength(block),
                flags: 0, blockBufferOut: &alias)
            guard status == noErr, let alias else { throw SegmentedFMP4WriterFailure.systemFailure }
            return alias
        }
    }
    private var rejectsNextAppend = false
    private var readyForMoreMediaData = true
    private var asyncAppendContinuation: CheckedContinuation<Void, Error>?
    private var asyncEntered: (@Sendable () -> Void)?
    private var asyncCancellation: (@Sendable () -> Void)?
    private var defersAsyncCancellationReturn = false
    private var asyncCancellationRequested = false
    private var asyncAppendFailure: (any Error)?
    private var pausedAsyncAppendOrdinal: Int?
    private var storedResetDecoderAttachments: [Bool] = []

    init(
        failurePoint: Task17SystemFailurePoint?,
        defersFinish: Bool,
        defersMediaCallback: Bool,
        defersInitializationCallback: Bool,
        blocksAppend: Bool,
        blocksCancel: Bool,
        rejectAppendOrdinal: Int?,
        mediaPayloadByteCount: Int?,
        mediaWrittenStart: CMTime?,
        diagnosticError: NSError?,
        callbackSink: any SegmentedFMP4SystemCallbackSink
    ) {
        self.failurePoint = failurePoint
        self.defersFinish = defersFinish
        self.defersMediaCallback = defersMediaCallback
        self.defersInitializationCallback = defersInitializationCallback
        self.blocksAppend = blocksAppend
        self.blocksCancel = blocksCancel
        self.rejectAppendOrdinal = rejectAppendOrdinal
        self.mediaPayloadByteCount = mediaPayloadByteCount
        self.mediaWrittenStart = mediaWrittenStart
        self.diagnosticError = diagnosticError
        self.callbackSink = callbackSink
    }

    var objectIdentity: ObjectIdentifier { ObjectIdentifier(self) }
    var isReadyForMoreMediaData: Bool {
        lock.withLock { failurePoint != .readiness && readyForMoreMediaData }
    }
    var calls: [Task17SystemCall] { lock.withLock { storedCalls } }
    var appendCount: Int { lock.withLock { storedAppendCount } }
    var capturedPayloads: [Data] { lock.withLock { storedCapturedPayloads } }
    var resetDecoderAttachments: [Bool] { lock.withLock { storedResetDecoderAttachments } }
    var cancelCount: Int { calls.filter { $0 == .cancel }.count }
    var isTerminal: Bool { cancelCount > 0 || calls.contains(.finish) }

    func startWriting(at sourceTime: CMTime) -> Bool {
        lock.withLock { storedCalls.append(.start) }
        guard failurePoint != .start else { return false }
        if defersInitializationCallback {
            lock.withLock { initializationIsDeferred = true }
        } else {
            emitInitialization()
        }
        return true
    }

    func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
        lock.withLock {
            if retainsInputs, !storedCalls.contains(.cancel) { retainedInputSamples.append(sampleBuffer) }
        }
        if let value = CMGetAttachment(sampleBuffer,
            key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding, attachmentModeOut: nil) {
            lock.withLock { storedResetDecoderAttachments.append((value as? NSNumber)?.boolValue == true) }
        }
        if let block = CMSampleBufferGetDataBuffer(sampleBuffer) {
            let length = CMBlockBufferGetDataLength(block)
            var copy = Data(count: length)
            let status = copy.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: length, destination: $0.baseAddress!
                )
            }
            if status == noErr { lock.withLock { storedCapturedPayloads.append(copy) } }
        }
        let rejects = lock.withLock { () -> Bool in
            storedCalls.append(.append)
            storedAppendCount += 1
            samplesSinceFlush += 1
            defer { rejectsNextAppend = false }
            return rejectsNextAppend || storedAppendCount == rejectAppendOrdinal
        }
        if blocksAppend {
            appendEntered.signal()
            _ = appendRelease.wait(timeout: .now() + 2)
        }
        return failurePoint != .append && !rejects
    }

    func rejectNextAppend() { lock.withLock { rejectsNextAppend = true } }
    func setReadyForMoreMediaData(_ ready: Bool) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            readyForMoreMediaData = ready
            guard ready, !asyncCancellationRequested else { return nil }
            defer { asyncAppendContinuation = nil }
            return asyncAppendContinuation
        }
        continuation?.resume()
    }

    func observeAsyncAppend(
        entered: @escaping @Sendable () -> Void,
        cancellation: (@Sendable () -> Void)? = nil,
        deferCancellationReturn: Bool = false
    ) {
        lock.withLock {
            asyncEntered = entered
            asyncCancellation = cancellation
            defersAsyncCancellationReturn = deferCancellationReturn
        }
    }

    func setAsyncAppendFailure(_ error: any Error) {
        lock.withLock { asyncAppendFailure = error }
    }

    func pauseBeforeAsyncAppend(ordinal: Int) {
        lock.withLock { pausedAsyncAppendOrdinal = ordinal }
    }

    /// 模拟系统 receiver：只挂起媒体准入，真实 writer 的票据和账本仍由生产代码处理。
    func appendAwaitingReadiness(
        _ sampleBuffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let action = lock.withLock { () -> (Bool, Bool, (@Sendable () -> Void)?) in
                    precondition(asyncAppendContinuation == nil)
                    if pausedAsyncAppendOrdinal == storedAppendCount + 1 {
                        pausedAsyncAppendOrdinal = nil
                        readyForMoreMediaData = false
                    }
                    let cancelled = asyncCancellationRequested
                    let complete = (!cancelled && readyForMoreMediaData)
                        || (cancelled && !defersAsyncCancellationReturn)
                    if !complete { asyncAppendContinuation = continuation }
                    return (complete, cancelled, asyncEntered)
                }
                action.2?()
                if action.0 {
                    if action.1 { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume() }
                }
            }
            if let error = lock.withLock({ asyncAppendFailure }) { throw error }
            // 允许模拟取消请求之后系统才报告成功；writer 仍须拒绝该晚到提交。
            guard sampleBuffer.withUnsafeSampleBuffer({ append($0) }) else {
                throw SegmentedFMP4WriterFailure.systemFailure
            }
        } onCancel: {
            let action = self.lock.withLock { () -> (
                CheckedContinuation<Void, Error>?, (@Sendable () -> Void)?
            ) in
                self.asyncCancellationRequested = true
                let continuation = self.defersAsyncCancellationReturn
                    ? nil : self.asyncAppendContinuation
                if continuation != nil { self.asyncAppendContinuation = nil }
                return (continuation, self.asyncCancellation)
            }
            action.1?()
            action.0?.resume(throwing: CancellationError())
        }
    }

    func completeAsyncCancellation(returnSuccess: Bool = false) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { asyncAppendContinuation = nil }
            return asyncAppendContinuation
        }
        if returnSuccess { continuation?.resume() }
        else { continuation?.resume(throwing: CancellationError()) }
    }

    func flushSegment() -> Bool {
        lock.withLock { storedCalls.append(.flush) }
        guard failurePoint != .flush else { return false }
        lock.withLock { samplesSinceFlush = 0 }
        emitOrDeferMedia()
        if lock.withLock({ releasesInputsOnFlush }) { releaseInputSamples() }
        return true
    }

    func markInputAsFinished() {
        lock.withLock { storedCalls.append(.markFinished) }
    }

    func finishWriting(_ completion: @escaping @Sendable (Bool) -> Void) {
        let hasMedia = lock.withLock { () -> Bool in
            storedCalls.append(.finish)
            return samplesSinceFlush > 0
        }
        if hasMedia { emitOrDeferMedia() }
        if defersFinish {
            lock.withLock { finishCompletion = completion }
            finishRequested.signal()
        } else {
            releaseInputSamples()
            completion(failurePoint != .finish)
        }
    }

    func cancelWriting() {
        lock.withLock {
            storedCalls.append(.cancel)
            diagnosticError = nil
        }
        if blocksCancel {
            cancelEntered.signal()
            _ = cancelRelease.wait(timeout: .now() + 2)
        }
        releaseInputSamples()
    }

    var failureDiagnostic: ErrorDiagnosticSnapshot? {
        lock.withLock { diagnosticError.map(ErrorDiagnosticSnapshot.init) }
    }

    func completeFinish(success: Bool) {
        lock.withLock { finishReturned = true }
        let completion = lock.withLock { () -> (@Sendable (Bool) -> Void)? in
            defer { finishCompletion = nil }
            return finishCompletion
        }
        if lock.withLock({ deferredMediaCount == 0 }) { releaseInputSamples() }
        completion?(success)
    }

    func waitUntilFinishRequested(timeout: DispatchTime) -> DispatchTimeoutResult {
        finishRequested.wait(timeout: timeout)
    }

    func waitUntilAppendEntered(timeout: DispatchTime) -> DispatchTimeoutResult {
        appendEntered.wait(timeout: timeout)
    }

    func releaseBlockedAppend() {
        appendRelease.signal()
    }

    func waitUntilCancelEntered(timeout: DispatchTime) -> DispatchTimeoutResult {
        cancelEntered.wait(timeout: timeout)
    }

    func releaseBlockedCancel() {
        cancelRelease.signal()
    }

    func emitDeferredInitializationCallback() {
        let shouldEmit = lock.withLock { () -> Bool in
            defer { initializationIsDeferred = false }
            return initializationIsDeferred
        }
        if shouldEmit { emitInitialization() }
    }

    func emitDeferredMediaCallbacks() {
        let count = lock.withLock { () -> Int in
            defer { deferredMediaCount = 0 }
            return deferredMediaCount
        }
        for _ in 0..<count { emitMedia() }
        if lock.withLock({ finishReturned }) { releaseInputSamples() }
    }

    private func emitOrDeferMedia() {
        if defersMediaCallback {
            lock.withLock { deferredMediaCount += 1 }
        } else {
            emitMedia()
        }
    }

    func emitMedia(
        bytes: Data? = nil,
        writerObjectIdentity: ObjectIdentifier? = nil
    ) {
        let defaultBytes = Data([0, 0, 0, 8]) + Data("moof".utf8)
            + Data([0, 0, 0, 8]) + Data("mdat".utf8)
        let resolved: Data
        if let bytes {
            resolved = bytes
        } else if let mediaPayloadByteCount {
            resolved = Data(repeating: 0x5a, count: mediaPayloadByteCount)
        } else {
            resolved = defaultBytes
        }
        callbackSink?.receiveSystemSegment(
            writerObjectIdentity: writerObjectIdentity ?? objectIdentity,
            bytes: resolved,
            type: .separable,
            report: .init(
                systemReport: nil,
                earliestPresentationTimeStamp: mediaWrittenStart
            )
        )
    }

    private func emitInitialization() {
        callbackSink?.receiveSystemSegment(
            writerObjectIdentity: objectIdentity,
            bytes: Data([0, 0, 0, 8]) + Data("ftyp".utf8) + Data([0, 0, 0, 8]) + Data("moov".utf8),
            type: .initialization,
            report: .init(systemReport: nil, earliestPresentationTimeStamp: nil)
        )
    }
}

// 通用终态测试使用合法 H264 输入；AAC publication 证明由真实系统 writer 用例覆盖。
struct Task17TerminalVideoFixture {
    let writer: SegmentedFMP4Writer
    private let boundary: SegmentBoundaryCoordinator
    private let output: HLSVideoEncodedOutput

    init(
        seed: UInt64,
        factory: Task17FakeSystemWriterFactory,
        collector: Task17ObjectCollector? = nil,
        limits: FMP4WriterLimits? = nil
    ) throws {
        let sample = try Task17Fixtures.realH264Sample()
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(epochStart: .zero, videoMode: .passthrough))
        let writer = try Task17Fixtures.makeWriter(
            seed: seed, kind: .video, sourceFormatHint: sample.format,
            boundary: boundary, factory: factory, collector: collector, limits: limits)
        self.writer = writer
        self.boundary = boundary
        output = Task17Fixtures.videoOutput(
            fixture: sample, generation: seed, accessUnitID: seed + 1, sequenceNumber: seed + 2)
        try writer.start(at: .zero)
    }

    func append() throws {
        try writer.appendVideo(output, ticket: boundary.issueVideoAppend(
            for: output, writerBinding: writer.binding))
    }
}

enum Task17TerminalAACChunk {
    static func make(_ complete: AACEncodedEpoch, range: Range<Int>) -> AACEncodedEpoch {
        precondition(!range.isEmpty && range.lowerBound >= 0 && range.upperBound <= complete.buffers.count)
        let leading = range.lowerBound == 0 ? complete.leadingFrames : 0
        let trailing = range.upperBound == complete.buffers.count ? complete.trailingFrames : 0
        let total = range.count * 1_024
        return AACEncodedEpoch(
            identity: complete.identity,
            buffers: Array(complete.buffers[range]),
            realSampleCount: total - leading - trailing,
            totalDecodedFrames: total,
            leadingFrames: leading,
            trailingFrames: trailing,
            actualLeadingPrimeFrames: UInt32(leading),
            actualTrailingPrimeFrames: UInt32(trailing),
            bandwidth: complete.bandwidth,
            packetLease: complete.packetLease,
            formatLease: complete.formatLease,
            outputTimings: complete.outputTimings.isEmpty ? [] : Array(complete.outputTimings[range]))
    }
}

enum Task17AACEndpointFixtures {
    typealias Finished = (
        writer: SegmentedFMP4Writer,
        epoch: AACEncodedEpoch,
        initialization: SealedMediaObject,
        media: [SealedMediaObject]
    )

    static func realEpoch(realFrameCount: Int = 8_192) async throws -> AACEncodedEpoch {
        if realFrameCount == 8_192 {
            return try await Task17Fixtures.realAACEncodedEpoch()
        }
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.c]),
            capabilityVersion: "task17-real-short-endpoint-v1")
        let calibration = try await calibrator.calibrate(
            plan: AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let samples = (0..<realFrameCount).map {
            sin(Float($0) * 0.03125) * 0.25
        }
        return try encoder.encodeEpoch(samples)
    }

    static func finished(seed: UInt64, epoch: AACEncodedEpoch) async throws -> Finished {
        // 每个负例独占可变 buffer 与 writer，防止附件修改或失败终态串扰。
        let copied = try copyEpoch(epoch)
        let collector = Task17ObjectCollector()
        let writer = try Task17Fixtures.makeWriter(
            seed: seed,
            kind: .aac,
            sourceFormatHint: try XCTUnwrap(
                CMSampleBufferGetFormatDescription(copied.buffers[0])),
            collector: collector)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        try await writer.appendAACEncodedEpochAwaitingReadiness(copied,
            coordinator: Task17Fixtures.aacCoordinator(epoch: copied, writer: writer))
        let terminal = try await writer.finish()
        XCTAssertEqual(terminal.terminalReason, .finished)
        XCTAssertEqual(terminal.inputCount, copied.buffers.count)
        let media = collector.objects.filter { $0.kind == .media }
        XCTAssertFalse(media.isEmpty, "合法夹具必须收到原生媒体报告")
        return (
            writer,
            copied,
            try XCTUnwrap(collector.objects.first { $0.kind == .initialization }),
            media
        )
    }

    static func copyEpoch(_ epoch: AACEncodedEpoch) throws -> AACEncodedEpoch {
        let buffers = try epoch.buffers.map { buffer in
            var copy: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreateCopy(
                allocator: kCFAllocatorDefault,
                sampleBuffer: buffer,
                sampleBufferOut: &copy), noErr)
            return try XCTUnwrap(copy)
        }
        return replacingCounts(epoch, buffers: buffers)
    }

    static func prefix(_ epoch: AACEncodedEpoch, bufferCount: Int) -> AACEncodedEpoch {
        precondition(bufferCount > 0 && bufferCount <= epoch.buffers.count)
        let buffers = Array(epoch.buffers.prefix(bufferCount))
        let total = buffers.reduce(0) { $0 + CMSampleBufferGetNumSamples($1) * 1_024 }
        let trailing = bufferCount == epoch.buffers.count ? epoch.trailingFrames : 0
        return AACEncodedEpoch(
            identity: epoch.identity,
            buffers: buffers,
            realSampleCount: total - epoch.leadingFrames - trailing,
            totalDecodedFrames: total,
            leadingFrames: epoch.leadingFrames,
            trailingFrames: trailing,
            actualLeadingPrimeFrames: epoch.actualLeadingPrimeFrames,
            actualTrailingPrimeFrames: UInt32(trailing),
            bandwidth: epoch.bandwidth,
            packetLease: epoch.packetLease,
            formatLease: epoch.formatLease,
            outputTimings: epoch.outputTimings.isEmpty ? [] : Array(epoch.outputTimings.prefix(bufferCount)))
    }

    static func replacingCounts(
        _ epoch: AACEncodedEpoch,
        buffers: [CMSampleBuffer]? = nil,
        real: Int? = nil
    ) -> AACEncodedEpoch {
        AACEncodedEpoch(
            identity: epoch.identity,
            buffers: buffers ?? epoch.buffers,
            realSampleCount: real ?? epoch.realSampleCount,
            totalDecodedFrames: epoch.totalDecodedFrames,
            leadingFrames: epoch.leadingFrames,
            trailingFrames: epoch.trailingFrames,
            actualLeadingPrimeFrames: epoch.actualLeadingPrimeFrames,
            actualTrailingPrimeFrames: epoch.actualTrailingPrimeFrames,
            bandwidth: epoch.bandwidth,
            packetLease: epoch.packetLease,
            formatLease: epoch.formatLease,
            outputTimings: epoch.outputTimings)
    }
}

enum Task17Fixtures {
    struct WindowPredecessor {
        let encoder: AACRenditionEncoder
        let binding: FMP4WriterBinding
        let terminalBinding: AACWriterTerminalBinding
        let format: CMFormatDescription
        let boundary: SegmentBoundaryCoordinator
        let continuation: AACWriterWindowContinuation
        let pending: [AACIncrementalEmission]
    }

    struct VideoFixture {
        let format: CMFormatDescription
        let sample: CMSampleBuffer
    }

    struct RemuxFrame {
        let pts: Int64
        let dts: Int64
        let isIDR: Bool
    }

    struct RemuxFixture {
        let binding: FMP4WriterBinding
        let boundary: SegmentBoundaryCoordinator
        let builder: HLSVideoRemuxSubmissionBuilder
        let timed: [HLSTimedVideoAccessUnit]
        let admissions: [VideoRemuxAdmissionProof]
    }

    static func remuxFixture(
        codec: VideoCodec,
        sampleEntry: HLSVideoSampleEntry,
        seed: UInt64,
        frames: [RemuxFrame] = [.init(pts: 7_000, dts: 6_999, isIDR: true)],
        frameDuration: CMTime = CMTime(value: 1, timescale: 30),
        frameTimestampTimescale: CMTimeScale = 1_000,
        parameterSetsOverride: [Data]? = nil,
        idrOverride: Data? = nil,
        frameNALUnitsOverride: [[Data]]? = nil,
        payloadByteCounts: [Int]? = nil,
        inBandParameterSetsOverride: [Data]? = nil,
        includeHDRMetadata: Bool = true,
        applicationLedger: HLSDeliveryApplicationChargeLedger = .shared,
        boundaryVideoMode: SegmentVideoBoundaryMode = .passthrough,
        minimumPassthroughInterval: CMTime? = nil,
        maximumPassthroughInterval: CMTime? = nil
    ) throws -> RemuxFixture {
        precondition(frames.first?.isIDR == true)
        precondition(frameNALUnitsOverride == nil || frameNALUnitsOverride?.count == frames.count)
        precondition(frameNALUnitsOverride == nil || payloadByteCounts == nil)
        let parameterSets: [Data]
        let metadataNALUnits: [Data]
        let idr: Data
        let nonIDR: Data
        switch codec {
        case .h264:
            parameterSets = parameterSetsOverride
                ?? [AssemblerTestFixtures.h264SPS, AssemblerTestFixtures.h264PPS]
            idr = idrOverride ?? Data([0x65, 0xB8])
            nonIDR = Data([0x61, 0xE0])
            metadataNALUnits = []
        case .hevc:
            parameterSets = parameterSetsOverride ?? task22HEVCParameterSets()
            idr = Data([0x26, 0x01, 0xA0])
            nonIDR = Data([0x02, 0x01, 0xC0])
            metadataNALUnits = includeHDRMetadata ? [task22HEVCHDRSEI()] : []
        }
        let dimensions = try parameterSetDimensions(codec: codec, parameterSets: parameterSets)
        let track = VideoTrackDescriptor(
            streamIndex: 7,
            codec: codec,
            // 30 kHz 同时精确表示毫秒输入时间与 1/30 秒帧长。
            timeBase: MediaRational(num: 1, den: 30_000)!,
            width: dimensions.width,
            height: dimensions.height,
            videoDelay: 1,
            extradata: annexB(parameterSets),
            frameRate: MediaRational(num: 30, den: 1),
            fieldOrder: .progressive
        )
        let parser = ScriptedFFmpegParserFactory { handle, index, bytes, pts, dts, _ in
            try handle.emit(FFmpegParsedFrame(
                bytes: bytes,
                pts: pts,
                dts: dts,
                duration: frameDuration,
                fieldOrder: Int32(CodedFieldOrder.progressive.rawValue),
                pictureStructure: Int32(PictureStructure.frame.rawValue),
                keyFrame: index >= 7 ? frames[index - 7].isIDR : false,
                repeatPicture: false,
                topFieldFirst: nil,
                interlaced: false,
                sampleRate: 0,
                channels: 0,
                frameSamples: 0,
                channelLayout: nil
            ))
        }
        let timeline = HLSTimelineCoordinator(parserFactory: parser)
        _ = try timeline.consume(.tracks(DemuxTrackSet(
            selectedProgramID: 1, video: track, audio: nil
        )))
        for index in 0..<7 {
            _ = try timeline.consume(.packet(DemuxPacket(
                streamIndex: 7,
                codec: .video(codec),
                data: annexB([nonIDR]),
                presentationTimeStamp: CMTime(value: Int64(index) * 1_000, timescale: 1_000),
                decodeTimeStamp: CMTime(value: Int64(index) * 1_000, timescale: 1_000),
                duration: frameDuration,
                isKey: false,
                isCorrupt: false
            )))
        }
        var timed: [HLSTimedVideoAccessUnit] = []
        for (index, frame) in frames.enumerated() {
            var slice = frame.isIDR ? idr : nonIDR
            if let payloadByteCounts {
                // Synthetic structural fixture for the fake native adapter. Do
                // not use padding as a substitute for a decodable native asset.
                let nonSliceBytes = frame.isIDR && (sampleEntry == .avc3 || sampleEntry == .hev1)
                    ? (inBandParameterSetsOverride ?? parameterSets).reduce(0) { $0 + $1.count + 4 } : 0
                let metadataBytes = frame.isIDR ? metadataNALUnits.reduce(0) { $0 + $1.count + 4 } : 0
                let padding = payloadByteCounts[index] - nonSliceBytes - metadataBytes - 4 - slice.count
                precondition(padding >= 0)
                slice.append(Data(repeating: 0xFF, count: padding))
            }
            let sampleNALUnits = frameNALUnitsOverride?[index] ?? [slice]
            let nals = frame.isIDR
                ? (inBandParameterSetsOverride ?? parameterSets) + metadataNALUnits + sampleNALUnits
                : sampleNALUnits
            let output = try timeline.consume(.packet(DemuxPacket(
                streamIndex: 7,
                codec: .video(codec),
                data: annexB(nals),
                presentationTimeStamp: CMTime(
                    value: frame.pts, timescale: frameTimestampTimescale),
                decodeTimeStamp: CMTime(
                    value: frame.dts, timescale: frameTimestampTimescale),
                duration: frameDuration,
                isKey: frame.isIDR,
                isCorrupt: false
            )))
            timed.append(contentsOf: output.compactMap {
                if case let .videoSample(value) = $0 { value } else { nil }
            })
        }
        XCTAssertEqual(timed.count, frames.count)

        var inspection = VideoAccessUnitInspectionSession(
            generation: MediaGeneration(rawValue: 0), codec: codec
        )
        let proofs = try timed.map { value in
            let backing = try XCTUnwrap(value.source.sourceBacking)
            let range = try XCTUnwrap(value.source.sourceByteRange)
            return try inspection.inspect(VideoAccessUnitInspectionInput(
                backing: backing,
                byteRange: range,
                sourceSHA256: try XCTUnwrap(value.source.sourceSHA256),
                codec: codec,
                scanClassification: value.source.scanClassification,
                presentationTimeStamp: try ExactMediaTime(
                    CMSampleBufferGetPresentationTimeStamp(value.source.sampleBuffer)
                ),
                decodeTimeStamp: try ExactMediaTime(
                    CMSampleBufferGetDecodeTimeStamp(value.source.sampleBuffer)
                ),
                duration: try ExactMediaTime(CMSampleBufferGetDuration(value.source.sampleBuffer)),
                expectedFormat: track
            ))
        }
        let eligibility = try VideoRemuxEligibility(
            generation: .init(rawValue: 0), track: track, sampleEntry: sampleEntry
        )
        let admissions = try proofs.map { proof in
            try XCTUnwrap(eligibility.evaluate(proof).proof)
        }
        let binding = binding(seed: seed)
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioVideo(
                epochStart: CMTime(value: 10, timescale: 1),
                videoMode: boundaryVideoMode,
                minimumPassthroughInterval: minimumPassthroughInterval,
                maximumPassthroughInterval: maximumPassthroughInterval
            )
        )
        let builder = try HLSVideoRemuxSubmissionBuilder(
            reference: timed[0], admission: admissions[0], writerBinding: binding,
            applicationLedger: applicationLedger
        )
        return RemuxFixture(
            binding: binding,
            boundary: boundary,
            builder: builder,
            timed: timed,
            admissions: admissions
        )
    }

    static func task22HEVCParameterSets(
        transferCharacteristics: UInt8 = 16
    ) -> [Data] {
        func nal(_ type: UInt8, _ body: (inout Task22VideoBitWriter) -> Void) -> Data {
            var bits = Task22VideoBitWriter()
            body(&bits)
            return Data([type << 1, 0x01]) + Task22VideoBitWriter.escape(bits.finishRBSP())
        }
        let vps = nal(32) { bits in
            bits.write(0, 4); bits.write(1, 1); bits.write(1, 1); bits.write(0, 6)
            bits.write(0, 3); bits.write(1, 1); bits.write(0xFFFF, 16)
            bits.write(0, 2); bits.write(0, 1); bits.write(2, 5)
            bits.write(0, 32); bits.write(1, 1); bits.write(0, 1)
            bits.write(0, 1); bits.write(1, 1); bits.write(0, 44); bits.write(153, 8)
            bits.write(0, 1); bits.writeUE(4); bits.writeUE(0); bits.writeUE(0)
            bits.write(0, 6); bits.writeUE(0); bits.write(0, 1); bits.write(0, 1)
        }
        let sps = nal(33) { bits in
            bits.write(0, 4); bits.write(0, 3); bits.write(1, 1)
            bits.write(0, 2); bits.write(0, 1); bits.write(2, 5)
            bits.write(0, 32); bits.write(1, 1); bits.write(0, 1)
            bits.write(0, 1); bits.write(1, 1); bits.write(0, 44); bits.write(153, 8)
            bits.writeUE(0); bits.writeUE(1); bits.writeUE(3_840); bits.writeUE(2_160)
            bits.write(0, 1); bits.writeUE(2); bits.writeUE(2); bits.writeUE(4)
            bits.write(0, 1); bits.writeUE(4); bits.writeUE(0); bits.writeUE(0)
            bits.writeUE(0); bits.writeUE(3); bits.writeUE(0); bits.writeUE(3)
            bits.writeUE(0); bits.writeUE(0); bits.write(0, 1); bits.write(1, 1)
            bits.write(1, 1); bits.write(0, 1); bits.writeUE(0)
            bits.write(0, 1); bits.write(0, 1); bits.write(1, 1)
            bits.write(1, 1) // vui_parameters_present_flag
            bits.write(1, 1); bits.write(1, 8) // 1:1 sample aspect
            bits.write(0, 1); bits.write(1, 1); bits.write(5, 3); bits.write(0, 1)
            bits.write(1, 1); bits.write(9, 8)
            bits.write(UInt64(transferCharacteristics), 8); bits.write(9, 8)
            bits.write(1, 1); bits.writeUE(1); bits.writeUE(1)
            bits.write(0, 1); bits.write(0, 1); bits.write(0, 1); bits.write(0, 1)
            bits.write(1, 1); bits.write(1, 32); bits.write(30, 32)
            bits.write(0, 1); bits.write(0, 1); bits.write(0, 1)
            bits.write(0, 1) // sps_extension_present_flag
        }
        let pps = nal(34) { bits in
            bits.writeUE(0); bits.writeUE(0); bits.write(0, 1); bits.write(0, 1)
            bits.write(0, 3); bits.write(0, 1); bits.write(0, 1)
            bits.writeUE(0); bits.writeUE(0); bits.writeSE(0)
            bits.write(0, 1); bits.write(0, 1); bits.write(0, 1)
            bits.writeSE(0); bits.writeSE(0); bits.write(0, 1)
            bits.write(0, 1); bits.write(0, 1); bits.write(0, 1)
            bits.write(0, 1); bits.write(0, 1); bits.write(1, 1)
            bits.write(1, 1); bits.write(0, 1); bits.write(0, 1)
            bits.writeSE(0); bits.writeSE(0); bits.write(0, 1)
            bits.write(0, 1); bits.writeUE(0); bits.write(0, 1); bits.write(0, 1)
        }
        return [vps, sps, pps]
    }

    static func task22HEVCHDRSEI() -> Data {
        var rbsp = Data([137, 24])
        for value: UInt16 in [8_500, 39_850, 6_550, 2_300, 35_400, 14_600, 15_635, 16_450] {
            var encoded = value.bigEndian
            Swift.withUnsafeBytes(of: &encoded) { rbsp.append(contentsOf: $0) }
        }
        for value: UInt32 in [10_000_000, 50] {
            var encoded = value.bigEndian
            Swift.withUnsafeBytes(of: &encoded) { rbsp.append(contentsOf: $0) }
        }
        rbsp.append(contentsOf: [144, 4])
        for value: UInt16 in [1_000, 400] {
            var encoded = value.bigEndian
            Swift.withUnsafeBytes(of: &encoded) { rbsp.append(contentsOf: $0) }
        }
        rbsp.append(0x80)
        return Data([39 << 1, 0x01]) + Task22VideoBitWriter.escape(rbsp)
    }

    static func lengthPrefixedNALUnits(_ data: Data) throws -> [Data] {
        var result: [Data] = []
        var offset = 0
        while offset < data.count {
            guard data.count - offset >= 4 else { throw CocoaError(.fileReadCorruptFile) }
            let length = data[offset..<(offset + 4)].reduce(UInt32(0)) {
                ($0 << 8) | UInt32($1)
            }
            offset += 4
            guard let count = Int(exactly: length), count > 0,
                  count <= data.count - offset else {
                throw CocoaError(.fileReadCorruptFile)
            }
            result.append(data.subdata(in: offset..<(offset + count)))
            offset += count
        }
        return result
    }

    private static func parameterSetDimensions(
        codec: VideoCodec,
        parameterSets: [Data]
    ) throws -> CMVideoDimensions {
        var format: CMFormatDescription?
        let status: OSStatus
        let stableSets = parameterSets.map { $0 as NSData }
        switch codec {
        case .h264:
            var pointers = stableSets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            var sizes = stableSets.map(\.length)
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: stableSets.count,
                parameterSetPointers: &pointers,
                parameterSetSizes: &sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &format
            )
        case .hevc:
            var pointers = stableSets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            var sizes = stableSets.map(\.length)
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: stableSets.count,
                parameterSetPointers: &pointers,
                parameterSetSizes: &sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &format
            )
        }
        try check(status)
        return CMVideoFormatDescriptionGetDimensions(try XCTUnwrap(format))
    }

    private static func annexB(_ nals: [Data]) -> Data {
        nals.reduce(into: Data()) { result, nal in
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(nal)
        }
    }

    static func binding(seed: UInt64, generation: UInt64 = 1) -> FMP4WriterBinding {
        FMP4WriterBinding(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: seed),
            itemGeneration: .init(rawValue: seed + generation),
            mediaEpoch: .init(rawValue: seed + generation + 1),
            publicationParticipantID: .init(rawValue: seed + generation + 2),
            renditionIdentity: .init(rawValue: seed + generation + 3),
            writerIdentity: .init(rawValue: seed + generation + 4)
        )
    }

    static func rolloverBinding(
        from value: FMP4WriterBinding,
        writerIdentity: FMP4WriterIdentity
    ) -> FMP4WriterBinding {
        FMP4WriterBinding(
            outputLifecycleEpoch: value.outputLifecycleEpoch,
            itemGeneration: value.itemGeneration,
            mediaEpoch: value.mediaEpoch,
            publicationParticipantID: value.publicationParticipantID,
            renditionIdentity: value.renditionIdentity,
            writerIdentity: writerIdentity
        )
    }

    static func makeWriter(
        seed: UInt64,
        kind: SegmentedFMP4TrackKind,
        writerBinding: FMP4WriterBinding? = nil,
        sourceFormatHint: CMFormatDescription? = nil,
        boundary: SegmentBoundaryCoordinator? = nil,
        compressedFormatConfiguration: CompressedAudioFormatConfiguration? = nil,
        videoCadencePolicy: SegmentedFMP4VideoCadencePolicy = .strict,
        encodedVideoEnvelope: WriterEncodedVideoEnvelope? = nil,
        factory: (any SegmentedFMP4SystemWriterFactory)? = nil,
        collector: Task17ObjectCollector? = nil,
        limits: FMP4WriterLimits? = nil,
        ownershipLimits: SegmentedFMP4WriterOwnershipLimits? = .standard,
        continuation: AACWriterWindowContinuation? = nil,
        writerWindowContinuation: WriterWindowContinuation? = nil,
        releaseTransfersImmediately: Bool = false,
        transferGate: Task22TransferReleaseGate? = nil,
        recordAppendFailureOrdinal: Int? = nil,
        applicationLedger: HLSDeliveryApplicationChargeLedger = .shared,
        acceptanceProbe: HLSWriterAcceptanceProbe? = nil
    ) throws -> SegmentedFMP4Writer {
        let binding = writerBinding ?? binding(seed: seed)
        let relayHolder = Task17RelayHolder()
        let sink: @Sendable (SealedMediaObject) -> Void
        if let transferGate {
            sink = { object in transferGate.receive(object) }
        } else if let collector {
            sink = { object in
                collector.append(object)
                if releaseTransfersImmediately {
                    _ = relayHolder.relay?.releaseForControl(object)
                }
            }
        } else if releaseTransfersImmediately {
            sink = { object in
                _ = relayHolder.relay?.releaseForControl(object)
            }
        } else {
            sink = { _ in }
        }
        let relay = SegmentReportRelay(
            binding: binding,
            limits: limits ?? (kind == .video ? .video : .audio),
            capacity: 8,
            objectSink: sink
        )
        relayHolder.relay = relay
        transferGate?.install(relay: relay)
        let resolvedFactory: any SegmentedFMP4SystemWriterFactory
        if let factory {
            resolvedFactory = factory
        } else {
            resolvedFactory = AVAssetSegmentedFMP4SystemWriterFactory()
        }
        let resolvedBoundary: SegmentBoundaryCoordinator
        if let boundary {
            resolvedBoundary = boundary
        } else if kind == .video {
            resolvedBoundary = try SegmentBoundaryCoordinator(
                mode: .audioVideo(epochStart: .zero, videoMode: .passthrough)
            )
        } else {
            resolvedBoundary = try SegmentBoundaryCoordinator(
                mode: .audioOnly(epochStart: kind == .aac ? CMTime(value: 10, timescale: 1) : .zero)
            )
        }
        let resolvedCompressedConfiguration: CompressedAudioFormatConfiguration?
        switch kind {
        case .ac3:
            resolvedCompressedConfiguration = try compressedFormatConfiguration ?? .ac3(
                AC3CompressedAudioConfiguration(
                    inspection: AC3FrameInspector.inspect(
                        AssemblerTestFixtures.syntheticAC3Frame(fscod: 0, frmsizecod: 20, bsmod: 0)
                    )
                )
            )
        case .eac3:
            resolvedCompressedConfiguration = try compressedFormatConfiguration ?? .eac3(
                EAC3CompressedAudioConfiguration(
                    sampleRate: 48_000,
                    bsid: 16,
                    bsmod: 0,
                    audioCodingMode: 2,
                    hasLFE: false,
                    asvc: false,
                    maximumDataRateKbps: 6_144
                )
            )
        case .video, .aac:
            resolvedCompressedConfiguration = nil
        }
        let resolvedFormat: CMFormatDescription
        if let sourceFormatHint {
            resolvedFormat = sourceFormatHint
        } else {
            resolvedFormat = switch kind {
            case .video: videoFormat()
            case .aac: audioFormat()
            case .ac3: audioFormat(
                formatID: kAudioFormatAC3,
                framesPerPacket: 1_536,
                magicCookie: try XCTUnwrap(resolvedCompressedConfiguration?.serializedBox)
            )
            case .eac3: audioFormat(
                formatID: kAudioFormatEnhancedAC3,
                framesPerPacket: 1_536,
                magicCookie: try XCTUnwrap(resolvedCompressedConfiguration?.serializedBox)
            )
            }
        }
        let writer = try SegmentedFMP4Writer(
            binding: binding,
            trackKind: kind,
            sourceFormatHint: resolvedFormat,
            boundarySession: resolvedBoundary.session,
            compressedFormatConfiguration: resolvedCompressedConfiguration,
            videoCadencePolicy: videoCadencePolicy,
            encodedVideoEnvelope: encodedVideoEnvelope,
            ownershipLimits: ownershipLimits,
            relay: relay,
            systemFactory: resolvedFactory,
            aacContinuation: continuation,
            writerWindowContinuation: writerWindowContinuation,
            recordAppendFailureOrdinal: recordAppendFailureOrdinal,
            applicationLedger: applicationLedger, acceptanceProbe: acceptanceProbe
        )
        Task17BoundaryRegistry.shared.install(resolvedBoundary, for: binding.writerIdentity)
        return writer
    }

    static func makeWindowWriter(
        binding: FMP4WriterBinding,
        format: CMFormatDescription,
        boundary: SegmentBoundaryCoordinator,
        factory: any SegmentedFMP4SystemWriterFactory,
        continuation: AACWriterWindowContinuation? = nil,
        ownershipLimits: SegmentedFMP4WriterOwnershipLimits = .standard,
        collector: Task17ObjectCollector? = nil
    ) throws -> SegmentedFMP4Writer {
        let holder = Task17RelayHolder()
        let relay = SegmentReportRelay(
            binding: binding, limits: .audio, capacity: 8,
            objectSink: { object in
                collector?.append(object)
                _ = holder.relay?.releaseForControl(object)
            })
        holder.relay = relay
        return try SegmentedFMP4Writer(
            binding: binding, trackKind: .aac, sourceFormatHint: format,
            boundarySession: boundary.session,
            compressedFormatConfiguration: nil,
            ownershipLimits: ownershipLimits,
            relay: relay, systemFactory: factory,
            aacContinuation: continuation)
    }

    static func makeWindowPredecessor(
        seed: UInt64,
        factory: any SegmentedFMP4SystemWriterFactory = AVAssetSegmentedFMP4SystemWriterFactory(),
        collector: Task17ObjectCollector? = nil
    ) async throws -> WindowPredecessor {
        let calibration = try await AACPrimingCalibrator().calibrate(plan:
            AACCalibrationPlan.build([try AACRenditionRequest(
                layout: RenditionAudioLayout(labels: [.l, .r]),
                capabilityVersion: "task22-b-negative-\(seed)" )]))
        let encoder = try XCTUnwrap(calibration.encoders.first)
        let format = try encoder.incrementalFormatDescription()
        let boundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: CMTime(value: 10, timescale: 1)))
        let binding = self.binding(seed: seed)
        try boundary.registerAudioRendition(
            binding.renditionIdentity, accessUnit: .aac(sampleRate: 48_000),
            firstEffectiveStart: CMTime(value: 10, timescale: 1))
        let writer = try makeWindowWriter(
            binding: binding, format: format, boundary: boundary,
            factory: factory,
            ownershipLimits: .init(rolloverThreshold: 1, hardCapacity: 64),
            collector: collector)
        try writer.start(at: CMTime(value: 10, timescale: 1))
        var pending: [AACIncrementalEmission] = []
        for batch in 0..<80 where pending.isEmpty {
            let samples = (0..<(1_024 * 2)).map {
                sin(Float(batch * 2_048 + $0) * 0.003125) * 0.25
            }
            var emitted: [AACIncrementalEmission] = []
            _ = try encoder.pumpSigned(.pcm(samples)) { emitted.append($0) }
            for emission in emitted {
                do { _ = try await writer.appendAACIncrementalAwaitingReadiness(
                    emission, coordinator: boundary) }
                catch SegmentedFMP4WriterFailure.rolloverRequired {
                    pending.append(emission)
                }
            }
        }
        for batch in 80..<84 where pending.count < 2 {
            let samples = (0..<(1_024 * 2)).map {
                sin(Float(batch * 2_048 + $0) * 0.003125) * 0.25
            }
            _ = try encoder.pumpSigned(.pcm(samples)) { emission in
                // 首次 rollover 后旧 writer 的 next ordinal 仍指向 pending[0]；
                // encoder 后续签发的 N+1 只能排在同一待接管队列，不能再送旧 writer。
                pending.append(emission)
            }
        }
        let continuation = try await writer.finishAACWriterWindow()
        guard pending.count >= 2 else {
            throw SegmentedFMP4WriterFailure.aacEndpointMismatch
        }
        XCTAssertEqual(pending[1].ordinal, pending[0].ordinal + 1,
                       "rollover 后 N+1 必须紧随原 pending N 排队")
        return .init(encoder: encoder, binding: binding,
                     terminalBinding: try XCTUnwrap(writer.aacTerminalBinding), format: format, boundary: boundary,
                     continuation: continuation, pending: pending)
    }

    static func makeAuthorizedWriter(
        seed: UInt64,
        kind: SegmentedFMP4TrackKind,
        boundary: SegmentBoundaryCoordinator,
        sourceFormatHint: CMFormatDescription? = nil,
        compressedFormatConfiguration: CompressedAudioFormatConfiguration? = nil,
        factory: (any SegmentedFMP4SystemWriterFactory)? = nil,
        collector: Task17ObjectCollector? = nil,
        limits: FMP4WriterLimits? = nil
    ) throws -> SegmentedFMP4Writer {
        let binding = binding(seed: seed)
        let sink: @Sendable (SealedMediaObject) -> Void
        if let collector { sink = { collector.append($0) } } else { sink = { _ in } }
        let relay = SegmentReportRelay(
            binding: binding,
            limits: limits ?? (kind == .video ? .video : .audio),
            capacity: 8,
            objectSink: sink
        )
        return try SegmentedFMP4Writer(
            binding: binding,
            trackKind: kind,
            sourceFormatHint: sourceFormatHint ?? (kind == .video ? videoFormat() : audioFormat()),
            boundarySession: boundary.session,
            compressedFormatConfiguration: compressedFormatConfiguration,
            relay: relay,
            systemFactory: factory ?? AVAssetSegmentedFMP4SystemWriterFactory()
        )
    }

    static func delivery(
        binding: FMP4WriterBinding,
        ticket: SegmentCallbackTicket,
        logicalSequence: UInt64,
        byte: UInt8
    ) -> SegmentCallbackDelivery {
        SegmentCallbackDelivery(
            binding: binding,
            writerIdentity: binding.writerIdentity,
            ticket: ticket,
            logicalSequence: logicalSequence,
            kind: .media,
            bytes: NSData(data: Data([byte])),
            report: SegmentReportReference(evidence: .init(systemReport: nil, earliestPresentationTimeStamp: nil))
        )
    }

    static func sealedObject(
        binding: FMP4WriterBinding,
        kind: SealedMediaObjectKind,
        logicalSequence: UInt64,
        bytes: Data
    ) throws -> SealedMediaObject {
        let collector = Task17ObjectCollector()
        let relay = SegmentReportRelay(binding: binding, limits: .audio, capacity: 8) {
            collector.append($0)
        }
        let ticket = try relay.reserve(
            kind: kind,
            logicalSequence: logicalSequence,
            projectedByteCount: bytes.count
        )
        let result = relay.receive(SegmentCallbackDelivery(
            binding: binding,
            writerIdentity: binding.writerIdentity,
            ticket: ticket,
            logicalSequence: logicalSequence,
            kind: kind,
            bytes: NSData(data: bytes),
            report: SegmentReportReference(evidence: .init(systemReport: nil, earliestPresentationTimeStamp: nil))
        ))
        guard case let .accepted(acceptance) = result else {
            throw SegmentedFMP4WriterFailure.systemFailure
        }
        XCTAssertTrue(relay.consumePublication(acceptance) { $0() })
        return try XCTUnwrap(collector.objects.first)
    }

    static func videoFormat() -> CMFormatDescription {
        var result: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264,
            width: 16,
            height: 16,
            extensions: nil,
            formatDescriptionOut: &result
        )
        precondition(status == noErr)
        return result!
    }

    /// 默认 AudioSpecificConfig 对应 ASBD 的 AAC-LC、48 kHz、双声道。
    static func audioFormat(
        formatID: AudioFormatID = kAudioFormatMPEG4AAC,
        framesPerPacket: UInt32 = 1_024,
        magicCookie: Data = Data([0x11, 0x90])
    ) -> CMFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: formatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: framesPerPacket,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var result: CMAudioFormatDescription?
        let status = magicCookie.withUnsafeBytes { cookie in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: magicCookie.count,
                magicCookie: cookie.baseAddress,
                extensions: nil,
                formatDescriptionOut: &result
            )
        }
        precondition(status == noErr)
        return result!
    }

    static func compressedAudioFormat(for accessUnit: CompressedAudioAccessUnit) throws -> CMFormatDescription {
        switch accessUnit.codec {
        case .ac3:
            return audioFormat(
                formatID: kAudioFormatAC3,
                framesPerPacket: 1_536,
                magicCookie: accessUnit.formatConfiguration.serializedBox
            )
        case .eac3:
            return audioFormat(
                formatID: kAudioFormatEnhancedAC3,
                framesPerPacket: 1_536,
                magicCookie: accessUnit.formatConfiguration.serializedBox
            )
        default:
            throw SegmentedFMP4WriterFailure.compressedIdentityMismatch
        }
    }

    static func sampleBuffer(
        format: CMFormatDescription,
        payload: Data,
        presentationTimeStamp: CMTime,
        duration: CMTime
    ) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &block
        ))
        try payload.withUnsafeBytes {
            try check(CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!,
                blockBuffer: block!,
                offsetIntoDestination: 0,
                dataLength: payload.count
            ))
        }
        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTimeStamp,
            decodeTimeStamp: .invalid
        )
        var size = payload.count
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block!,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ))
        return try XCTUnwrap(sample)
    }

    static func aacBuffer(pts: CMTime) throws -> CMSampleBuffer {
        try sampleBuffer(
            format: audioFormat(),
            payload: Data(repeating: 0x21, count: 24),
            presentationTimeStamp: pts,
            duration: CMTime(value: 1_024, timescale: 48_000)
        )
    }

    static func aacEpoch(
        bufferCount: Int,
        outputBase: CMTime = CMTime(value: 10, timescale: 1),
        workspace suppliedWorkspace: AACCalibrationWorkspace? = nil
    ) throws -> AACEncodedEpoch {
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task17-synthetic-v1"
        )
        let plan = try AACCalibrationPlan.build([request])
        let identity = AACEncoderIdentity(
            plan: plan,
            ordinal: 0,
            request: request,
            nonce: ConverterInstanceNonce()
        )
        let workspace = suppliedWorkspace ?? AACCalibrationWorkspace()
        let format = audioFormat()
        let leading = 128
        let trailing = 128
        let total = bufferCount * 1_024
        let base = CMTimeConvertScale(outputBase, timescale: 48_000, method: .default)
        var buffers: [CMSampleBuffer] = []
        var outputTimings: [WriterInputOutputTiming] = []
        for index in 0..<bufferCount {
            let buffer = try sampleBuffer(
                format: format,
                payload: Data(repeating: UInt8(truncatingIfNeeded: index + 1), count: 24),
                presentationTimeStamp: CMTime(value: base.value + Int64(index * 1_024 - leading), timescale: 48_000),
                duration: CMTime(value: 1_024, timescale: 48_000)
            )
            if index == 0 { setTrim(buffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, samples: leading) }
            if index == bufferCount - 1 { setTrim(buffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, samples: trailing) }
            let outputTiming = try WriterInputOutputTiming.settingExplicit(
                CMTime(
                    value: base.value + Int64(index * 1_024) - (index == 0 ? 0 : Int64(leading)),
                    timescale: 48_000
                ), on: buffer)
            buffers.append(buffer)
            outputTimings.append(outputTiming)
        }
        return AACEncodedEpoch(
            identity: identity,
            buffers: buffers,
            realSampleCount: total - leading - trailing,
            totalDecodedFrames: total,
            leadingFrames: leading,
            trailingFrames: trailing,
            actualLeadingPrimeFrames: UInt32(leading),
            actualTrailingPrimeFrames: UInt32(trailing),
            bandwidth: AACBandwidthEvidence(
                configuredBitrate: 160_000,
                payloadCeiling: 200_000,
                fmp4BodyCeiling: 264_000,
                peakPayloadBits: UInt64(bufferCount * 24 * 8),
                accessUnitCount: UInt64(bufferCount),
                requiresWriterBodyAccounting: true
            ),
            packetLease: try workspace.acquire(.aacPackets, bytes: bufferCount * 24),
            formatLease: try workspace.acquire(.nonPayload, bytes: 1_024),
            outputTimings: outputTimings
        )
    }

    static func aacEpoch(
        buffers: [CMSampleBuffer],
        workspace: AACCalibrationWorkspace,
        outputTimings: [WriterInputOutputTiming] = []
    ) throws -> AACEncodedEpoch {
        precondition(!buffers.isEmpty)
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task17-retry-v1"
        )
        let plan = try AACCalibrationPlan.build([request])
        let identity = AACEncoderIdentity(
            plan: plan,
            ordinal: 0,
            request: request,
            nonce: ConverterInstanceNonce()
        )
        let total = buffers.count * 1_024
        return AACEncodedEpoch(
            identity: identity,
            buffers: buffers,
            realSampleCount: total,
            totalDecodedFrames: total,
            leadingFrames: 0,
            trailingFrames: 0,
            actualLeadingPrimeFrames: 0,
            actualTrailingPrimeFrames: 0,
            bandwidth: AACBandwidthEvidence(
                configuredBitrate: 160_000,
                payloadCeiling: 200_000,
                fmp4BodyCeiling: 264_000,
                peakPayloadBits: UInt64(buffers.count * 24 * 8),
                accessUnitCount: UInt64(buffers.count),
                requiresWriterBodyAccounting: true
            ),
            packetLease: try workspace.acquire(.aacPackets, bytes: buffers.count * 24),
            formatLease: try workspace.acquire(.nonPayload, bytes: 1_024),
            outputTimings: outputTimings
        )
    }

    static func replacingAACCounts(
        _ epoch: AACEncodedEpoch,
        totalDecodedFrames: Int
    ) -> AACEncodedEpoch {
        AACEncodedEpoch(
            identity: epoch.identity,
            buffers: epoch.buffers,
            realSampleCount: epoch.realSampleCount,
            totalDecodedFrames: totalDecodedFrames,
            leadingFrames: epoch.leadingFrames,
            trailingFrames: epoch.trailingFrames,
            actualLeadingPrimeFrames: epoch.actualLeadingPrimeFrames,
            actualTrailingPrimeFrames: epoch.actualTrailingPrimeFrames,
            bandwidth: epoch.bandwidth,
            packetLease: epoch.packetLease,
            formatLease: epoch.formatLease,
            outputTimings: epoch.outputTimings
        )
    }

    static func aacCoordinator(
        epoch: AACEncodedEpoch,
        writer: SegmentedFMP4Writer,
        epochStart: CMTime = CMTime(value: 10, timescale: 1)
    ) throws -> SegmentBoundaryCoordinator {
        let boundary = try XCTUnwrap(Task17BoundaryRegistry.shared.boundary(for: writer.binding.writerIdentity))
        do {
            try boundary.registerAudioRendition(
                writer.binding.renditionIdentity,
                accessUnit: .aac(sampleRate: 48_000),
                firstEffectiveStart: epochStart
            )
        } catch SegmentBoundaryFailure.duplicateRendition {
            // 同一正式 session 的后续 epoch 沿用既有 rendition 注册。
        }
        return boundary
    }

    static func compressedTicket(
        accessUnit: CompressedAudioAccessUnit,
        writer: SegmentedFMP4Writer
    ) throws -> SegmentBoundaryAppendTicket {
        let boundary = try XCTUnwrap(Task17BoundaryRegistry.shared.boundary(for: writer.binding.writerIdentity))
        let kind: SegmentAudioAccessUnitKind = accessUnit.codec == .ac3
            ? .ac3(sampleRate: accessUnit.sampleRate)
            : .eac3Aggregated(
                sampleRate: accessUnit.sampleRate,
                sampleCount: accessUnit.sampleCount
            )
        try boundary.registerAudioRendition(
            writer.binding.renditionIdentity,
            accessUnit: kind,
            firstEffectiveStart: accessUnit.presentationStart
        )
        return try boundary.issueCompressedAudioAppend(
            for: accessUnit,
            writerBinding: writer.binding
        )
    }

    static func realAACEncodedEpoch() async throws -> AACEncodedEpoch {
        let calibrator = AACPrimingCalibrator()
        let request = try AACRenditionRequest(
            layout: RenditionAudioLayout(labels: [.l, .r]),
            capabilityVersion: "task17-real-v1"
        )
        let receipt = try await calibrator.calibrate(plan: try AACCalibrationPlan.build([request]))
        let encoder = try XCTUnwrap(receipt.encoders.first)
        var samples: [Float] = []
        samples.reserveCapacity(8_192 * 2)
        for frame in 0..<8_192 {
            let value = sin(Float(frame) * 0.03125) * 0.25
            samples.append(value)
            samples.append(value)
        }
        return try encoder.encodeEpoch(samples)
    }

    static func realH264Sample(
        presentationTimeStamp: CMTime = .zero,
        duration: CMTime = CMTime(value: 1, timescale: 24)
    ) throws -> VideoFixture {
        let sps = AssemblerTestFixtures.h264SPS
        let pps = AssemblerTestFixtures.h264PPS
        var format: CMFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                var pointers: [UnsafePointer<UInt8>] = [
                    spsBytes.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBytes.bindMemory(to: UInt8.self).baseAddress!,
                ]
                var sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        try check(status)
        let resolved = try XCTUnwrap(format)
        let sample = try sampleBuffer(
            format: resolved,
            payload: Data([0, 0, 0, 2, 0x65, 0x80]),
            presentationTimeStamp: presentationTimeStamp,
            duration: duration
        )
        return VideoFixture(format: resolved, sample: sample)
    }

    static func videoOutput(
        fixture: VideoFixture,
        generation: UInt64,
        accessUnitID: UInt64,
        sequenceNumber: UInt64
    ) -> HLSVideoEncodedOutput {
        let identity = VideoEncodingFrameIdentity(
            generation: .init(rawValue: generation),
            accessUnitID: accessUnitID,
            sequenceNumber: sequenceNumber
        )
        return HLSVideoEncodedOutput(
            sourceIdentity: identity,
            sampleBuffer: fixture.sample,
            presentationOrigin: .raw,
            inputFormatSignature: VideoEncodingInputFormatSignature(
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                width: 16,
                height: 16,
                bitDepth: 8,
                range: .video,
                primaries: .bt709,
                transfer: .bt709,
                matrix: .bt709,
                cleanAperture: nil,
                sampleAspectRatio: MediaRational(num: 1, den: 1),
                chromaLocation: .init(topField: "Left", bottomField: "Left"),
                masteringDisplayColorVolume: nil,
                contentLightLevelInfo: nil
            ),
            hardwareProof: VTHardwareEncoderProof(
                sessionID: .init(rawValue: generation + 1_000),
                generation: identity.generation,
                firstOutputIdentity: identity,
                profile: .h264High
            )
        )
    }

    static func shiftOutputPTS(_ buffer: CMSampleBuffer, by delta: Int64) throws {
        let current = CMSampleBufferGetOutputPresentationTimeStamp(buffer)
        try check(CMSampleBufferSetOutputPresentationTimeStamp(
            buffer,
            newValue: CMTime(value: current.value + delta, timescale: current.timescale)
        ))
    }

    static func setVideoNotSync(_ buffer: CMSampleBuffer, _ value: Bool) throws {
        guard let raw = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
              let first = (raw as NSArray).firstObject as? NSMutableDictionary else {
            throw SegmentBoundaryFailure.ticketMismatch
        }
        first.setObject(value, forKey: kCMSampleAttachmentKey_NotSync as NSString)
    }

    static func replacePayload(_ buffer: CMSampleBuffer, with payload: Data) throws {
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
        guard CMBlockBufferGetDataLength(block) == payload.count else {
            throw SegmentBoundaryFailure.ticketMismatch
        }
        try payload.withUnsafeBytes {
            try check(CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: payload.count
            ))
        }
    }

    /// Read-only parser for the actual native callback's moof/mfhd; never rewrites bytes.
    static func movieFragmentSequence(in data: Data) throws -> UInt32 {
        func read32(_ offset: Int) -> UInt32 {
            data[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        func boxes(_ range: Range<Int>) throws -> [(type: String, payload: Int, end: Int)] {
            var result: [(String, Int, Int)] = []
            var offset = range.lowerBound
            while offset < range.upperBound {
                guard range.upperBound - offset >= 8 else {
                    throw SegmentedFMP4WriterFailure.systemFailure
                }
                let size = Int(read32(offset))
                guard size >= 8, size <= range.upperBound - offset else {
                    throw SegmentedFMP4WriterFailure.systemFailure
                }
                result.append((String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self),
                               offset + 8, offset + size))
                offset += size
            }
            return result
        }
        let fragments = try boxes(0..<data.count).filter { $0.type == "moof" }
        XCTAssertEqual(fragments.count, 1)
        let fragment = try XCTUnwrap(fragments.first)
        let headers = try boxes(fragment.payload..<fragment.end).filter { $0.type == "mfhd" }
        XCTAssertEqual(headers.count, 1)
        let header = try XCTUnwrap(headers.first)
        guard header.end - header.payload == 8 else {
            throw SegmentedFMP4WriterFailure.systemFailure
        }
        return read32(header.payload + 4)
    }

    static func hasTopLevelMarker(_ marker: String, in data: Data) -> Bool {
        data.range(of: Data(marker.utf8)) != nil
    }

    static func setTrim(_ buffer: CMSampleBuffer, key: CFString, samples: Int) {
        CMSetAttachment(
            buffer,
            key: key,
            value: CMTimeCopyAsDictionary(
                CMTime(value: Int64(samples), timescale: 48_000),
                allocator: kCFAllocatorDefault
            )!,
            attachmentMode: kCMAttachmentMode_ShouldPropagate
        )
    }

    static func removeTrim(_ buffer: CMSampleBuffer, key: CFString) { CMRemoveAttachment(buffer, key: key) }

    static func mutatedDirectAdmissions(seed: UInt64) -> [AudioBranchAdmissionIdentity] {
        let owner = compressedOwner(seed: seed)
        return [
            .directCompressed(compressedOwner(seed: seed + 1), branchGeneration: seed + 10, admissionFenceRevision: seed + 11),
            .directCompressed(owner, branchGeneration: seed + 12, admissionFenceRevision: seed + 11),
            .directCompressed(owner, branchGeneration: seed + 10, admissionFenceRevision: seed + 12),
            .eac3Aggregation(owner, branchGeneration: seed + 10, admissionFenceRevision: seed + 11),
        ]
    }

    static func compressedOwner(seed: UInt64) -> CompressedAudioBranchOwnerIdentity {
        .audioVideo(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: seed),
            itemGeneration: .init(rawValue: seed + 1),
            mediaEpoch: .init(rawValue: seed + 2),
            publicationParticipantID: .init(rawValue: seed + 3),
            renditionIdentity: .init(rawValue: seed + 4)
        )
    }

    static func controlExecutor() -> PlaybackControlExecutor {
        PlaybackControlExecutor(
            allocator: PlaybackIdentityAllocator(),
            applyIngress: { _ in .applied },
            applyTerminalIngress: { _ in },
            applyOutputControl: { _, _ in .rejected }
        )
    }

    static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw AACRenditionFailure.framework(status) }
    }
}

final class Task17AC3Harness {
    let coordinator: AudioServiceSemanticCoordinator
    let admission: AudioBranchAdmissionIdentity
    private let source: AudioTrackDescriptor
    private let seed: UInt64
    private let sampleRate: Int32
    private let frame: Data
    private let channelCount: Int32
    private let nativeMask: UInt64
    private var nextIdentity: UInt64
    private var nextBundleNonce: UInt64
    private var timeline: HLSTimelineCoordinator?
    private var cachedAuthorization: CompressedAudioCandidatePlanAuthorization?

    convenience init(seed: UInt64, fixtureFrame: Data? = nil) throws {
        try self.init(
            seed: seed,
            admission: .directCompressed(
                Task17Fixtures.compressedOwner(seed: seed),
                branchGeneration: seed + 10,
                admissionFenceRevision: seed + 11
            ),
            fixtureFrame: fixtureFrame
        )
    }

    init(
        seed: UInt64,
        admission: AudioBranchAdmissionIdentity,
        sampleRate: Int32 = 48_000,
        fixtureFrame: Data? = nil
    ) throws {
        guard case .directCompressed = admission else {
            throw AudioServiceSemanticFailure.invalidInputUnit
        }
        guard let fscod = [48_000: UInt8(0), 44_100: 1, 32_000: 2][sampleRate] else {
            throw AudioServiceSemanticFailure.invalidInputUnit
        }
        self.seed = seed
        self.sampleRate = sampleRate
        let frame = fixtureFrame ?? AssemblerTestFixtures.syntheticAC3Frame(
            fscod: fscod, frmsizecod: 20, bsmod: 0)
        let inspected = try AC3FrameInspector.inspect(frame)
        guard inspected.sampleRate == sampleRate,
              inspected.channelCount == (fixtureFrame == nil ? 2 : 6) else {
            throw AudioServiceSemanticFailure.invalidInputUnit
        }
        self.frame = frame
        channelCount = inspected.channelCount
        nativeMask = fixtureFrame == nil ? 3 : 0x60F
        nextIdentity = seed + 100
        nextBundleNonce = seed + 500
        source = AudioTrackDescriptor(
            streamIndex: 1,
            codec: .ac3,
            timeBase: MediaRational(num: 1, den: 48_000)!,
            sampleRate: sampleRate,
            channelLayout: .init(channelCount: channelCount, nativeMask: nativeMask),
            extradata: Data(),
            metadata: .init(role: .main, service: .independentMain, dispositions: [.default])
        )
        self.admission = admission
        coordinator = AudioServiceSemanticCoordinator(
            source: source,
            sourceTrackIdentity: .init(streamIndex: 1, trackNonce: seed + 20),
            inputFormatGeneration: .init(rawValue: seed + 21),
            allocator: PlaybackIdentityAllocator(),
            compressedOutputAdmissionAuthority: admission,
            sharedControlExecutor: Task17Fixtures.controlExecutor()
        )
        let first = makeUnit(
            bytes: frame,
            presentationTimeStamp: .zero
        )
        _ = try coordinator.establishReceipt(selectedProgramID: 7, firstInputUnit: first)
    }

    func makeAccessUnit(presentationTimeStamp: CMTime) throws -> CompressedAudioAccessUnit {
        let bytes = frame
        let unit = makeUnit(bytes: bytes, presentationTimeStamp: presentationTimeStamp)
        let validation = try coordinator.installValidation(for: unit)
        let proof = try coordinator.makeProof(for: unit, validationNonce: validation)
        let outcome = coordinator.admit(
            proof,
            ownership: AudioServiceInputUnitOwnership()
        )
        let admitted: AdmittedAudioServiceInputUnitProof
        switch outcome {
        case let .admitted(value): admitted = value
        case let .failed(failure): throw failure
        case .ignored: throw AudioServiceSemanticFailure.staleProof
        }
        let authorization = try makeAuthorization(
            origin: presentationTimeStamp,
            frame: bytes)
        guard try coordinator.registerEligibleCompressedPlan(authorization, for: admitted),
              let lease = try coordinator.issueAudioServiceBranchLease(for: admitted, admission: admission) else {
            throw AudioServiceSemanticFailure.staleProof
        }
        defer { nextBundleNonce += 1 }
        let accessUnit = try AC3DirectAccessUnitBuilder(
            coordinator: coordinator,
            authorization: authorization
        ).makeAccessUnit(
            inputUnit: unit,
            admittedProof: admitted,
            directLease: lease,
            bundleNonce: .init(rawValue: nextBundleNonce)
        )
        XCTAssertTrue(coordinator.retireAdmittedProof(admitted))
        return accessUnit
    }

    private func makeAuthorization(
        origin: CMTime,
        frame: Data
    ) throws -> CompressedAudioCandidatePlanAuthorization {
        if let cachedAuthorization { return cachedAuthorization }
        let binding = try XCTUnwrap(coordinator.bindCompressedOutputPlan())
        let parserSampleRate = sampleRate
        let parserChannelCount = channelCount
        let parserNativeMask = nativeMask
        let parser = ScriptedFFmpegParserFactory { handle, _, bytes, pts, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedAudioFrame(
                bytes: bytes,
                pts: pts,
                sampleRate: parserSampleRate,
                channels: parserChannelCount,
                frameSamples: 1_536,
                nativeMask: parserNativeMask
            ))
        }
        let value = HLSTimelineCoordinator(
            parserFactory: parser,
            compressedAudioOutputPlanBinding: binding
        )
        _ = try value.consume(.tracks(DemuxTrackSet(selectedProgramID: 7, video: nil, audio: source)))
        _ = try value.consume(.packet(DemuxPacket(
            streamIndex: 1,
            codec: .audio(.ac3),
            data: frame,
            presentationTimeStamp: origin,
            decodeTimeStamp: .invalid,
            duration: .invalid,
            isKey: false,
            isCorrupt: false
        )))
        timeline = value
        let authorization = try XCTUnwrap(coordinator.authorizeCompressedCandidate(
            try XCTUnwrap(value.makeCompressedAudioCandidatePlan())
        ))
        cachedAuthorization = authorization
        return authorization
    }

    private func makeUnit(bytes: Data, presentationTimeStamp: CMTime) -> AudioServiceInputUnit {
        defer { nextIdentity += 1 }
        return try! AudioServiceInputUnit(
            identity: .init(rawValue: nextIdentity),
            backing: AudioServiceInputBacking(identity: .init(rawValue: nextIdentity + 10_000), bytes: bytes),
            byteRange: AudioServiceByteRange(offset: 0, length: bytes.count)!,
            presentationTimeStamp: presentationTimeStamp,
            parserSampleCount: 1_536,
            parserSampleRate: sampleRate,
            parserChannelLayout: .init(channelCount: channelCount, nativeMask: nativeMask),
            containerMarkedCorrupt: false
        )
    }
}

struct Task17EAC3Member {
    let unit: AudioServiceInputUnit
    let proof: AdmittedAudioServiceInputUnitProof
    let lease: AudioServiceBranchLease
}

final class Task17EAC3Harness {
    let coordinator: AudioServiceSemanticCoordinator
    let admission: AudioBranchAdmissionIdentity
    private let source: AudioTrackDescriptor
    private let seed: UInt64
    private let fixtureFrames: [Data]?
    private let channelCount: Int32
    private let nativeMask: UInt64
    private var nextIdentity: UInt64
    private var timeline: HLSTimelineCoordinator?
    private var leases: [AudioServiceBranchLeaseIdentity] = []
    private let aggregationAllocator = PlaybackIdentityAllocator()
    private var cachedAuthorization: CompressedAudioCandidatePlanAuthorization?

    var states: [AudioServiceBranchLeaseState?] {
        leases.map(coordinator.branchLeaseState)
    }

    convenience init(seed: UInt64, fixtureFrames: [Data]? = nil) throws {
        try self.init(
            seed: seed,
            admission: .eac3Aggregation(
                Task17Fixtures.compressedOwner(seed: seed),
                branchGeneration: seed + 10,
                admissionFenceRevision: seed + 11
            ),
            fixtureFrames: fixtureFrames
        )
    }

    init(seed: UInt64, admission: AudioBranchAdmissionIdentity, fixtureFrames: [Data]? = nil) throws {
        guard case .eac3Aggregation = admission else {
            throw AudioServiceSemanticFailure.invalidInputUnit
        }
        self.seed = seed
        self.fixtureFrames = fixtureFrames
        channelCount = fixtureFrames == nil ? 2 : 6
        nativeMask = fixtureFrames == nil ? 3 : 0x60F
        if let fixtureFrames {
            guard fixtureFrames.count == 6 else { throw AudioServiceSemanticFailure.invalidInputUnit }
            for (index, bytes) in fixtureFrames.enumerated() {
                let inspection = try EAC3FrameInspector.inspect(bytes)
                guard inspection.sampleRate == 48_000, inspection.channelCount == 6,
                      inspection.blockCount == 1, inspection.convsync == (index == 0) else {
                    throw AudioServiceSemanticFailure.invalidInputUnit
                }
            }
        }
        nextIdentity = seed + 100
        source = AudioTrackDescriptor(
            streamIndex: 1,
            codec: .eac3,
            timeBase: MediaRational(num: 1, den: 48_000)!,
            sampleRate: 48_000,
            channelLayout: .init(channelCount: channelCount, nativeMask: nativeMask),
            extradata: Data(),
            metadata: .init(role: .main, service: .independentMain, dispositions: [.default])
        )
        self.admission = admission
        coordinator = AudioServiceSemanticCoordinator(
            source: source,
            sourceTrackIdentity: .init(streamIndex: 1, trackNonce: seed + 20),
            inputFormatGeneration: .init(rawValue: seed + 21),
            allocator: PlaybackIdentityAllocator(),
            compressedOutputAdmissionAuthority: admission,
            sharedControlExecutor: Task17Fixtures.controlExecutor()
        )
        let frame = fixtureFrames?.first ?? Task17EAC3Fixture.make(blockCount: 6, convsync: nil)
        _ = try coordinator.establishReceipt(
            selectedProgramID: 7,
            firstInputUnit: makeUnit(bytes: frame, blockCount: fixtureFrames == nil ? 6 : 1, presentationTimeStamp: .zero)
        )
    }

    func makeSixMemberAccessUnit(presentationBase: CMTime = .zero) throws -> CompressedAudioAccessUnit {
        let frame = fixtureFrames?.first ?? Task17EAC3Fixture.make(blockCount: 6, convsync: nil)
        let authorization = try makeAuthorization(
            frame: frame,
            origin: presentationBase)
        let assembler = EAC3AccessUnitAssembler(
            coordinator: coordinator,
            authorization: authorization,
            allocator: aggregationAllocator
        )
        var output: CompressedAudioAccessUnit?
        var admittedProofs: [AdmittedAudioServiceInputUnitProof] = []
        for index in 0..<6 {
            let bytes = fixtureFrames?[index] ?? Task17EAC3Fixture.make(blockCount: 1, convsync: index == 0)
            let unit = makeUnit(
                bytes: bytes,
                blockCount: 1,
                presentationTimeStamp: CMTimeAdd(
                    presentationBase,
                    CMTime(value: Int64(index * 256), timescale: 48_000)
                )
            )
            let validation = try coordinator.installValidation(for: unit)
            let rawProof = try coordinator.makeProof(for: unit, validationNonce: validation)
            let outcome = coordinator.admit(
                rawProof,
                ownership: AudioServiceInputUnitOwnership()
            )
            let proof: AdmittedAudioServiceInputUnitProof
            switch outcome {
            case let .admitted(value): proof = value
            case let .failed(failure): throw failure
            case .ignored: throw AudioServiceSemanticFailure.staleProof
            }
            guard try coordinator.registerEligibleCompressedPlan(authorization, for: proof),
            let lease = try coordinator.issueAudioServiceBranchLease(for: proof, admission: admission) else {
                throw AudioServiceSemanticFailure.staleProof
            }
            leases.append(lease.identity)
            admittedProofs.append(proof)
            output = try assembler.append(
                inputUnit: unit,
                admittedProof: proof,
                aggregationLease: lease
            )
        }
        let accessUnit = try XCTUnwrap(output)
        for proof in admittedProofs {
            XCTAssertTrue(coordinator.retireAdmittedProof(proof))
        }
        return accessUnit
    }

    private func makeAuthorization(frame: Data, origin: CMTime) throws -> CompressedAudioCandidatePlanAuthorization {
        if let cachedAuthorization { return cachedAuthorization }
        let binding = try XCTUnwrap(coordinator.bindCompressedOutputPlan())
        let parserChannelCount = channelCount
        let parserNativeMask = nativeMask
        let parserSampleCount: Int32 = fixtureFrames == nil ? 1_536 : 256
        let parser = ScriptedFFmpegParserFactory { handle, _, bytes, pts, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedAudioFrame(
                bytes: bytes,
                pts: pts,
                sampleRate: 48_000,
                channels: parserChannelCount,
                frameSamples: parserSampleCount,
                nativeMask: parserNativeMask
            ))
        }
        let value = HLSTimelineCoordinator(
            parserFactory: parser,
            compressedAudioOutputPlanBinding: binding
        )
        _ = try value.consume(.tracks(DemuxTrackSet(selectedProgramID: 7, video: nil, audio: source)))
        _ = try value.consume(.packet(DemuxPacket(
            streamIndex: 1,
            codec: .audio(.eac3),
            data: frame,
            presentationTimeStamp: origin,
            decodeTimeStamp: .invalid,
            duration: .invalid,
            isKey: false,
            isCorrupt: false
        )))
        timeline = value
        let authorization = try XCTUnwrap(coordinator.authorizeCompressedCandidate(
            try XCTUnwrap(value.makeCompressedAudioCandidatePlan())
        ))
        cachedAuthorization = authorization
        return authorization
    }

    private func makeUnit(
        bytes: Data,
        blockCount: Int,
        presentationTimeStamp: CMTime
    ) -> AudioServiceInputUnit {
        defer { nextIdentity += 1 }
        return try! AudioServiceInputUnit(
            identity: .init(rawValue: nextIdentity),
            backing: AudioServiceInputBacking(identity: .init(rawValue: nextIdentity + 10_000), bytes: bytes),
            byteRange: AudioServiceByteRange(offset: 0, length: bytes.count)!,
            presentationTimeStamp: presentationTimeStamp,
            parserSampleCount: Int32(blockCount * 256),
            parserSampleRate: 48_000,
            parserChannelLayout: .init(channelCount: channelCount, nativeMask: nativeMask),
            containerMarkedCorrupt: false
        )
    }
}

enum Task17EAC3Fixture {
    static func make(blockCount: Int, convsync: Bool?, byteCount: Int = 16) -> Data {
        var bits = Task17EAC3BitWriter()
        bits.write(0x0B77, count: 16)
        bits.write(0, count: 2)
        bits.write(0, count: 3)
        bits.write(UInt64(byteCount / 2 - 1), count: 11)
        bits.write(0, count: 2)
        bits.write(UInt64([1: 0, 2: 1, 3: 2, 6: 3][blockCount]!), count: 2)
        bits.write(2, count: 3)
        bits.write(0, count: 1)
        bits.write(16, count: 5)
        bits.write(0, count: 5)
        bits.write(0, count: 1)
        bits.write(0, count: 1)
        bits.write(1, count: 1)
        bits.write(0, count: 3)
        bits.write(0, count: 1)
        bits.write(1, count: 1)
        bits.write(0, count: 2)
        bits.write(0, count: 2)
        bits.write(0, count: 1)
        bits.write(0, count: 1)
        if blockCount < 6 { bits.write(convsync == true ? 1 : 0, count: 1) }
        bits.write(0, count: 1)
        return bits.data(paddedTo: byteCount)
    }
}

struct Task22VideoBitWriter {
    private var bytes: [UInt8] = []
    private var bitCount = 0

    mutating func write(_ value: UInt64, _ count: Int) {
        for offset in stride(from: count - 1, through: 0, by: -1) {
            if bitCount.isMultiple(of: 8) { bytes.append(0) }
            bytes[bytes.count - 1] |= UInt8((value >> UInt64(offset)) & 1)
                << UInt8(7 - bitCount % 8)
            bitCount += 1
        }
    }

    mutating func writeUE(_ value: UInt32) {
        let code = UInt64(value) + 1
        let width = 64 - code.leadingZeroBitCount
        if width > 1 { write(0, width - 1) }
        write(code, width)
    }

    mutating func writeSE(_ value: Int32) {
        let code = value <= 0 ? UInt32(-value) * 2 : UInt32(value) * 2 - 1
        writeUE(code)
    }

    mutating func finishRBSP() -> Data {
        write(1, 1)
        while !bitCount.isMultiple(of: 8) { write(0, 1) }
        return Data(bytes)
    }

    static func escape(_ rbsp: Data) -> Data {
        var result = Data()
        var zeroCount = 0
        for byte in rbsp {
            if zeroCount >= 2, byte <= 3 {
                result.append(3)
                zeroCount = 0
            }
            result.append(byte)
            zeroCount = byte == 0 ? zeroCount + 1 : 0
        }
        return result
    }
}

struct Task17EAC3BitWriter {
    private var bytes: [UInt8] = []
    private var bitCount = 0

    mutating func write(_ value: UInt64, count: Int) {
        for offset in stride(from: count - 1, through: 0, by: -1) {
            if bitCount.isMultiple(of: 8) { bytes.append(0) }
            bytes[bytes.count - 1] |= UInt8((value >> UInt64(offset)) & 1) << UInt8(7 - bitCount % 8)
            bitCount += 1
        }
    }

    func data(paddedTo byteCount: Int) -> Data {
        Data(bytes + Array(repeating: 0, count: byteCount - bytes.count))
    }
}

func assertWriterThrowsError<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath, line: UInt = #line,
    _ errorHandler: (any Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected writer operation to throw. \(message())", file: file, line: line)
    } catch { errorHandler(error) }
}

func assertWriterNoThrow<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath, line: UInt = #line
) async {
    do { _ = try await expression() }
    catch { XCTFail("Unexpected writer error: \(error). \(message())", file: file, line: line) }
}

func assertWriterEqual<T: Equatable>(
    _ expression: @autoclosure () async throws -> T, _ expected: T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath, line: UInt = #line
) async throws {
    let actual = try await expression()
    XCTAssertEqual(actual, expected, message(), file: file, line: line)
}
