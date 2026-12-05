// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

/// 构造合成 E-AC-3 同步帧的共享夹具（被 Playback Core 与 HLS 测试共同复用）。
func syntheticEAC3Frame(
    blockCount: Int = 6,
    streamType: UInt8 = 0,
    bsmod: UInt8 = 0,
    hasInfoMetadata: Bool = true,
    hasJOC: Bool = false
) -> Data {
    EAC3SemanticFixture.make(
        sampleRate: 48_000,
        blockCount: blockCount,
        streamType: streamType,
        substreamID: 0,
        bsid: 16,
        bsmod: bsmod,
        audioCodingMode: 2,
        hasLFE: false,
        hasInfoMetadata: hasInfoMetadata,
        hasJOC: hasJOC
    )
}

enum EAC3SemanticFixture {
    static func make(
        sampleRate: Int32,
        blockCount: Int,
        streamType: UInt8,
        substreamID: UInt8,
        bsid: UInt8,
        bsmod: UInt8,
        audioCodingMode: UInt8,
        hasLFE: Bool,
        hasInfoMetadata: Bool,
        hasJOC: Bool
    ) -> Data {
        precondition([1, 2, 3, 6].contains(blockCount))
        let byteCount = 16
        var bits = EAC3SemanticBitWriter()
        bits.write(0x0B77, count: 16)
        bits.write(UInt64(streamType), count: 2)
        bits.write(UInt64(substreamID), count: 3)
        bits.write(UInt64(byteCount / 2 - 1), count: 11)
        if let fscod = [48_000: 0, 44_100: 1, 32_000: 2][sampleRate] {
            bits.write(UInt64(fscod), count: 2)
            let blockCode = [1: 0, 2: 1, 3: 2, 6: 3][blockCount]!
            bits.write(UInt64(blockCode), count: 2)
        } else {
            precondition(blockCount == 6)
            let fscod2 = [24_000: 0, 22_050: 1, 16_000: 2][sampleRate]!
            bits.write(3, count: 2)
            bits.write(UInt64(fscod2), count: 2)
        }
        bits.write(UInt64(audioCodingMode), count: 3)
        bits.write(hasLFE ? 1 : 0, count: 1)
        bits.write(UInt64(bsid), count: 5)
        bits.write(0, count: 5) // dialnorm
        bits.write(0, count: 1) // compre
        if streamType == 1 { bits.write(0, count: 1) } // chanmape
        bits.write(0, count: 1) // mixmdate
        bits.write(hasInfoMetadata ? 1 : 0, count: 1) // infomdate
        if hasInfoMetadata {
            bits.write(UInt64(bsmod), count: 3)
            bits.write(0, count: 1) // copyrightb
            bits.write(1, count: 1) // origbs
            if audioCodingMode == 2 {
                bits.write(0, count: 2) // dsurmod
                bits.write(0, count: 2) // dheadphonmod
            }
            if audioCodingMode >= 6 { bits.write(0, count: 2) }
            if audioCodingMode == 0 { bits.write(0, count: 2) }
            bits.write(0, count: 1) // audprodie
            if audioCodingMode == 0 { bits.write(0, count: 1) }
            bits.write(0, count: 1) // sourcefscod
        }
        if streamType == 0, blockCount < 6 { bits.write(1, count: 1) }
        if streamType == 2 { bits.write(0, count: 6) } // frmsizecod
        bits.write(hasJOC ? 1 : 0, count: 1) // addbsie
        if hasJOC {
            bits.write(1, count: 6) // addbsil: extension byte + complexity byte
            bits.write(1, count: 8) // extension type A flag is the least-significant bit
            bits.write(1, count: 8) // complexity index
        }
        return bits.data(paddedTo: byteCount)
    }
}

typealias EAC3SemanticBitWriter = BitstreamTestWriter

// MARK: - AC-3 Compressed Origin Harness

enum CompressedAudioOwnerKind: Equatable {
    case audioVideo
    case audioOnly
}

struct AC3CompressedAudioMember {
    let unit: AudioServiceInputUnit
    let proof: AdmittedAudioServiceInputUnitProof
    let lease: AudioServiceBranchLease
    let authorization: CompressedAudioCandidatePlanAuthorization
}

struct UnregisteredAC3Member {
    let unit: AudioServiceInputUnit
    let proof: AdmittedAudioServiceInputUnitProof
}

final class AC3CompressedAudioHarness {
    let coordinator: AudioServiceSemanticCoordinator
    let sharedControlExecutor: PlaybackControlExecutor?
    let admission: AudioBranchAdmissionIdentity
    let aggregationAdmission: AudioBranchAdmissionIdentity
    private let source: AudioTrackDescriptor
    private let fscod: UInt8
    private let ownerSeed: UInt64
    private let ownerKind: CompressedAudioOwnerKind
    private var nextIdentity: UInt64

    var timelineTracks: DemuxTrackSet {
        DemuxTrackSet(selectedProgramID: 7, video: nil, audio: source)
    }

    init(
        sampleRate: Int32,
        fscod: UInt8,
        ownerSeed: UInt64,
        ownerKind: CompressedAudioOwnerKind = .audioVideo,
        admissionAuthority: AudioBranchAdmissionIdentity? = nil,
        usesSharedControlExecutor: Bool = true
    ) throws {
        self.fscod = fscod
        self.ownerSeed = ownerSeed
        self.ownerKind = ownerKind
        nextIdentity = ownerSeed + 100
        source = AudioTrackDescriptor(
            streamIndex: 1,
            codec: .ac3,
            timeBase: MediaRational(num: 1, den: sampleRate)!,
            sampleRate: sampleRate,
            channelLayout: .init(channelCount: 2, nativeMask: 3),
            extradata: Data(),
            metadata: .init(role: .main, service: .independentMain, dispositions: [.default])
        )
        let owner = Self.owner(kind: ownerKind, seed: ownerSeed)
        admission = .directCompressed(
            owner,
            branchGeneration: ownerSeed + 10,
            admissionFenceRevision: ownerSeed + 11
        )
        aggregationAdmission = .eac3Aggregation(
            owner,
            branchGeneration: ownerSeed + 10,
            admissionFenceRevision: ownerSeed + 11
        )
        sharedControlExecutor = usesSharedControlExecutor
            ? Self.makeControlExecutor()
            : nil
        coordinator = AudioServiceSemanticCoordinator(
            source: source,
            sourceTrackIdentity: .init(streamIndex: 1, trackNonce: ownerSeed + 1),
            inputFormatGeneration: .init(rawValue: ownerSeed + 2),
            allocator: PlaybackIdentityAllocator(),
            compressedOutputAdmissionAuthority: admissionAuthority ?? admission,
            sharedControlExecutor: sharedControlExecutor
        )
        let receiptBytes = AssemblerTestFixtures.syntheticAC3Frame(fscod: fscod, frmsizecod: 20, bsmod: 0)
        let receiptUnit = makeUnit(bytes: receiptBytes, presentationTimeStamp: .zero)
        _ = try coordinator.establishReceipt(selectedProgramID: 7, firstInputUnit: receiptUnit)
    }

    func makeMember(
        fscod: UInt8,
        frmsizecod: UInt8,
        acmod: UInt8 = 2,
        presentationTimeStamp: CMTime,
        admission: AudioBranchAdmissionIdentity? = nil
    ) throws -> AC3CompressedAudioMember {
        let bytes = AssemblerTestFixtures.syntheticAC3Frame(
            fscod: fscod,
            frmsizecod: frmsizecod,
            bsid: 8,
            bsmod: 0,
            acmod: acmod,
            lfeon: false
        )
        let unit = makeUnit(bytes: bytes, presentationTimeStamp: presentationTimeStamp)
        let nonce = try coordinator.installValidation(for: unit)
        let proof = try coordinator.makeProof(for: unit, validationNonce: nonce)
        guard case let .admitted(admitted) = coordinator.admit(
            proof,
            ownership: AudioServiceInputUnitOwnership()
        ) else {
            throw coordinator.failure ?? AudioServiceSemanticFailure.staleProof
        }
        let selectedAdmission = admission ?? self.admission
        let existingAuthorization = coordinator.withAudioServiceCAS {
            coordinator.audioServiceLeaseState.branchGates.first {
                $0.admissionIdentity == selectedAdmission
            }?.compressedAuthorization
        }
        let authorization: CompressedAudioCandidatePlanAuthorization
        if let existingAuthorization {
            authorization = existingAuthorization
        } else {
            let timeline = try makeTimeline(origin: presentationTimeStamp)
            let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
            authorization = try XCTUnwrap(coordinator.authorizeCompressedCandidate(plan))
        }
        guard try coordinator.registerEligibleCompressedPlan(authorization, for: admitted),
              let lease = try coordinator.issueAudioServiceBranchLease(
                  for: admitted,
                  admission: selectedAdmission
              ) else {
            throw AudioServiceSemanticFailure.staleProof
        }
        return AC3CompressedAudioMember(
            unit: unit,
            proof: admitted,
            lease: lease,
            authorization: authorization
        )
    }

    func makeTimelineWithoutOrigin() throws -> HLSTimelineCoordinator {
        let binding = try XCTUnwrap(coordinator.bindCompressedOutputPlan())
        let sampleRate = source.sampleRate
        let parserFactory = ScriptedFFmpegParserFactory { handle, _, bytes, pts, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedAudioFrame(
                bytes: bytes,
                pts: pts,
                sampleRate: sampleRate,
                channels: 2,
                frameSamples: 1_536,
                nativeMask: 3
            ))
        }
        let timeline = HLSTimelineCoordinator(
            parserFactory: parserFactory,
            compressedAudioOutputPlanBinding: binding
        )
        _ = try timeline.consume(.tracks(timelineTracks))
        return timeline
    }

    func makeTimeline(origin: CMTime) throws -> HLSTimelineCoordinator {
        let timeline = try makeTimelineWithoutOrigin()
        let frame = AssemblerTestFixtures.syntheticAC3Frame(
            fscod: fscod,
            frmsizecod: 20,
            bsmod: 0
        )
        let events = try timeline.consume(.packet(DemuxPacket(
            streamIndex: source.streamIndex,
            codec: .audio(.ac3),
            data: frame,
            presentationTimeStamp: origin,
            decodeTimeStamp: .invalid,
            duration: .invalid,
            isKey: false,
            isCorrupt: false
        )))
        XCTAssertEqual(events.reduce(into: 0) { count, event in
            if case .originEstablished = event { count += 1 }
        }, 1, "真实完整 AC-3 AU 必须先建立 timeline origin")
        return timeline
    }

    func makeTimelineWithMiddleVideoOrigin() throws -> HLSTimelineCoordinator {
        let binding = try XCTUnwrap(coordinator.bindCompressedOutputPlan())
        let sampleRate = source.sampleRate
        let parserFactory = ScriptedFFmpegParserFactory { handle, _, bytes, pts, dts, _ in
            if handle.handleIndex == 0 {
                try handle.emit(AssemblerTestFixtures.parsedAudioFrame(
                    bytes: bytes,
                    pts: pts,
                    sampleRate: sampleRate,
                    channels: 2,
                    frameSamples: 1_536,
                    nativeMask: 3
                ))
            } else {
                try handle.emit(FFmpegParsedFrame(
                    bytes: bytes,
                    pts: pts,
                    dts: dts,
                    duration: CMTime(value: 1, timescale: 48_000),
                    fieldOrder: Int32(CodedFieldOrder.progressive.rawValue),
                    pictureStructure: Int32(PictureStructure.frame.rawValue),
                    keyFrame: true,
                    repeatPicture: false,
                    topFieldFirst: nil,
                    interlaced: false,
                    sampleRate: 0,
                    channels: 0,
                    frameSamples: 0,
                    channelLayout: nil
                ))
            }
        }
        let video = VideoTrackDescriptor(
            streamIndex: 2,
            codec: .hevc,
            timeBase: MediaRational(num: 1, den: 48_000)!,
            width: 16,
            height: 16,
            videoDelay: 0,
            extradata: Data(),
            frameRate: MediaRational(num: 24, den: 1),
            fieldOrder: .progressive
        )
        let timeline = HLSTimelineCoordinator(
            parserFactory: parserFactory,
            compressedAudioOutputPlanBinding: binding
        )
        _ = try timeline.consume(.tracks(DemuxTrackSet(
            selectedProgramID: 7,
            video: video,
            audio: source
        )))
        let frame = AssemblerTestFixtures.syntheticAC3Frame(
            fscod: fscod,
            frmsizecod: 20,
            bsmod: 0
        )
        _ = try timeline.consume(.packet(DemuxPacket(
            streamIndex: source.streamIndex,
            codec: .audio(.ac3),
            data: frame,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid,
            duration: .invalid,
            isKey: false,
            isCorrupt: false
        )))
        for value in -7 ... -1 {
            _ = try timeline.consume(.packet(DemuxPacket(
                streamIndex: 2,
                codec: .video(.hevc),
                data: AssemblerTestFixtures.hevcAccessUnit(nal: Data([0x02, 0x01, 0x80])),
                presentationTimeStamp: CMTime(value: Int64(value), timescale: 48_000),
                decodeTimeStamp: .invalid,
                duration: CMTime(value: 1, timescale: 48_000),
                isKey: false,
                isCorrupt: false
            )))
        }
        let events = try timeline.consume(.packet(DemuxPacket(
            streamIndex: 2,
            codec: .video(.hevc),
            data: AssemblerTestFixtures.hevcAccessUnit(),
            presentationTimeStamp: CMTime(value: 1, timescale: 48_000),
            decodeTimeStamp: .invalid,
            duration: CMTime(value: 1, timescale: 48_000),
            isKey: true,
            isCorrupt: false
        )))
        XCTAssertEqual(events.reduce(into: 0) { count, event in
            if case .originEstablished = event { count += 1 }
        }, 1, "视频 IDR 必须在完整 AC-3 AU 中间建立真实 timeline origin")
        return timeline
    }

    func makeUnregisteredMember(
        fscod: UInt8,
        frmsizecod: UInt8,
        presentationTimeStamp: CMTime,
        ownership: AudioServiceInputUnitOwnership = AudioServiceInputUnitOwnership()
    ) throws -> UnregisteredAC3Member {
        let bytes = AssemblerTestFixtures.syntheticAC3Frame(
            fscod: fscod,
            frmsizecod: frmsizecod,
            bsid: 8,
            bsmod: 0,
            acmod: 2,
            lfeon: false
        )
        let unit = makeUnit(bytes: bytes, presentationTimeStamp: presentationTimeStamp)
        let nonce = try coordinator.installValidation(for: unit)
        let proof = try coordinator.makeProof(for: unit, validationNonce: nonce)
        guard case let .admitted(admitted) = coordinator.admit(
            proof,
            ownership: ownership
        ) else {
            throw coordinator.failure ?? AudioServiceSemanticFailure.staleProof
        }
        return UnregisteredAC3Member(unit: unit, proof: admitted)
    }

    func build(
        member: AC3CompressedAudioMember,
        admission: AudioBranchAdmissionIdentity,
        bundleNonce: UInt64
    ) throws -> CompressedAudioAccessUnit {
        try AC3DirectAccessUnitBuilder(
            coordinator: coordinator,
            authorization: member.authorization
        ).makeAccessUnit(
            inputUnit: member.unit,
            admittedProof: member.proof,
            directLease: member.lease,
            bundleNonce: .init(rawValue: bundleNonce)
        )
    }

    func mutatedAdmissions() -> [AudioBranchAdmissionIdentity] {
        let seed = ownerSeed
        let expectedOwner = Self.owner(kind: ownerKind, seed: seed)
        var owners = [
            Self.owner(kind: ownerKind == .audioVideo ? .audioOnly : .audioVideo, seed: seed),
            Self.owner(kind: ownerKind, seed: seed, lifecycleDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, itemDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, mediaDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, participantDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, renditionDelta: 1),
        ]
        if ownerKind == .audioOnly {
            owners.append(Self.owner(kind: ownerKind, seed: seed, selectionDelta: 1))
            owners.append(Self.owner(kind: ownerKind, seed: seed, candidateDelta: 1))
        }
        var admissions = owners.map {
            AudioBranchAdmissionIdentity.directCompressed(
                $0,
                branchGeneration: seed + 10,
                admissionFenceRevision: seed + 11
            )
        }
        admissions.append(.directCompressed(
            expectedOwner,
            branchGeneration: seed + 12,
            admissionFenceRevision: seed + 11
        ))
        admissions.append(.directCompressed(
            expectedOwner,
            branchGeneration: seed + 10,
            admissionFenceRevision: seed + 12
        ))
        return admissions
    }

    private func makeUnit(bytes: Data, presentationTimeStamp: CMTime) -> AudioServiceInputUnit {
        defer { nextIdentity += 1 }
        return try! AudioServiceInputUnit(
            identity: .init(rawValue: nextIdentity),
            backing: AudioServiceInputBacking(identity: .init(rawValue: nextIdentity + 10_000), bytes: bytes),
            byteRange: AudioServiceByteRange(offset: 0, length: bytes.count)!,
            presentationTimeStamp: presentationTimeStamp,
            parserSampleCount: 1_536,
            parserSampleRate: source.sampleRate,
            parserChannelLayout: .init(channelCount: 2, nativeMask: 3),
            containerMarkedCorrupt: false
        )
    }

    private static func owner(
        kind: CompressedAudioOwnerKind,
        seed: UInt64,
        lifecycleDelta: UInt64 = 0,
        selectionDelta: UInt64 = 0,
        candidateDelta: UInt64 = 0,
        itemDelta: UInt64 = 0,
        mediaDelta: UInt64 = 0,
        participantDelta: UInt64 = 0,
        renditionDelta: UInt64 = 0
    ) -> CompressedAudioBranchOwnerIdentity {
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: seed + lifecycleDelta)
        switch kind {
        case .audioVideo:
            return .audioVideo(
                outputLifecycleEpoch: lifecycle,
                itemGeneration: .init(rawValue: seed + 3 + itemDelta),
                mediaEpoch: .init(rawValue: seed + 4 + mediaDelta),
                publicationParticipantID: .init(rawValue: seed + 5 + participantDelta),
                renditionIdentity: .init(rawValue: seed + 6 + renditionDelta)
            )
        case .audioOnly:
            return .audioOnly(
                outputLifecycleEpoch: lifecycle,
                selectionTransactionIdentity: .init(rawValue: seed + 7 + selectionDelta),
                candidateTicket: .init(rawValue: seed + 8 + candidateDelta),
                itemGeneration: .init(rawValue: seed + 3 + itemDelta),
                mediaEpoch: .init(rawValue: seed + 4 + mediaDelta),
                publicationParticipantID: .init(rawValue: seed + 5 + participantDelta),
                renditionIdentity: .init(rawValue: seed + 6 + renditionDelta)
            )
        }
    }

    private static func makeControlExecutor() -> PlaybackControlExecutor {
        PlaybackControlExecutor(
            allocator: PlaybackIdentityAllocator(),
            applyIngress: { _ in .applied },
            applyTerminalIngress: { _ in },
            applyOutputControl: { _, _ in .rejected }
        )
    }
}

final class TimelineResetProbe: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    private let timeline: HLSTimelineCoordinator
    private let tracks: DemuxTrackSet
    private let lock = NSLock()
    private var storedSucceeded = false

    init(timeline: HLSTimelineCoordinator, tracks: DemuxTrackSet) {
        self.timeline = timeline
        self.tracks = tracks
    }

    var succeeded: Bool { lock.withLock { storedSucceeded } }

    func run() {
        started.signal()
        let result = (try? timeline.consume(.discontinuity(tracks, reason: .timelineReset))) != nil
        lock.withLock { storedSucceeded = result }
        completed.signal()
    }
}

// MARK: - E-AC-3 Assembler Harness

struct EAC3AssemblerMember {
    let unit: AudioServiceInputUnit
    let proof: AdmittedAudioServiceInputUnitProof
    let aggregationLease: AudioServiceBranchLease
    let decoderLease: AudioServiceBranchLease?
    let ownership: AudioServiceInputUnitOwnership
}

final class EAC3AssemblerHarness {
    let coordinator: AudioServiceSemanticCoordinator
    let sharedControlExecutor: PlaybackControlExecutor
    let admission: AudioBranchAdmissionIdentity
    let directAdmission: AudioBranchAdmissionIdentity
    private let source: AudioTrackDescriptor
    private let ownerSeed: UInt64
    private let ownerKind: CompressedAudioOwnerKind
    private var nextIdentity: UInt64
    private var currentAuthorization: CompressedAudioCandidatePlanAuthorization?
    private var currentTimeline: HLSTimelineCoordinator?

    init(
        ownerSeed: UInt64,
        receiptFrame: Data? = nil,
        ownerKind: CompressedAudioOwnerKind = .audioVideo
    ) throws {
        self.ownerSeed = ownerSeed
        self.ownerKind = ownerKind
        nextIdentity = ownerSeed + 20
        source = AudioTrackDescriptor(
            streamIndex: 1,
            codec: .eac3,
            timeBase: MediaRational(num: 1, den: 48_000)!,
            sampleRate: 48_000,
            channelLayout: .init(channelCount: 2, nativeMask: 3),
            extradata: Data(),
            metadata: .init(role: .main, service: .independentMain, dispositions: [.default])
        )
        let owner = Self.owner(kind: ownerKind, seed: ownerSeed)
        admission = .eac3Aggregation(
            owner,
            branchGeneration: ownerSeed + 5,
            admissionFenceRevision: ownerSeed + 6
        )
        directAdmission = .directCompressed(
            owner,
            branchGeneration: ownerSeed + 5,
            admissionFenceRevision: ownerSeed + 6
        )
        sharedControlExecutor = Self.makeControlExecutor()
        coordinator = AudioServiceSemanticCoordinator(
            source: source,
            sourceTrackIdentity: .init(streamIndex: 1, trackNonce: ownerSeed + 7),
            inputFormatGeneration: .init(rawValue: ownerSeed + 8),
            allocator: PlaybackIdentityAllocator(),
            compressedOutputAdmissionAuthority: admission,
            sharedControlExecutor: sharedControlExecutor
        )
        let receiptBytes = receiptFrame ?? EAC3AssemblerFixture.make(
            blockCount: 6,
            streamType: 0,
            substreamID: 0,
            bsid: 16,
            bsmod: 0,
            convsync: nil,
            hasJOC: false
        )
        let receiptUnit = makeUnit(bytes: receiptBytes, blockCount: 6, presentationTimeStamp: .zero)
        _ = try coordinator.establishReceipt(selectedProgramID: 7, firstInputUnit: receiptUnit)
    }

    func makeMember(
        blockCount: Int,
        convsync: Bool?,
        presentationTimeStamp: CMTime,
        substreamID: UInt8 = 0,
        bsid: UInt8 = 16,
        audioCodingMode: UInt8 = 2,
        hasLFE: Bool = false,
        byteCount: Int = 16,
        issueDecoderSibling: Bool = false,
        authorization: CompressedAudioCandidatePlanAuthorization? = nil,
        bindAuthorization: Bool = true
    ) throws -> EAC3AssemblerMember {
        try makeMember(
            from: EAC3AssemblerFixture.make(
                blockCount: blockCount,
                streamType: 0,
                substreamID: substreamID,
                bsid: bsid,
                bsmod: 0,
                convsync: convsync,
                hasJOC: false,
                byteCount: byteCount,
                audioCodingMode: audioCodingMode,
                hasLFE: hasLFE
            ),
            blockCount: blockCount,
            presentationTimeStamp: presentationTimeStamp,
            issueDecoderSibling: issueDecoderSibling,
            authorization: authorization,
            bindAuthorization: bindAuthorization
        )
    }

    func makeMember(
        from bytes: Data,
        blockCount: Int,
        presentationTimeStamp: CMTime,
        issueDecoderSibling: Bool = false,
        authorization: CompressedAudioCandidatePlanAuthorization? = nil,
        bindAuthorization: Bool = true
    ) throws -> EAC3AssemblerMember {
        let unit = makeUnit(bytes: bytes, blockCount: blockCount, presentationTimeStamp: presentationTimeStamp)
        let nonce = try coordinator.installValidation(for: unit)
        let proof = try coordinator.makeProof(for: unit, validationNonce: nonce)
        let ownership = AudioServiceInputUnitOwnership()
        guard case let .admitted(admitted) = coordinator.admit(proof, ownership: ownership) else {
            throw coordinator.failure ?? AudioServiceSemanticFailure.staleProof
        }
        let registered: Bool
        if bindAuthorization {
            let planAuthorization: CompressedAudioCandidatePlanAuthorization
            if let authorization {
                planAuthorization = authorization
            } else if let currentAuthorization {
                planAuthorization = currentAuthorization
            } else {
                planAuthorization = try makeAuthorization()
            }
            registered = try coordinator.registerEligibleCompressedPlan(planAuthorization, for: admitted)
        } else {
            registered = try coordinator.registerEligibleCompressedPlan(admission, for: admitted)
        }
        guard registered,
              let aggregationLease = try coordinator.issueAudioServiceBranchLease(
                  for: admitted,
                  admission: admission
              ) else {
            throw AudioServiceSemanticFailure.staleProof
        }
        let decoderLease: AudioServiceBranchLease?
        if issueDecoderSibling {
            let decoderIdentity = SharedDecoderAdmissionIdentity(
                sourceTrackIdentity: admitted.identity.proofIdentity.parentReceiptIdentity.sourceTrackIdentity,
                inputFormatGeneration: admitted.identity.proofIdentity.inputFormatGeneration,
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 90_000),
                decoderLifecycleGeneration: 90_001,
                decoderAdmissionFenceRevision: 90_002
            )
            guard try coordinator.registerEligibleDecoderPlan(decoderIdentity, for: admitted) else {
                throw AudioServiceSemanticFailure.staleProof
            }
            decoderLease = try coordinator.issueAudioServiceBranchLease(
                for: admitted,
                admission: .decoder(decoderIdentity)
            )
        } else {
            decoderLease = nil
        }
        return EAC3AssemblerMember(
            unit: unit,
            proof: admitted,
            aggregationLease: aggregationLease,
            decoderLease: decoderLease,
            ownership: ownership
        )
    }

    func makeAuthorization() throws -> CompressedAudioCandidatePlanAuthorization {
        if let currentAuthorization {
            return currentAuthorization
        }
        let binding = try XCTUnwrap(coordinator.bindCompressedOutputPlan())
        let parserFactory = ScriptedFFmpegParserFactory { handle, _, bytes, pts, _, _ in
            try handle.emit(AssemblerTestFixtures.parsedAudioFrame(
                bytes: bytes,
                pts: pts,
                sampleRate: 48_000,
                channels: 2,
                frameSamples: 1_536,
                nativeMask: 3
            ))
        }
        let timeline = HLSTimelineCoordinator(
            parserFactory: parserFactory,
            compressedAudioOutputPlanBinding: binding
        )
        _ = try timeline.consume(.tracks(DemuxTrackSet(
            selectedProgramID: 7,
            video: nil,
            audio: source
        )))
        let frame = EAC3AssemblerFixture.make(
            blockCount: 6,
            streamType: 0,
            substreamID: 0,
            bsid: 16,
            bsmod: 0,
            convsync: nil,
            hasJOC: false
        )
        let events = try timeline.consume(.packet(DemuxPacket(
            streamIndex: source.streamIndex,
            codec: .audio(.eac3),
            data: frame,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid,
            duration: .invalid,
            isKey: false,
            isCorrupt: false
        )))
        XCTAssertEqual(events.filter {
            if case .originEstablished = $0 { return true }
            return false
        }.count, 1, "真实完整 E-AC-3 AU 必须先建立 timeline origin")
        let plan = try XCTUnwrap(timeline.makeCompressedAudioCandidatePlan())
        let authorization = try XCTUnwrap(coordinator.authorizeCompressedCandidate(plan))
        currentTimeline = timeline
        currentAuthorization = authorization
        return authorization
    }

    func resetAuthorizationTimeline() throws {
        let timeline = try XCTUnwrap(currentTimeline)
        _ = try timeline.consume(.discontinuity(
            DemuxTrackSet(selectedProgramID: 7, video: nil, audio: source),
            reason: .timelineReset
        ))
    }

    func sealedCommitRequest(
        authorization: CompressedAudioCandidatePlanAuthorization,
        partial: PartialAudioAggregationIdentity,
        members: [EAC3AssemblerMember]
    ) throws -> EAC3SealedCommitRequest {
        let payload = members.reduce(into: Data()) { $0.append($1.unit.bytes) }
        let backing = EAC3AccessUnitBacking(
            identity: .init(rawValue: nextIdentity + 2_000),
            bytes: payload
        )
        let range = AudioServiceByteRange(offset: 0, length: payload.count)!
        let digest = payload.withUnsafeBytes(AudioServiceEvidenceDigest.init(bytes:))
        let bundle = EAC3AccessUnitBundleIdentity(
            accessUnitIdentity: .init(rawValue: nextIdentity + 2_001),
            audioBranchAdmissionIdentity: admission,
            outputBackingIdentity: backing.identity,
            outputBackingOwnerIdentity: backing.ownerIdentity,
            outputByteRange: range,
            outputDigest: digest,
            bundleNonce: .init(rawValue: nextIdentity + 2_002)
        )
        return try EAC3SealedCommitRequest(
            authorization: authorization,
            partialIdentity: partial,
            orderedMembers: members.map {
                EAC3SealedCommitMember(
                    inputUnit: $0.unit,
                    admittedProof: $0.proof,
                    leaseIdentity: $0.aggregationLease.identity
                )
            },
            outputBacking: backing,
            outputByteRange: range,
            outputDigest: digest,
            bundleIdentity: bundle
        )
    }

    func bundleIdentity(for payload: Data) -> EAC3AccessUnitBundleIdentity {
        let backing = EAC3AccessUnitBacking(identity: .init(rawValue: nextIdentity + 1_000), bytes: payload)
        return EAC3AccessUnitBundleIdentity(
            accessUnitIdentity: .init(rawValue: nextIdentity + 1_001),
            audioBranchAdmissionIdentity: admission,
            outputBackingIdentity: backing.identity,
            outputBackingOwnerIdentity: backing.ownerIdentity,
            outputByteRange: AudioServiceByteRange(offset: 0, length: payload.count)!,
            outputDigest: payload.withUnsafeBytes(AudioServiceEvidenceDigest.init(bytes:)),
            bundleNonce: .init(rawValue: nextIdentity + 1_002)
        )
    }

    func mutatedAdmissions() -> [AudioBranchAdmissionIdentity] {
        let seed = ownerSeed
        let expectedOwner = Self.owner(kind: ownerKind, seed: seed)
        var owners = [
            Self.owner(kind: ownerKind == .audioVideo ? .audioOnly : .audioVideo, seed: seed),
            Self.owner(kind: ownerKind, seed: seed, lifecycleDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, itemDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, mediaDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, participantDelta: 1),
            Self.owner(kind: ownerKind, seed: seed, renditionDelta: 1),
        ]
        if ownerKind == .audioOnly {
            owners.append(Self.owner(kind: ownerKind, seed: seed, selectionDelta: 1))
            owners.append(Self.owner(kind: ownerKind, seed: seed, candidateDelta: 1))
        }
        var admissions = owners.map {
            AudioBranchAdmissionIdentity.eac3Aggregation(
                $0,
                branchGeneration: seed + 5,
                admissionFenceRevision: seed + 6
            )
        }
        admissions.append(.eac3Aggregation(
            expectedOwner,
            branchGeneration: seed + 7,
            admissionFenceRevision: seed + 6
        ))
        admissions.append(.eac3Aggregation(
            expectedOwner,
            branchGeneration: seed + 5,
            admissionFenceRevision: seed + 8
        ))
        return admissions
    }

    private func makeUnit(bytes: Data, blockCount: Int, presentationTimeStamp: CMTime) -> AudioServiceInputUnit {
        defer { nextIdentity += 1 }
        let inspection = try? EAC3FrameInspector.inspect(bytes)
        let channelCount = inspection?.channelCount ?? 2
        let mask: UInt64 = channelCount == 6 ? 0x3F : 3
        return try! AudioServiceInputUnit(
            identity: .init(rawValue: nextIdentity),
            backing: AudioServiceInputBacking(identity: .init(rawValue: nextIdentity + 10_000), bytes: bytes),
            byteRange: AudioServiceByteRange(offset: 0, length: bytes.count)!,
            presentationTimeStamp: presentationTimeStamp,
            parserSampleCount: Int32(blockCount * 256),
            parserSampleRate: 48_000,
            parserChannelLayout: .init(channelCount: channelCount, nativeMask: mask),
            containerMarkedCorrupt: false
        )
    }

    private static func owner(
        kind: CompressedAudioOwnerKind,
        seed: UInt64,
        lifecycleDelta: UInt64 = 0,
        selectionDelta: UInt64 = 0,
        candidateDelta: UInt64 = 0,
        itemDelta: UInt64 = 0,
        mediaDelta: UInt64 = 0,
        participantDelta: UInt64 = 0,
        renditionDelta: UInt64 = 0
    ) -> CompressedAudioBranchOwnerIdentity {
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: seed + lifecycleDelta)
        switch kind {
        case .audioVideo:
            return .audioVideo(
                outputLifecycleEpoch: lifecycle,
                itemGeneration: .init(rawValue: seed + 1 + itemDelta),
                mediaEpoch: .init(rawValue: seed + 2 + mediaDelta),
                publicationParticipantID: .init(rawValue: seed + 3 + participantDelta),
                renditionIdentity: .init(rawValue: seed + 4 + renditionDelta)
            )
        case .audioOnly:
            return .audioOnly(
                outputLifecycleEpoch: lifecycle,
                selectionTransactionIdentity: .init(rawValue: seed + 9 + selectionDelta),
                candidateTicket: .init(rawValue: seed + 10 + candidateDelta),
                itemGeneration: .init(rawValue: seed + 1 + itemDelta),
                mediaEpoch: .init(rawValue: seed + 2 + mediaDelta),
                publicationParticipantID: .init(rawValue: seed + 3 + participantDelta),
                renditionIdentity: .init(rawValue: seed + 4 + renditionDelta)
            )
        }
    }

    private static func makeControlExecutor() -> PlaybackControlExecutor {
        PlaybackControlExecutor(
            allocator: PlaybackIdentityAllocator(),
            applyIngress: { _ in .applied },
            applyTerminalIngress: { _ in },
            applyOutputControl: { _, _ in .rejected }
        )
    }
}

enum EAC3AssemblerFixture {
    static func make(
        blockCount: Int,
        streamType: UInt8,
        substreamID: UInt8,
        bsid: UInt8,
        bsmod: UInt8,
        convsync: Bool?,
        hasJOC: Bool,
        byteCount: Int = 16,
        audioCodingMode: UInt8 = 2,
        hasLFE: Bool = false
    ) -> Data {
        precondition([1, 2, 3, 6].contains(blockCount))
        precondition(byteCount >= 16 && byteCount <= 4_096 && byteCount.isMultiple(of: 2))
        var bits = BitstreamTestWriter()
        bits.write(0x0B77, count: 16)
        bits.write(UInt64(streamType), count: 2)
        bits.write(UInt64(substreamID), count: 3)
        bits.write(UInt64(byteCount / 2 - 1), count: 11)
        bits.write(0, count: 2) // 48 kHz
        bits.write(UInt64([1: 0, 2: 1, 3: 2, 6: 3][blockCount]!), count: 2)
        bits.write(UInt64(audioCodingMode), count: 3)
        bits.write(hasLFE ? 1 : 0, count: 1)
        bits.write(UInt64(bsid), count: 5)
        bits.write(0, count: 5) // dialnorm
        bits.write(0, count: 1) // compre
        if streamType == 1 { bits.write(0, count: 1) }
        bits.write(0, count: 1) // mixmdate
        bits.write(1, count: 1) // infomdate
        bits.write(UInt64(bsmod), count: 3)
        bits.write(0, count: 1) // copyrightb
        bits.write(1, count: 1) // origbs
        bits.write(0, count: 2) // dsurmod
        bits.write(0, count: 2) // dheadphonmod
        bits.write(0, count: 1) // audprodie
        bits.write(0, count: 1) // sourcefscod
        if streamType == 0, blockCount < 6 {
            bits.write(convsync == true ? 1 : 0, count: 1)
        }
        if streamType == 2 { bits.write(0, count: 6) }
        bits.write(hasJOC ? 1 : 0, count: 1)
        if hasJOC {
            bits.write(1, count: 6)
            bits.write(1, count: 8)
            bits.write(1, count: 8)
        }
        return bits.data(paddedTo: byteCount)
    }
}

enum EAC3IdentityFixtures {
    static let lease = AudioServiceBranchLeaseIdentity(
        proofIdentity: .init(
            proofIdentity: .init(
                parentReceiptIdentity: .init(
                    sourceTrackIdentity: .init(streamIndex: 1, trackNonce: 1),
                    inputFormatGeneration: .init(rawValue: 1),
                    classificationEvidenceIdentity: .init(
                        trackRoleReceiptIdentity: .init(
                            sourceTrackIdentity: .init(streamIndex: 1, trackNonce: 1),
                            selectedProgramID: 1,
                            streamIndex: 1,
                            role: .main,
                            serviceEvidence: .resolved(.independentMain),
                            dispositions: [.default],
                            receiptNonce: 1
                        ),
                        firstInputUnitIdentity: nil,
                        headerBackingIdentity: nil,
                        headerBackingOwnerIdentity: nil,
                        headerByteRange: nil,
                        evidenceDigest: .zero
                    ),
                    semantic: .independentMain,
                    receiptNonce: 1
                ),
                inputFormatGeneration: .init(rawValue: 1),
                inputUnitIdentity: .init(rawValue: 1),
                unitKind: .eac3Syncframe,
                backingIdentity: .init(rawValue: 1),
                backingOwnerIdentity: AudioServiceBackingOwnerIdentity(),
                byteRange: AudioServiceByteRange(offset: 0, length: 1)!,
                evidenceDigest: .zero,
                observedSemantic: .independentMain,
                validationNonce: .init(rawValue: 1),
                proofNonce: .init(rawValue: 1),
                codecFacts: nil
            ),
            admissionNonce: 1
        ),
        admissionIdentity: .eac3Aggregation(
            .audioVideo(
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 1),
                itemGeneration: .init(rawValue: 1),
                mediaEpoch: .init(rawValue: 1),
                publicationParticipantID: .init(rawValue: 1),
                renditionIdentity: .init(rawValue: 1)
            ),
            branchGeneration: 1,
            admissionFenceRevision: 1
        ),
        leaseNonce: .init(rawValue: 1)
    )
}

enum CompressedAudioMP4BoxBuilder {
    static func initialization(entry: String, children: Data, timescale: Int32 = 48_000) -> Data {
        var header = Data(repeating: 0, count: 16)
        header.append(contentsOf: [0, 2, 0, 16, 0, 0, 0, 0])
        header.append(u32(48_000 << 16))
        let stsd = box("stsd", Data(repeating: 0, count: 4) + u32(1) + box(entry, header + children))
        let mdhd = box("mdhd", Data(repeating: 0, count: 12) + u32(UInt32(timescale)) + Data(repeating: 0, count: 8))
        let hdlr = box("hdlr", Data(repeating: 0, count: 8) + Data("soun".utf8) + Data(repeating: 0, count: 12))
        return box("moov", box("trak", box("mdia", mdhd + hdlr + box("minf", box("stbl", stsd)))))
    }

    static func channel(bitmap: UInt32) -> Data {
        box("chan", u32(0) + u32(0x0001_0000) + u32(bitmap) + u32(0))
    }

    static func box(_ name: String, _ payload: Data) -> Data {
        u32(UInt32(payload.count + 8)) + Data(name.utf8) + payload
    }

    static func u32(_ value: UInt32) -> Data {
        Data([
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value),
        ])
    }
}

// 兼容别名：保证尚未进入 Wave 2 的巨型文件平滑编译。
typealias Task16OwnerKind = CompressedAudioOwnerKind
typealias Task16AC3Member = AC3CompressedAudioMember
typealias Task16UnregisteredAC3Member = UnregisteredAC3Member
typealias Task16AC3Harness = AC3CompressedAudioHarness
typealias Task16TimelineResetProbe = TimelineResetProbe
typealias Task16EAC3OwnerKind = CompressedAudioOwnerKind
typealias Task16EAC3Member = EAC3AssemblerMember
typealias Task16EAC3Harness = EAC3AssemblerHarness
typealias Task16EAC3Fixture = EAC3AssemblerFixture
typealias Task16EAC3BitWriter = BitstreamTestWriter
typealias Task16IdentityFixtures = EAC3IdentityFixtures
