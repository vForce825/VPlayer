// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import XCTest
@testable import VPlayerPlayback

final class AudioOnlyItemSelectorTests: XCTestCase {

    func testAudioOnlyFivePointOneFailsCompressedAndSelectsFidelityAAC() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        harness.failCompressedProbe()
        let result = try await harness.select()
        XCTAssertEqual(result.selectedRendition, .fidelityAAC)
        XCTAssertEqual(result.selectedBundle.renditionKind, .fidelityAAC)
        XCTAssertEqual(result.selectedBundle.currentPhase, .committed)
        XCTAssertEqual(result.selectedBundle.mediaPlaylistURL.pathComponents.suffix(2), ["fidelity-aac", "index.m3u8"])
        XCTAssertEqual(harness.maximumConcurrentProbes, 1)
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 0))
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 2))
        XCTAssertTrue(harness.isCompressedGateRetired)
        XCTAssertTrue(harness.isSharedDecoderLeaseAlive)
    }

    func testAudioOnlyFivePointOneCompressedSucceedsFirst() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        let result = try await harness.select()
        XCTAssertEqual(result.selectedRendition, .compressed)
        XCTAssertEqual(result.selectedBundle.renditionKind, .compressed)
        XCTAssertEqual(result.selectedBundle.currentPhase, .committed)
        XCTAssertEqual(result.selectedBundle.mediaPlaylistURL.pathComponents.suffix(2), ["compressed", "index.m3u8"])
        XCTAssertEqual(harness.maximumConcurrentProbes, 1)
        XCTAssertEqual(harness.didProbeCandidate(ordinal: 1), false)
        XCTAssertEqual(harness.didProbeCandidate(ordinal: 2), false)
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 1))
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 2))
        XCTAssertFalse(harness.isCompressedGateRetired)
        XCTAssertTrue(harness.isSharedDecoderLeaseAlive)
    }

    func testAudioOnlyFivePointOneFallsBackToStereoWhenFidelityFails() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        harness.failCompressedProbe()
        harness.failFidelityAACProbe()
        let result = try await harness.select()
        XCTAssertEqual(result.selectedRendition, .compatibilityStereo(reason: .probeFailed))
        XCTAssertEqual(result.selectedBundle.renditionKind, .compatibilityStereo)
        XCTAssertEqual(result.selectedBundle.currentPhase, .committed)
        XCTAssertEqual(result.selectedBundle.mediaPlaylistURL.pathComponents.suffix(2), ["stereo-compatibility", "index.m3u8"])
        XCTAssertEqual(harness.maximumConcurrentProbes, 1)
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 0))
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 1))
        XCTAssertNotNil(result.diagnostic)
        XCTAssertTrue(result.diagnostic?.contains("probeFailed") == true)
        XCTAssertTrue(harness.isCompressedGateRetired)
        XCTAssertTrue(harness.isSharedDecoderLeaseAlive)
    }

    func testAudioOnlyFivePointOneFallsBackToStereoWhenFidelityTimesOut() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        harness.failCompressedProbe()
        harness.timeoutFidelityAACProbe()
        let result = try await harness.select()
        XCTAssertEqual(result.selectedRendition, .compatibilityStereo(reason: .probeTimedOut))
        XCTAssertEqual(result.selectedBundle.currentPhase, .committed)
        XCTAssertEqual(harness.maximumConcurrentProbes, 1)
        XCTAssertNotNil(result.diagnostic)
        XCTAssertTrue(result.diagnostic?.contains("probeTimedOut") == true)
    }

    func testAudioOnlyStereoSourceDeduplicatesFidelityAndCompatibility() async throws {
        let harness = try AudioOnlySelectorTestHarness.stereo()
        harness.failCompressedProbe()
        let result = try await harness.select()
        XCTAssertEqual(result.selectedRendition, .fidelityAAC)
        XCTAssertEqual(harness.candidateCount, 2)
        XCTAssertEqual(harness.candidates.map(\.renditionKind), [.compressed, .fidelityAAC])
        XCTAssertEqual(result.selectedBundle.mediaPlaylistURL.pathComponents.suffix(2), ["fidelity-aac", "index.m3u8"])
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 0))
    }

    func testAudioOnlyMonoSourceGeneratesFidelityAndStereoCompatibility() async throws {
        let harness = try AudioOnlySelectorTestHarness.mono()
        harness.failCompressedProbe()
        let result = try await harness.select()
        XCTAssertEqual(result.selectedRendition, .fidelityAAC)
        XCTAssertEqual(harness.candidateCount, 3)
        XCTAssertEqual(harness.candidates.map(\.renditionKind), [.compressed, .fidelityAAC, .compatibilityStereo])
        XCTAssertEqual(result.selectedBundle.mediaPlaylistURL.pathComponents.suffix(2), ["fidelity-aac", "index.m3u8"])
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 0))
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 2))
    }

    func testOuterBudgetSuffixChecks19Vs20SecondsForCompressed() async throws {
        // 19s: Compressed candidate needs 20s (5s probe + 1s cleanup + 14s suffix for m=2) -> skipped
        let harness19 = try AudioOnlySelectorTestHarness.fivePointOne()
        harness19.setOuterRemainingBudget(19.0)
        let result19 = try await harness19.select()
        XCTAssertEqual(result19.selectedRendition, .fidelityAAC)
        XCTAssertEqual(harness19.didProbeCandidate(ordinal: 0), false)
        XCTAssertEqual(harness19.didProbeCandidate(ordinal: 1), true)

        // 20s: Compressed candidate has sufficient budget -> probed and selected
        let harness20 = try AudioOnlySelectorTestHarness.fivePointOne()
        harness20.setOuterRemainingBudget(20.0)
        let result20 = try await harness20.select()
        XCTAssertEqual(result20.selectedRendition, .compressed)
        XCTAssertEqual(harness20.didProbeCandidate(ordinal: 0), true)
    }

    func testOuterBudgetSuffixChecks13Vs14SecondsForFidelityAAC() async throws {
        // 13s: Fidelity AAC needs 14s (5s probe + 1s cleanup + 8s suffix for m=1) -> skipped
        let harness13 = try AudioOnlySelectorTestHarness.fivePointOne()
        harness13.failCompressedProbe()
        harness13.setOuterRemainingBudget(13.0)
        let result13 = try await harness13.select()
        XCTAssertEqual(result13.selectedRendition, .compatibilityStereo(reason: .skippedForOuterBudget))
        XCTAssertEqual(harness13.didProbeCandidate(ordinal: 1), false)
        XCTAssertEqual(harness13.didProbeCandidate(ordinal: 2), true)

        // 14s: Fidelity AAC has sufficient budget -> probed and selected
        let harness14 = try AudioOnlySelectorTestHarness.fivePointOne()
        harness14.failCompressedProbe()
        harness14.setOuterRemainingBudget(14.0)
        let result14 = try await harness14.select()
        XCTAssertEqual(result14.selectedRendition, .fidelityAAC)
        XCTAssertEqual(harness14.didProbeCandidate(ordinal: 1), true)
    }

    func testOuterBudgetSuffixChecks7Vs8SecondsForLastCandidate() async throws {
        // 7s: Compatibility stereo needs 8s (5s probe + 3s post-selection reserve) -> cannot install, fails
        let harness7 = try AudioOnlySelectorTestHarness.fivePointOne()
        harness7.failCompressedProbe()
        harness7.failFidelityAACProbe()
        harness7.setOuterRemainingBudget(7.0)
        do {
            _ = try await harness7.select()
            XCTFail("Outer budget < 8s for last candidate should throw")
        } catch {
            XCTAssertEqual(error as? AudioOnlySelectionFailure, .insufficientOuterBudget)
        }

        // 8s: Compatibility stereo has sufficient budget -> probed and selected
        let harness8 = try AudioOnlySelectorTestHarness.fivePointOne()
        harness8.setOuterRemainingBudget(8.0)
        let result8 = try await harness8.select()
        XCTAssertEqual(result8.selectedRendition, .compatibilityStereo(reason: .skippedForOuterBudget))
        XCTAssertEqual(harness8.didProbeCandidate(ordinal: 1), false)
        XCTAssertEqual(harness8.didProbeCandidate(ordinal: 2), true)
    }

    func testCandidateCleanupTimeoutAbortsSelectionImmediately() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        harness.failCompressedProbe()
        harness.timeoutCandidateCleanup(ordinal: 0)
        do {
            _ = try await harness.select()
            XCTFail("Cleanup timeout should abort selection immediately")
        } catch {
            XCTAssertEqual(error as? AudioOnlySelectionFailure, .cleanupTimedOut(ordinal: 0))
        }
        XCTAssertEqual(harness.didProbeCandidate(ordinal: 1), false)
    }

    func testLoserCleanupRetiresOnlyOwnGateAndPreservesSharedDecoderLeaseAndSiblingPCMSubscription() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        XCTAssertFalse(harness.isCompressedGateRetired)
        XCTAssertTrue(harness.isSharedDecoderLeaseAlive)
        XCTAssertFalse(harness.isFidelityPCMSubscriptionRetired)

        harness.failCompressedProbe()
        let result = try await harness.select()

        XCTAssertEqual(result.selectedRendition, .fidelityAAC)
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 0))
        XCTAssertTrue(harness.candidateCleanedUp(ordinal: 2))
        XCTAssertTrue(harness.isCompressedGateRetired,
            "落选的 compressed 候选必须真实关闭并退休其自身的 compressed branch gate")
        XCTAssertTrue(harness.isSharedDecoderLeaseAlive,
            "loser cleanup 绝不得释放或关闭共享 decoder gate 及有效租约")
        XCTAssertFalse(harness.isFidelityPCMSubscriptionRetired,
            "胜出的 fidelity AAC 候选的 PCM 订阅不得被落选清理误伤")
        XCTAssertTrue(harness.isCompatibilityPCMSubscriptionRetired,
            "未选中的 compatibilityStereo 落选候选必须真实退休其自身的 PCM 订阅")
    }

    func testCandidateBranchDrainFencesTrackDrainageAndRetireIndependentGates() throws {
        let leaseHarness = try AudioServiceLeaseTestHarness(codec: .ac3)
        XCTAssertTrue(CandidateBranchDrainFences().isEmpty)
        XCTAssertTrue(CandidateBranchDrainFences().isDrained(semantic: leaseHarness.coordinator))

        let compressedAdmission = leaseHarness.directAdmission(branchGeneration: 90, fence: 91)
        XCTAssertTrue(try leaseHarness.coordinator.registerEligibleCompressedPlan(
            compressedAdmission,
            for: leaseHarness.admitted
        ))
        let compressedLease = try XCTUnwrap(try leaseHarness.coordinator.issueAudioServiceBranchLease(
            for: leaseHarness.admitted,
            admission: compressedAdmission
        ))
        let compressedBundle = leaseHarness.directBundle(admission: compressedAdmission, bundleNonce: 901)
        XCTAssertEqual(
            leaseHarness.coordinator.transferCompressedLease(
                compressedLease.identity,
                to: compressedBundle
            ),
            .transferred
        )

        let pcmAdmission = leaseHarness.pcmAdmission(offset: 10)
        XCTAssertTrue(leaseHarness.coordinator.openPCMSubscription(pcmAdmission))
        let pcmBundle = try leaseHarness.makePCMBundle(consumers: [pcmAdmission], unit: 400)
        let pcmLease = try XCTUnwrap(try leaseHarness.coordinator.issuePCMConsumerLease(
            from: pcmBundle,
            consumerAdmissionIdentity: pcmAdmission
        ))
        let pcmOwner = PCMInputOwnerIdentity(rawValue: 902)
        XCTAssertEqual(
            leaseHarness.coordinator.transferPCMConsumerLease(pcmLease.identity, to: pcmOwner),
            .transferred
        )

        let compressedFence = try XCTUnwrap(leaseHarness.coordinator.closeCompressedGate(compressedAdmission))
        let pcmFence = try XCTUnwrap(leaseHarness.coordinator.closePCMSubscription(pcmAdmission))
        let fences = CandidateBranchDrainFences(compressed: compressedFence, pcmConsumer: pcmFence)

        XCTAssertFalse(fences.isEmpty)
        XCTAssertFalse(fences.isDrained(semantic: leaseHarness.coordinator))
        XCTAssertFalse(fences.retire(semantic: leaseHarness.coordinator),
            "仍有在途 lease 未释放时，retire 必须拒绝提前退休 gate")

        XCTAssertEqual(
            leaseHarness.coordinator.releaseAudioServiceBranchLease(
                compressedLease.identity,
                expectedOwner: .compressedAccessUnit(compressedBundle)
            ),
            .released
        )
        XCTAssertFalse(fences.isDrained(semantic: leaseHarness.coordinator),
            "PCM 订阅仍有在途 lease 时整体围栏尚未排空")

        XCTAssertEqual(
            leaseHarness.coordinator.releasePCMConsumerLease(pcmLease.identity, expectedOwner: pcmOwner),
            .released
        )
        XCTAssertTrue(fences.isDrained(semantic: leaseHarness.coordinator))
        XCTAssertTrue(fences.retire(semantic: leaseHarness.coordinator))
    }

    func testCandidatesEnforceCommonSixSevenSegmentThreshold() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        harness.failCompressedProbe()
        harness.setPrefixReady(ordinal: 1, ready: false)
        harness.failFidelityAACProbe()
        let result = try await harness.select()
        XCTAssertEqual(result.selectedRendition, .compatibilityStereo(reason: .probeFailed))
    }

    func testProductionCandidateBuilderStereoDeduplication() {
        let epoch = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_099)
        let transaction = AudioOnlySelectionTransaction(outputLifecycleEpoch: epoch)

        let fivePointOne = AudioOnlyItemSelector.buildCandidates(
            sourceProfile: AudioOnlySourceProfile(codec: .ac3, channelCount: 6),
            transaction: transaction
        )
        XCTAssertEqual(fivePointOne.count, 3)
        XCTAssertEqual(fivePointOne.map(\.renditionKind), [.compressed, .fidelityAAC, .compatibilityStereo])

        let stereo = AudioOnlyItemSelector.buildCandidates(
            sourceProfile: AudioOnlySourceProfile(codec: .aac, channelCount: 2),
            transaction: transaction
        )
        XCTAssertEqual(stereo.count, 2)
        XCTAssertEqual(stereo.map(\.renditionKind), [.compressed, .fidelityAAC])

        let mono = AudioOnlyItemSelector.buildCandidates(
            sourceProfile: AudioOnlySourceProfile(codec: .aac, channelCount: 1),
            transaction: transaction
        )
        XCTAssertEqual(mono.count, 3)
        XCTAssertEqual(mono.map(\.renditionKind), [.compressed, .fidelityAAC, .compatibilityStereo])
    }

    func testPostSelectionBudgetUnderThreeSecondsFailsClosed() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        final class BudgetBox: @unchecked Sendable {
            private let lock = NSLock()
            private var budget: TimeInterval = 25.0
            func get() -> TimeInterval { lock.withLock { budget } }
            func set(_ value: TimeInterval) { lock.withLock { budget = value } }
        }
        let box = BudgetBox()
        let compressedCandidate = harness.candidates[0]
        let probeBundle = AudioOnlyCandidateBundle(
            candidateTicket: compressedCandidate.candidateTicket,
            renditionKind: .compressed,
            mediaPlaylistURL: compressedCandidate.mediaPlaylistURL,
            probeAction: { _ in
                box.set(2.5)
                return true
            }
        )
        let selector = AudioOnlyItemSelector(
            transaction: harness.transaction,
            candidates: [probeBundle],
            outerBudgetProvider: { box.get() }
        )
        do {
            _ = try await selector.select()
            XCTFail("Post-selection reserve budget < 3.0s must throw insufficientOuterBudget")
        } catch {
            XCTAssertEqual(error as? AudioOnlySelectionFailure, .insufficientOuterBudget)
        }
    }

    func testCleanupTimeoutOnSkippedCandidateAbortsImmediately() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        harness.setOuterRemainingBudget(18.0)
        harness.timeoutCandidateCleanup(ordinal: 0)
        do {
            _ = try await harness.select()
            XCTFail("Cleanup timeout during skip must immediately fail closed")
        } catch {
            XCTAssertEqual(error as? AudioOnlySelectionFailure, .cleanupTimedOut(ordinal: 0))
        }
        XCTAssertEqual(harness.didProbeCandidate(ordinal: 1), false)
    }

    func testLoserCleanupTimeoutAbortsSelection() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        harness.timeoutCandidateCleanup(ordinal: 1)
        do {
            _ = try await harness.select()
            XCTFail("Loser cleanup timeout must abort selection")
        } catch {
            XCTAssertEqual(error as? AudioOnlySelectionFailure, .cleanupTimedOut(ordinal: 1))
        }
    }

    func testCandidateBundleRetiresDrainFencesOnCleanup() async throws {
        let epoch = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_098)
        let transaction = AudioOnlySelectionTransaction(outputLifecycleEpoch: epoch)
        let ticket = AudioOnlyCandidateTicket(
            selectionTransactionIdentity: transaction.selectionNonce,
            itemGeneration: 1001,
            candidateOrdinal: 0,
            candidateKind: .compressed,
            renditionIdentity: AudioRenditionIdentity(rawValue: 10)
        )
        let bundle = AudioOnlyCandidateBundle(
            candidateTicket: ticket,
            renditionKind: .compressed,
            mediaPlaylistURL: URL(string: "http://127.0.0.1:19023/audio/compressed/index.m3u8")!,
            fences: CandidateBranchDrainFences()
        )
        let cleaned = await bundle.cleanup(reason: .loserUnselected, timeout: 1.0)
        XCTAssertTrue(cleaned)
        XCTAssertEqual(bundle.currentPhase, .retired)
    }

    func testBackendIntegrationWithAudioOnlySelector() async throws {
        let epoch = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_097)
        let transaction = AudioOnlySelectionTransaction(outputLifecycleEpoch: epoch)
        let candidates = AudioOnlyItemSelector.buildCandidates(
            sourceProfile: AudioOnlySourceProfile(codec: .ac3, channelCount: 6),
            transaction: transaction
        )
        let selector = AudioOnlyItemSelector(
            transaction: transaction,
            candidates: candidates
        )
        let driver = try await MainActor.run { try SystemAVPlayerDriver.make() }
        let backend = HLSAVPlayerPlaybackBackend(
            identity: epoch.backendIdentity,
            bundleBuilder: try SystemHLSOutputItemBundleBuilder(sourceURL: URL(string: "http://127.0.0.1:19023/audio")!),
            presentationContext: await MainActor.run { AVPlayerPresentationContext(player: driver.player) },
            audioOnlySelector: selector,
            coordinatorFactory: { replacement in
                try await MainActor.run {
                    try AVPlayerItemCoordinator(driver: driver, evidenceSource: replacement.evidenceSource)
                }
            }
        )
        XCTAssertTrue(backend.isAudioOnly)
    }

    func testCommittedWinnerCandidateCleansUpAndRetires() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        let result = try await harness.select()
        let winner = result.selectedBundle
        XCTAssertEqual(winner.currentPhase, .committed)

        let cleaned = await winner.cleanup(reason: .invalidation, timeout: 1.0)
        XCTAssertTrue(cleaned, "Committed winner candidate must successfully clean up")
        XCTAssertEqual(winner.currentPhase, .retired)

        let cleanedAgain = await winner.cleanup(reason: .invalidation, timeout: 1.0)
        XCTAssertTrue(cleanedAgain, "Cleanup on already retired bundle must be idempotently true")
        XCTAssertEqual(winner.currentPhase, .retired)
    }

    func testAudioOnlyOutputItemBundleRetireProducerGraphConfirmsRetirement() async throws {
        let harness = try AudioOnlySelectorTestHarness.fivePointOne()
        let result = try await harness.select()
        let winner = result.selectedBundle

        let outputBundle = HLSOutputItemBundle(
            startProducer: { throw AudioOnlySelectionFailure.allCandidatesFailed },
            retireProducer: {
                await winner.cleanup(reason: .invalidation, timeout: 1.0)
            }
        )

        let confirmed = await outputBundle.retireProducerGraph()
        XCTAssertTrue(confirmed, "Audio-only output bundle retirement must confirm true")
        XCTAssertEqual(outputBundle.currentLifecycle, .retired)
        XCTAssertEqual(winner.currentPhase, .retired)
    }
}

/// 真实接入 `AudioServiceSemanticCoordinator` 与排空围栏的 audio-only 选择器夹具，
/// 避免任何自断言常数值，真实观测各候选 gate 与共享 decoder 租约生命周期。
final class AudioOnlySelectorTestHarness: @unchecked Sendable {
    let channelCount: Int
    let candidates: [AudioOnlyCandidateBundle]
    let selector: AudioOnlyItemSelector
    let transaction: AudioOnlySelectionTransaction
    let leaseHarness: AudioServiceLeaseTestHarness
    let sharedDecoderLeaseIdentity: AudioServiceBranchLeaseIdentity
    let compressedAdmission: AudioBranchAdmissionIdentity
    let fidelityPCMAdmission: PCMConsumerAdmissionIdentity
    let compatibilityPCMAdmission: PCMConsumerAdmissionIdentity?

    private var outerBudget: TimeInterval = 45.0
    private let lock = NSLock()

    var candidateCount: Int { candidates.count }
    var maximumConcurrentProbes: Int { selector.maximumConcurrentProbes }

    var isCompressedGateRetired: Bool {
        leaseHarness.coordinator.withAudioServiceCAS {
            leaseHarness.coordinator.audioServiceLeaseState.branchGates.first(where: {
                $0.admissionIdentity == compressedAdmission
            }) == nil
        }
    }

    var isSharedDecoderLeaseAlive: Bool {
        let state = leaseHarness.coordinator.branchLeaseState(sharedDecoderLeaseIdentity)
        let gateOpen = leaseHarness.coordinator.withAudioServiceCAS {
            leaseHarness.coordinator.audioServiceLeaseState.branchGates.first(where: {
                $0.admissionIdentity == .decoder(leaseHarness.decoderAdmission)
            })?.isOpen == true
        }
        return state == .transferred(.decoder(leaseHarness.decoderInputOwner)) && gateOpen
    }

    var isFidelityPCMSubscriptionRetired: Bool {
        leaseHarness.coordinator.withAudioServiceCAS {
            leaseHarness.coordinator.audioServiceLeaseState.pcm.gates.first(where: {
                $0.identity == fidelityPCMAdmission
            }) == nil
        }
    }

    var isCompatibilityPCMSubscriptionRetired: Bool {
        guard let compatibilityPCMAdmission else { return true }
        return leaseHarness.coordinator.withAudioServiceCAS {
            leaseHarness.coordinator.audioServiceLeaseState.pcm.gates.first(where: {
                $0.identity == compatibilityPCMAdmission
            }) == nil
        }
    }

    static func fivePointOne() throws -> AudioOnlySelectorTestHarness {
        try AudioOnlySelectorTestHarness(channelCount: 6)
    }

    static func stereo() throws -> AudioOnlySelectorTestHarness {
        try AudioOnlySelectorTestHarness(channelCount: 2)
    }

    static func mono() throws -> AudioOnlySelectorTestHarness {
        try AudioOnlySelectorTestHarness(channelCount: 1)
    }

    private init(channelCount: Int) throws {
        self.channelCount = channelCount
        let leaseHarness = try AudioServiceLeaseTestHarness(codec: .ac3)
        self.leaseHarness = leaseHarness
        let epoch = leaseHarness.lifecycle
        let transaction = AudioOnlySelectionTransaction(
            outputLifecycleEpoch: epoch,
            audioAdmissionFenceRevision: 1
        )
        self.transaction = transaction

        // 真实建立共享 decoder 租约（所有候选共用，loser cleanup 不得触碰）
        sharedDecoderLeaseIdentity = try leaseHarness.prepareDecoderLineage()

        // 真实建立 compressed 候选 gate 与排空围栏
        let compressedAdmission = AudioBranchAdmissionIdentity.directCompressed(
            .audioOnly(
                outputLifecycleEpoch: epoch,
                selectionTransactionIdentity: AudioSelectionTransactionIdentity(rawValue: 1),
                candidateTicket: AudioCandidateTicket(rawValue: 0),
                itemGeneration: AudioItemGenerationIdentity(rawValue: 1001),
                mediaEpoch: AudioMediaEpochIdentity(rawValue: 1),
                publicationParticipantID: AudioPublicationParticipantIdentity(rawValue: 10),
                renditionIdentity: AudioRenditionIdentity(rawValue: 10)
            ),
            branchGeneration: 1,
            admissionFenceRevision: 1
        )
        self.compressedAdmission = compressedAdmission
        _ = try leaseHarness.coordinator.registerEligibleCompressedPlan(
            compressedAdmission,
            for: leaseHarness.admitted
        )
        let compressedFence = leaseHarness.coordinator.closeCompressedGate(compressedAdmission)

        // 真实建立 PCM 订阅（fidelity + 可选 stereo compatibility）与排空围栏
        let fidelityPCMAdmission = PCMConsumerAdmissionIdentity(
            owner: .audioOnly(
                outputLifecycleEpoch: epoch,
                selectionTransactionIdentity: AudioSelectionTransactionIdentity(rawValue: 1),
                candidateTicket: AudioCandidateTicket(rawValue: 1),
                itemGeneration: AudioItemGenerationIdentity(rawValue: 1002),
                mediaEpoch: AudioMediaEpochIdentity(rawValue: 1),
                publicationParticipantID: AudioPublicationParticipantIdentity(rawValue: 20),
                renditionIdentity: AudioRenditionIdentity(rawValue: 20)
            ),
            subscriptionGeneration: 1,
            admissionFenceRevision: 1
        )
        self.fidelityPCMAdmission = fidelityPCMAdmission

        let compatibilityPCMAdmission: PCMConsumerAdmissionIdentity? = channelCount == 2
            ? nil
            : PCMConsumerAdmissionIdentity(
                owner: .audioOnly(
                    outputLifecycleEpoch: epoch,
                    selectionTransactionIdentity: AudioSelectionTransactionIdentity(rawValue: 1),
                    candidateTicket: AudioCandidateTicket(rawValue: 2),
                    itemGeneration: AudioItemGenerationIdentity(rawValue: 1003),
                    mediaEpoch: AudioMediaEpochIdentity(rawValue: 1),
                    publicationParticipantID: AudioPublicationParticipantIdentity(rawValue: 30),
                    renditionIdentity: AudioRenditionIdentity(rawValue: 30)
                ),
                subscriptionGeneration: 1,
                admissionFenceRevision: 1
            )
        self.compatibilityPCMAdmission = compatibilityPCMAdmission

        let consumers = [fidelityPCMAdmission] + (compatibilityPCMAdmission.map { [$0] } ?? [])
        for consumer in consumers {
            _ = leaseHarness.coordinator.openPCMSubscription(consumer)
        }
        _ = try leaseHarness.makePCMBundle(consumers: consumers, unit: 500)
        let fidelityFence = leaseHarness.coordinator.closePCMSubscription(fidelityPCMAdmission)
        let compatibilityFence = compatibilityPCMAdmission.flatMap {
            leaseHarness.coordinator.closePCMSubscription($0)
        }

        let profile = AudioOnlySourceProfile(
            codec: .ac3,
            channelCount: channelCount,
            sampleRate: 48_000,
            bitrate: 160_000,
            supportsCompressedFidelity: true
        )
        let bundles = AudioOnlyItemSelector.buildCandidates(
            sourceProfile: profile,
            transaction: transaction,
            fencesFactory: { kind, _ in
                switch kind {
                case .compressed:
                    return CandidateBranchDrainFences(compressed: compressedFence)
                case .fidelityAAC:
                    return CandidateBranchDrainFences(pcmConsumer: fidelityFence)
                case .compatibilityStereo:
                    return CandidateBranchDrainFences(pcmConsumer: compatibilityFence)
                }
            }
        )
        for bundle in bundles {
            bundle.attachSemanticCoordinator(leaseHarness.coordinator)
        }
        self.candidates = bundles

        let selector = AudioOnlyItemSelector(
            transaction: transaction,
            candidates: bundles,
            outerBudgetProvider: { 45.0 },
            diagnosticSink: nil
        )
        self.selector = selector
        selector.setOuterBudgetProvider { [weak self] in
            guard let self else { return 45.0 }
            return self.lock.withLock { self.outerBudget }
        }
    }

    func failCompressedProbe() {
        candidates.first(where: { $0.renditionKind == .compressed })?.injectProbeFailure()
    }

    func failFidelityAACProbe() {
        candidates.first(where: { $0.renditionKind == .fidelityAAC })?.injectProbeFailure()
    }

    func timeoutFidelityAACProbe() {
        candidates.first(where: { $0.renditionKind == .fidelityAAC })?.injectProbeTimeout()
    }

    func timeoutCandidateCleanup(ordinal: Int) {
        candidates.first(where: { $0.candidateTicket.candidateOrdinal == ordinal })?.injectCleanupTimeout()
    }

    func setPrefixReady(ordinal: Int, ready: Bool) {
        candidates.first(where: { $0.candidateTicket.candidateOrdinal == ordinal })?.isPlayablePrefixReady = ready
    }

    func setOuterRemainingBudget(_ seconds: TimeInterval) {
        lock.withLock { outerBudget = seconds }
    }

    func didProbeCandidate(ordinal: Int) -> Bool {
        candidates.first(where: { $0.candidateTicket.candidateOrdinal == ordinal })?.wasProbed ?? false
    }

    func candidateCleanedUp(ordinal: Int) -> Bool {
        candidates.first(where: { $0.candidateTicket.candidateOrdinal == ordinal })?.currentPhase == .retired
    }

    func select() async throws -> AudioOnlySelectionResult {
        try await selector.select()
    }
}
