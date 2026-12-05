// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

/// 多文件共享的 AudioService 租约测试夹具，同时服务于租赁、转运与巨型 HLS 套件。
final class AudioServiceLeaseTestHarness: @unchecked Sendable {
    let coordinator: AudioServiceSemanticCoordinator
    let admitted: AdmittedAudioServiceInputUnitProof
    let decoderAdmission: SharedDecoderAdmissionIdentity
    let lifecycle: OutputLifecycleEpoch
    let codec: AudioCodec
    private var decoderLeaseIdentity: AudioServiceBranchLeaseIdentity?
    let decoderInputOwner = DecoderInputOwnerIdentity(rawValue: 49)

    static func makeLifecycle(outputNonce: UInt64) -> OutputLifecycleEpoch {
        let session = PlaybackSessionIdentity(
            sessionID: outputNonce,
            requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        return OutputLifecycleEpoch(
            backendIdentity: PlaybackBackendIdentity(
                sessionIdentity: session,
                backendGeneration: outputNonce + 1
            ),
            outputNonce: outputNonce
        )
    }

    init(
        codec: AudioCodec = .ac3,
        applicationLedger: HLSDeliveryApplicationChargeLedger = .shared
    ) throws {
        self.codec = codec
        let session = PlaybackSessionIdentity(
            sessionID: 1,
            requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let backend = PlaybackBackendIdentity(sessionIdentity: session, backendGeneration: 2)
        lifecycle = OutputLifecycleEpoch(backendIdentity: backend, outputNonce: 3)
        let source = AudioTrackDescriptor(
            streamIndex: 1,
            codec: codec,
            timeBase: MediaRational(num: 1, den: 90_000)!,
            sampleRate: 48_000,
            channelLayout: .init(channelCount: 2, nativeMask: 3),
            extradata: codec == .aac ? Data([0x11, 0x90]) : Data(),
            metadata: .init(role: .main, service: .independentMain, dispositions: [.default])
        )
        let bytes: Data
        switch codec {
        case .aac: bytes = Data([0x21, 0x22])
        case .ac3: bytes = AssemblerTestFixtures.syntheticAC3Frame(bsmod: 0)
        case .eac3: bytes = syntheticEAC3Frame()
        case .mp1, .mp2, .mp3: throw AudioServiceSemanticFailure.invalidInputUnit
        }
        let unit = try AudioServiceInputUnit(
            identity: .init(rawValue: 1),
            backing: AudioServiceInputBacking(identity: .init(rawValue: 2), bytes: bytes),
            byteRange: AudioServiceByteRange(offset: 0, length: bytes.count)!,
            presentationTimeStamp: .zero,
            parserSampleCount: codec == .ac3 || codec == .eac3 ? 1_536 : nil,
            parserSampleRate: codec == .aac ? nil : 48_000,
            parserChannelLayout: codec == .aac ? nil : .init(channelCount: 2, nativeMask: 3),
            containerMarkedCorrupt: false
        )
        coordinator = AudioServiceSemanticCoordinator(
            source: source,
            sourceTrackIdentity: .init(streamIndex: 1, trackNonce: 4),
            inputFormatGeneration: .init(rawValue: 5),
            allocator: PlaybackIdentityAllocator(),
            applicationLedger: applicationLedger
        )
        _ = try coordinator.establishReceipt(selectedProgramID: 7, firstInputUnit: unit)
        let validationNonce = try coordinator.installValidation(for: unit)
        let proof = try coordinator.makeProof(for: unit, validationNonce: validationNonce)
        let admission = coordinator.admit(
            proof,
            ownership: AudioServiceInputUnitOwnership()
        )
        switch admission {
        case let .admitted(current): admitted = current
        case let .failed(failure): throw failure
        case .ignored: throw AudioServiceSemanticFailure.staleProof
        }
        decoderAdmission = SharedDecoderAdmissionIdentity(
            sourceTrackIdentity: admitted.identity.proofIdentity.parentReceiptIdentity.sourceTrackIdentity,
            inputFormatGeneration: admitted.identity.proofIdentity.inputFormatGeneration,
            outputLifecycleEpoch: lifecycle,
            decoderLifecycleGeneration: 50,
            decoderAdmissionFenceRevision: 51
        )
    }

    var audioVideoOwner: CompressedAudioBranchOwnerIdentity {
        .audioVideo(
            outputLifecycleEpoch: lifecycle,
            itemGeneration: .init(rawValue: 60),
            mediaEpoch: .init(rawValue: 61),
            publicationParticipantID: .init(rawValue: 62),
            renditionIdentity: .init(rawValue: 63)
        )
    }

    var audioOnlyOwner: CompressedAudioBranchOwnerIdentity {
        .audioOnly(
            outputLifecycleEpoch: lifecycle,
            selectionTransactionIdentity: .init(rawValue: 64),
            candidateTicket: .init(rawValue: 65),
            itemGeneration: .init(rawValue: 60),
            mediaEpoch: .init(rawValue: 61),
            publicationParticipantID: .init(rawValue: 62),
            renditionIdentity: .init(rawValue: 63)
        )
    }

    var audioVideoPCMOwner: PCMConsumerOwnerIdentity {
        .audioVideo(
            outputLifecycleEpoch: lifecycle,
            itemGeneration: .init(rawValue: 70),
            mediaEpoch: .init(rawValue: 71),
            publicationParticipantID: .init(rawValue: 72),
            renditionIdentity: .init(rawValue: 73)
        )
    }

    var audioOnlyPCMOwner: PCMConsumerOwnerIdentity {
        .audioOnly(
            outputLifecycleEpoch: lifecycle,
            selectionTransactionIdentity: .init(rawValue: 74),
            candidateTicket: .init(rawValue: 75),
            itemGeneration: .init(rawValue: 70),
            mediaEpoch: .init(rawValue: 71),
            publicationParticipantID: .init(rawValue: 72),
            renditionIdentity: .init(rawValue: 73)
        )
    }

    func directAdmission(
        branchGeneration: UInt64 = 80,
        fence: UInt64 = 81
    ) -> AudioBranchAdmissionIdentity {
        .directCompressed(audioVideoOwner, branchGeneration: branchGeneration, admissionFenceRevision: fence)
    }

    func aggregationAdmission() -> AudioBranchAdmissionIdentity {
        .eac3Aggregation(audioVideoOwner, branchGeneration: 84, admissionFenceRevision: 85)
    }

    func pcmAdmission(offset: UInt64) -> PCMConsumerAdmissionIdentity {
        PCMConsumerAdmissionIdentity(
            owner: .audioVideo(
                outputLifecycleEpoch: lifecycle,
                itemGeneration: .init(rawValue: 90 + offset),
                mediaEpoch: .init(rawValue: 100 + offset),
                publicationParticipantID: .init(rawValue: 110 + offset),
                renditionIdentity: .init(rawValue: 120 + offset)
            ),
            subscriptionGeneration: 130 + offset,
            admissionFenceRevision: 140 + offset
        )
    }

    func makePCMBundle(
        consumers: [PCMConsumerAdmissionIdentity],
        unit: UInt64 = 300
    ) throws -> DecodedPCMUnitBundle {
        let decoderLeaseIdentity = try prepareDecoderLineage()
        return try coordinator.makeDecodedPCMUnitBundle(
            proof: admitted,
            sharedDecoderAdmissionIdentity: decoderAdmission,
            decoderLeaseIdentity: decoderLeaseIdentity,
            decoderInputOwner: decoderInputOwner,
            backingIdentity: .init(rawValue: unit + 1_000),
            consumers: consumers
        )
    }

    func prepareDecoderLineage() throws -> AudioServiceBranchLeaseIdentity {
        if let decoderLeaseIdentity { return decoderLeaseIdentity }
        XCTAssertTrue(try coordinator.registerEligibleDecoderPlan(
            decoderAdmission,
            for: admitted
        ))
        let lease = try XCTUnwrap(try coordinator.issueAudioServiceBranchLease(
            for: admitted,
            admission: .decoder(decoderAdmission)
        ))
        XCTAssertEqual(coordinator.transferDecoderLease(lease.identity, to: decoderInputOwner), .transferred)
        decoderLeaseIdentity = lease.identity
        return lease.identity
    }

    func admitNextUnit(rawValue: UInt64, encodedBytes: Data? = nil) throws -> AdmittedAudioServiceInputUnitProof {
        let bytes: Data
        if let encodedBytes {
            bytes = encodedBytes
        } else {
            switch codec {
            case .aac: bytes = Data([0x21, 0x22])
            case .ac3: bytes = AssemblerTestFixtures.syntheticAC3Frame(bsmod: 0)
            case .eac3: bytes = syntheticEAC3Frame()
            case .mp1, .mp2, .mp3: throw AudioServiceSemanticFailure.invalidInputUnit
            }
        }
        let unit = try AudioServiceInputUnit(
            identity: .init(rawValue: rawValue),
            backing: AudioServiceInputBacking(identity: .init(rawValue: rawValue + 10_000), bytes: bytes),
            byteRange: AudioServiceByteRange(offset: 0, length: bytes.count)!,
            presentationTimeStamp: .zero,
            parserSampleCount: codec == .ac3 || codec == .eac3 ? 1_536 : nil,
            parserSampleRate: codec == .aac ? nil : 48_000,
            parserChannelLayout: codec == .aac ? nil : .init(channelCount: 2, nativeMask: 3),
            containerMarkedCorrupt: false
        )
        let nonce = try coordinator.installValidation(for: unit)
        let proof = try coordinator.makeProof(for: unit, validationNonce: nonce)
        switch coordinator.admit(proof, ownership: AudioServiceInputUnitOwnership()) {
        case let .admitted(admitted): return admitted
        case let .failed(failure): throw failure
        case .ignored: throw AudioServiceSemanticFailure.staleProof
        }
    }

    func makeNextUnsupportedProof(
        rawValue: UInt64
    ) throws -> (proof: AudioServiceSemanticInputUnitProof, ownership: AudioServiceInputUnitOwnership) {
        guard codec == .ac3 else { throw AudioServiceSemanticFailure.invalidInputUnit }
        let bytes = AssemblerTestFixtures.syntheticAC3Frame(bsmod: 1)
        let unit = try AudioServiceInputUnit(
            identity: .init(rawValue: rawValue),
            backing: AudioServiceInputBacking(identity: .init(rawValue: rawValue + 10_000), bytes: bytes),
            byteRange: AudioServiceByteRange(offset: 0, length: bytes.count)!,
            presentationTimeStamp: .zero,
            parserSampleCount: 1_536,
            parserSampleRate: 48_000,
            parserChannelLayout: .init(channelCount: 2, nativeMask: 3),
            containerMarkedCorrupt: false
        )
        let nonce = try coordinator.installValidation(for: unit)
        let proof = try coordinator.makeProof(for: unit, validationNonce: nonce)
        XCTAssertEqual(proof.observedSemantic, .unknown)
        return (proof, AudioServiceInputUnitOwnership())
    }

    func directBundle(
        admission: AudioBranchAdmissionIdentity,
        bundleNonce: UInt64 = 500
    ) -> CompressedAccessUnitBundleIdentity {
        let proof = admitted.identity.proofIdentity
        return CompressedAccessUnitBundleIdentity(
            inputUnitIdentity: proof.inputUnitIdentity,
            audioBranchAdmissionIdentity: admission,
            backingIdentity: proof.backingIdentity,
            backingOwnerIdentity: proof.backingOwnerIdentity,
            byteRange: proof.byteRange,
            digest: proof.evidenceDigest,
            bundleNonce: .init(rawValue: bundleNonce)
        )
    }

    func eac3Bundle(
        admission: AudioBranchAdmissionIdentity,
        bundleNonce: UInt64
    ) -> EAC3AccessUnitBundleIdentity {
        let proof = admitted.identity.proofIdentity
        return EAC3AccessUnitBundleIdentity(
            accessUnitIdentity: .init(rawValue: 800),
            audioBranchAdmissionIdentity: admission,
            outputBackingIdentity: .init(rawValue: 801),
            outputBackingOwnerIdentity: EAC3OutputBackingOwnerIdentity(),
            outputByteRange: proof.byteRange,
            outputDigest: proof.evidenceDigest,
            bundleNonce: .init(rawValue: bundleNonce)
        )
    }

    func staleCompressedAdmissions(
        from expected: AudioBranchAdmissionIdentity
    ) -> [AudioBranchAdmissionIdentity] {
        guard case let .directCompressed(owner, generation, fence) = expected else { return [] }
        return [
            .directCompressed(audioOnlyOwner, branchGeneration: generation, admissionFenceRevision: fence),
            .directCompressed(owner, branchGeneration: generation + 1, admissionFenceRevision: fence),
            .directCompressed(owner, branchGeneration: generation, admissionFenceRevision: fence + 1),
            .eac3Aggregation(owner, branchGeneration: generation, admissionFenceRevision: fence),
        ]
    }

    func stalePCMAdmissions(
        from expected: PCMConsumerAdmissionIdentity
    ) -> [PCMConsumerAdmissionIdentity] {
        [
            PCMConsumerAdmissionIdentity(
                owner: audioOnlyPCMOwner,
                subscriptionGeneration: expected.subscriptionGeneration,
                admissionFenceRevision: expected.admissionFenceRevision
            ),
            PCMConsumerAdmissionIdentity(
                owner: expected.owner,
                subscriptionGeneration: expected.subscriptionGeneration + 1,
                admissionFenceRevision: expected.admissionFenceRevision
            ),
            PCMConsumerAdmissionIdentity(
                owner: expected.owner,
                subscriptionGeneration: expected.subscriptionGeneration,
                admissionFenceRevision: expected.admissionFenceRevision + 1
            ),
        ]
    }
}

final class AudioServiceLockedValues<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    var values: [Value] { lock.withLock { storage } }

    func append(_ value: Value) {
        lock.withLock { storage.append(value) }
    }
}

final class AudioServiceLockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value { lock.withLock { storage } }

    func set(_ value: Value) {
        lock.withLock { storage = value }
    }
}

/// 仅供测试目标使用的无计划授权压缩分支注册辅助接口，用于直接验证 lease 状态机转换。
extension AudioServiceSemanticCoordinator {
    func registerEligibleCompressedPlan(
        _ admission: AudioBranchAdmissionIdentity,
        for proof: AdmittedAudioServiceInputUnitProof
    ) throws -> Bool {
        try withAudioServiceCAS {
            guard isCurrentAdmittedProof(proof) else { return false }
            switch (admission, proof.identity.proofIdentity.unitKind) {
            case (.directCompressed, .ac3Frame), (.eac3Aggregation, .eac3Syncframe):
                break
            default:
                return false
            }
            if let existing = proof.branchState.participations.first(where: {
                $0.admissionIdentity == admission
            }) {
                return existing.gate.isOpen && !existing.isSuppressed
                    && existing.compressedAuthorization == nil
            }
            guard proof.branchState.participations.hasSpace else {
                throw AudioServiceSemanticFailure.registryCapacityExceeded
            }
            let gate: AudioServiceBranchGateRecord
            if let existing = audioServiceLeaseState.branchGates.first(where: {
                $0.admissionIdentity == admission
            }) {
                gate = existing
            } else {
                let opened = AudioServiceBranchGateRecord(admissionIdentity: admission)
                guard audioServiceLeaseState.branchGates.insert(opened) else {
                    throw AudioServiceSemanticFailure.registryCapacityExceeded
                }
                gate = opened
            }
            let participation = AudioServiceBranchParticipation(
                admissionIdentity: admission,
                gate: gate
            )
            return proof.branchState.participations.insert(participation)
        }
    }
}
